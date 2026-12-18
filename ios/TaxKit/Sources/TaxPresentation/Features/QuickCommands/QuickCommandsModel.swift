import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class QuickCommandsModel {
    public private(set) var commands: [RemoteQuickCommand] = []
    public private(set) var runError: String?
    public private(set) var runningCommandID: String?
    public var isRunning: Bool { runningCommandID != nil }
    public var isLoading: Bool { request.isLoading }
    public var error: String? { request.error }
    private let request = LatestLoad<[RemoteQuickCommand]>()
    private let workspace: RemoteWorkspace
    private let repository: any QuickCommandRepository

    public init(workspace: RemoteWorkspace, repository: any QuickCommandRepository) {
        self.workspace = workspace
        self.repository = repository
    }

    public func load() async {
        await request.run { [repository, workspace] in
            try await repository.commands(workspaceID: workspace.id)
        } apply: { commands = $0.visible(in: workspace) }
    }

    /// Only the initiating action receives a navigation result, never a replayed observable value.
    public func run(_ command: RemoteQuickCommand) async -> RemoteTerminal? {
        guard !Task.isCancelled, !isRunning, command.applies(to: workspace) else { return nil }
        runningCommandID = command.id
        runError = nil
        defer { runningCommandID = nil }
        do {
            let terminal = try await repository.run(commandID: command.id, workspaceID: workspace.id)
            guard !Task.isCancelled, terminal.workspaceID == workspace.id else { return nil }
            return terminal
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { runError = error.localizedDescription }
            return nil
        }
    }
}
