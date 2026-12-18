import Testing
import TaxDomain
@testable import TaxPresentation

@MainActor
struct QuickCommandsModelTests {
    @Test func onlyTheInitiatingTapGetsTheConfirmedTerminal() async {
        let runs = Responses<RemoteTerminal>()
        let model = QuickCommandsModel(workspace: sampleWorkspace, repository: FeatureQuickCommandRepository(runs: runs))
        let first = Task { await model.run(sampleCommand) }
        let reply = await runs.next()
        #expect(model.runningCommandID == sampleCommand.id)
        let duplicate = await model.run(sampleCommand)
        #expect(duplicate == nil)
        reply.resume(returning: sampleTerminal)
        let result = await first.value
        #expect(result == sampleTerminal)
        #expect(!model.isRunning)
    }

    @Test func cancelledLaunchDoesNotOpenTerminal() async {
        let runs = Responses<RemoteTerminal>()
        let model = QuickCommandsModel(workspace: sampleWorkspace, repository: FeatureQuickCommandRepository(runs: runs))
        let action = Task { await model.run(sampleCommand) }
        let reply = await runs.next()
        action.cancel()
        reply.resume(returning: sampleTerminal)
        let result = await action.value
        #expect(result == nil)
        #expect(!model.isRunning)
        #expect(model.runError == nil)
    }

    @Test func staleErrorCannotReplaceFilteredCommands() async {
        let lists = Responses<[RemoteQuickCommand]>()
        let model = QuickCommandsModel(workspace: sampleWorkspace, repository: FeatureQuickCommandRepository(lists: lists))
        let old = Task { await model.load() }
        let stale = await lists.next()
        let new = Task { await model.load() }
        let fresh = await lists.next()
        let other = RemoteQuickCommand(id: "other", label: "Other", scope: "repo", repoID: "another", action: "terminal-command", command: nil, appendEnter: nil, agent: nil, prompt: nil)
        fresh.resume(returning: [other, sampleCommand])
        await new.value
        stale.resume(throwing: RemoteError.notConnected)
        await old.value
        #expect(model.commands == [sampleCommand])
        #expect(model.error == nil)
        #expect(!model.isLoading)
    }
}
