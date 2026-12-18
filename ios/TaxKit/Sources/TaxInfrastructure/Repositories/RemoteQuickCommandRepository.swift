import Foundation
import TaxDomain

/// Quick Command repository over the one shared `RemoteSession`. It builds
/// the control commands, decodes the server responses into domain values and
/// never opens a connection of its own. Launches carry identifiers only — the
/// host re-reads the command content from Orca — and are never repeated
/// automatically after an ambiguous failure.
public struct RemoteQuickCommandRepository: QuickCommandRepository {
    private enum Command {
        static let quickCommandList = "quick_command.list"
        static let quickCommandRun = "quick_command.run"
    }

    private let session: RemoteSession

    public init(session: RemoteSession) {
        self.session = session
    }

    public func commands(workspaceID: String) async throws -> [RemoteQuickCommand] {
        let envelope = try await session.request(
            type: Command.quickCommandList,
            operationID: UUID().uuidString,
            payload: ["workspace_id": .string(workspaceID)]
        )
        let response: QuickCommandListResponseDTO = try decodeResult(envelope.payload, operation: Command.quickCommandList)
        // The result must belong to the workspace that was asked for.
        guard response.workspaceID == workspaceID else {
            throw RemoteError.invalidResponse(
                "\(Command.quickCommandList) answered for workspace \(response.workspaceID) instead of \(workspaceID)"
            )
        }
        // The host order is the Orca order; workspace filtering stays the
        // domain rule `visible(in:)` on the returned commands.
        return response.commands.map(\.domain)
    }

    public func run(commandID: String, workspaceID: String) async throws -> RemoteTerminal {
        let envelope = try await session.request(
            type: Command.quickCommandRun,
            operationID: UUID().uuidString,
            payload: ["workspace_id": .string(workspaceID), "command_id": .string(commandID)]
        )
        let response: TerminalResponseDTO = try decodeResult(envelope.payload, operation: Command.quickCommandRun)
        guard response.terminal.workspaceID == workspaceID else {
            throw RemoteError.invalidResponse(
                "\(Command.quickCommandRun) returned a terminal for workspace \(response.terminal.workspaceID) instead of \(workspaceID)"
            )
        }
        return response.terminal.domain
    }
}
