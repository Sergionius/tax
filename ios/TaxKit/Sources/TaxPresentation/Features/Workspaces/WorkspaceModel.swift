import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class WorkspaceModel {
    public let workspace: RemoteWorkspace
    public let quickCommands: QuickCommandsModel
    public private(set) var terminals: [RemoteTerminal] = []
    public private(set) var actionError: String?
    public var isLoadingTerminals: Bool { request.isLoading }
    public var terminalError: String? { request.error }
    private let request = LatestLoad<[RemoteTerminal]>()
    private let repository: any WorkspaceRepository

    public init(workspace: RemoteWorkspace, workspaces: any WorkspaceRepository, commands: any QuickCommandRepository) {
        self.workspace = workspace
        repository = workspaces
        quickCommands = QuickCommandsModel(workspace: workspace, repository: commands)
    }

    func clearActionError() { actionError = nil }

    public func load() async {
        async let inventory: Void = loadTerminals()
        async let commands: Void = quickCommands.load()
        _ = await (inventory, commands)
    }

    public func loadTerminals() async {
        await request.run { [repository, workspace] in
            try await repository.terminals(workspaceID: workspace.id)
        } apply: { terminals = $0 }
    }

    public func createTerminal(title: String?) async {
        await perform {
            let terminal = try await repository.createTerminal(workspaceID: workspace.id, title: title)
            try Task.checkCancellation()
            request.cancel()
            if !terminals.contains(where: { $0.id == terminal.id }) { terminals.append(terminal) }
        }
    }

    public func renameTerminal(_ terminal: RemoteTerminal, title: String) async {
        await perform {
            try await repository.renameTerminal(terminalID: terminal.id, title: title)
            await loadTerminals()
        }
    }

    public func closeTerminal(_ terminal: RemoteTerminal) async {
        await perform {
            try await repository.closeTerminal(terminalID: terminal.id)
            try Task.checkCancellation()
            request.cancel()
            terminals.removeAll { $0.id == terminal.id }
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !Task.isCancelled else { return }
        actionError = nil
        do { try await action() }
        catch { if !Task.isCancelled, !(error is CancellationError) { actionError = error.localizedDescription } }
    }
}
