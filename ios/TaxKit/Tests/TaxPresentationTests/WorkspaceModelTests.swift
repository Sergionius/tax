import Foundation
import Testing
import TaxDomain
@testable import TaxPresentation

@MainActor
struct WorkspaceModelTests {
    @Test func independentLoadsStartTogetherAndKeepSeparateErrors() async {
        let inventories = Responses<[RemoteTerminal]>()
        let commands = Responses<[RemoteQuickCommand]>()
        let model = WorkspaceModel(workspace: sampleWorkspace,
            workspaces: FeatureWorkspaceRepository(inventories: inventories),
            commands: FeatureQuickCommandRepository(lists: commands))
        let load = Task { await model.load() }
        let inventory = await inventories.next()
        let list = await commands.next()
        #expect(model.isLoadingTerminals && model.quickCommands.isLoading)
        list.resume(throwing: RemoteError.notConnected)
        inventory.resume(returning: [sampleTerminal])
        await load.value
        #expect(model.terminals == [sampleTerminal])
        #expect(model.terminalError == nil)
        #expect(model.quickCommands.error != nil)
        #expect(!model.isLoadingTerminals && !model.quickCommands.isLoading)
    }

    @Test func lateRefreshCannotReplaceCurrentWorkspaces() async {
        let lists = Responses<[RemoteWorkspace]>()
        let model = WorkspaceListModel(repository: FeatureWorkspaceRepository(lists: lists))
        let first = Task { await model.load() }
        let stale = await lists.next()
        let second = Task { await model.load() }
        let fresh = await lists.next()
        fresh.resume(returning: [sampleWorkspace])
        await second.value
        stale.resume(returning: [])
        await first.value
        #expect(model.workspaces == [sampleWorkspace])
        #expect(!model.isLoading)
    }

    @Test func cancelledScreenDoesNotPublishLateErrorOrStayBusy() async {
        let lists = Responses<[RemoteWorkspace]>()
        let model = WorkspaceListModel(repository: FeatureWorkspaceRepository(lists: lists))
        let load = Task { await model.load() }
        let reply = await lists.next()
        load.cancel()
        reply.resume(throwing: RemoteError.notConnected)
        await load.value
        #expect(model.error == nil)
        #expect(!model.isLoading)
    }

    @Test func staleInventoryCannotResurrectClosedTerminal() async {
        let inventories = Responses<[RemoteTerminal]>()
        let model = WorkspaceModel(workspace: sampleWorkspace,
            workspaces: FeatureWorkspaceRepository(inventories: inventories), commands: FeatureQuickCommandRepository())
        await model.createTerminal(title: nil)
        let load = Task { await model.loadTerminals() }
        let reply = await inventories.next()
        await model.closeTerminal(sampleTerminal)
        reply.resume(returning: [sampleTerminal])
        await load.value
        #expect(model.terminals.isEmpty)
        #expect(!model.isLoadingTerminals)
    }

    @Test func closedScreenModelIsReleased() {
        var model: WorkspaceListModel? = WorkspaceListModel(repository: FeatureWorkspaceRepository())
        weak var weakModel = model
        model = nil
        #expect(weakModel == nil)
        weakModel = nil
    }

    @Test func inventoryWaitsForOnlineAndReloadsAfterReplacement() async {
        let model = WorkspaceListModel(repository: FeatureWorkspaceRepository())
        await model.loadWhenOnline(nil)
        #expect(model.workspaces.isEmpty)
        await model.loadWhenOnline(UUID())
        #expect(model.workspaces == [sampleWorkspace])
        model.reset()
        #expect(model.workspaces.isEmpty)
        await model.loadWhenOnline(UUID())
        #expect(model.workspaces == [sampleWorkspace])
    }

    @Test func observingConnectionDoesNotStartANewSession() async {
        let model = ConnectionModel(session: PhaseSource())
        await model.observe()
        #expect(model.state == .incompatible)
    }
}

private struct PhaseSource: RemoteSessionManaging {
    func phases() async -> AsyncStream<RemoteSessionPhase> {
        AsyncStream { stream in
            stream.yield(.connecting)
            stream.yield(.incompatible)
            stream.finish()
        }
    }
    func connect(configuration: RemoteConfiguration) async { Issue.record("Unexpected connection") }
    func resume() async { Issue.record("Unexpected resume") }
    func suspend() async { Issue.record("Unexpected suspend") }
    func disconnect() async { Issue.record("Unexpected disconnect") }
}
