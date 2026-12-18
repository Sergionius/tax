import Testing
import TaxDomain
@testable import TaxPresentation

@MainActor
struct NavigationModelTests {
    private let link = RemoteDeepLink(hostID: "host", workspaceID: "ws", terminalID: "term")

    @Test func newerPushWinsEvenWhenBothTargetTheSameTerminal() async {
        let inventories = Responses<[RemoteTerminal]>()
        let model = NavigationModel(hostID: "host", repository: FeatureWorkspaceRepository(inventories: inventories))
        let first = Task { await model.open(link) }
        let stale = await inventories.next()
        let second = Task { await model.open(link) }
        let current = await inventories.next()
        current.resume(returning: [sampleTerminal])
        await second.value
        stale.resume(throwing: RemoteError.notConnected)
        await first.value
        #expect(model.path == [.workspace(sampleWorkspace), .terminal(sampleTerminal)])
        #expect(model.pendingDestination == nil)
        #expect(model.error == nil)
    }

    @Test func rootPushInvalidatesOutstandingWorkspaceLookup() async {
        let lists = Responses<[RemoteWorkspace]>()
        let model = NavigationModel(hostID: "host", repository: FeatureWorkspaceRepository(lists: lists))
        model.set([.workspace(sampleWorkspace)])
        let first = Task { await model.open(link) }
        let stale = await lists.next()
        #expect(model.pendingDestination == link)
        await model.open(RemoteDeepLink(hostID: "host", workspaceID: nil, terminalID: nil))
        stale.resume(returning: [sampleWorkspace])
        await first.value
        #expect(model.path.isEmpty)
        #expect(model.pendingDestination == nil)
        #expect(model.error == nil)
    }

    @Test func backingOutInvalidatesPendingTerminalLookup() async {
        let inventories = Responses<[RemoteTerminal]>()
        let model = NavigationModel(hostID: "host", repository: FeatureWorkspaceRepository(inventories: inventories))
        let first = Task { await model.open(link) }
        let stale = await inventories.next()
        model.returnToRoot()
        stale.resume(returning: [sampleTerminal])
        await first.value
        #expect(model.path.isEmpty)
        #expect(model.pendingDestination == nil)
    }

    @Test func switchingHostsInvalidatesOldPushAndAcceptsNewHost() async {
        let model = NavigationModel(hostID: "host", repository: FeatureWorkspaceRepository())
        await model.open(link)
        model.applyHost("new-host")
        #expect(model.path.isEmpty)
        await model.open(link)
        #expect(model.error != nil)
        await model.open(RemoteDeepLink(hostID: "new-host", workspaceID: "ws", terminalID: nil))
        #expect(model.path == [.workspace(sampleWorkspace)])
        #expect(model.error == nil)
    }

    @Test func unavailableDestinationsFinishRouting() async {
        let model = NavigationModel(hostID: "host", repository: FeatureWorkspaceRepository(terminalValues: []))
        await model.open(RemoteDeepLink(hostID: "other", workspaceID: nil, terminalID: nil))
        #expect(model.pendingDestination == nil && model.error != nil)
        await model.open(RemoteDeepLink(hostID: "host", workspaceID: "missing", terminalID: nil))
        #expect(model.pendingDestination == nil && model.error != nil)
        #expect(model.path.isEmpty)
        await model.open(link)
        #expect(model.pendingDestination == nil && model.error != nil)
        #expect(model.path == [.workspace(sampleWorkspace)])
    }
}
