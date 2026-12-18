import Foundation
import TaxDomain

/// Workspace and terminal repository over the one shared `RemoteSession`. It
/// builds the control commands, decodes the server responses into domain
/// values and never opens a connection of its own. Every call waits for the
/// host's answer: create returns the confirmed terminal, rename and close
/// return only after `accepted`, and no artificial delays exist on the way.
public struct RemoteWorkspaceRepository: WorkspaceRepository {
    private enum Command {
        static let workspaceList = "workspace.list"
        static let terminalList = "terminal.list"
        static let terminalCreate = "terminal.create"
        static let terminalRename = "terminal.rename"
        static let terminalClose = "terminal.close"
    }

    private let session: RemoteSession

    public init(session: RemoteSession) {
        self.session = session
    }

    public func workspaces() async throws -> [RemoteWorkspace] {
        let envelope = try await session.request(type: Command.workspaceList)
        let response: WorkspaceListResponseDTO = try decodeResult(envelope.payload, operation: Command.workspaceList)
        return response.workspaces.map(\.domain)
    }

    public func terminals(workspaceID: String) async throws -> [RemoteTerminal] {
        let envelope = try await session.request(
            type: Command.terminalList,
            payload: ["workspace_id": .string(workspaceID)]
        )
        let response: TerminalListResponseDTO = try decodeResult(envelope.payload, operation: Command.terminalList)
        // The result must belong to the workspace that was asked for.
        guard response.workspaceID == workspaceID else {
            throw RemoteError.invalidResponse(
                "\(Command.terminalList) answered for workspace \(response.workspaceID ?? "unknown") instead of \(workspaceID)"
            )
        }
        return response.terminals.map(\.domain)
    }

    public func createTerminal(workspaceID: String, title: String?) async throws -> RemoteTerminal {
        var payload: [String: JSONValue] = ["workspace_id": .string(workspaceID)]
        if let title, !title.isEmpty { payload["title"] = .string(title) }
        let envelope = try await session.request(
            type: Command.terminalCreate,
            operationID: UUID().uuidString,
            payload: payload
        )
        let response: TerminalResponseDTO = try decodeResult(envelope.payload, operation: Command.terminalCreate)
        // Use the terminal exactly as the server returned it; a list refresh
        // afterwards happens in the caller, after this confirmation.
        guard response.terminal.workspaceID == workspaceID else {
            throw RemoteError.invalidResponse(
                "\(Command.terminalCreate) returned a terminal for workspace \(response.terminal.workspaceID) instead of \(workspaceID)"
            )
        }
        return response.terminal.domain
    }

    public func renameTerminal(terminalID: String, title: String) async throws {
        let envelope = try await session.request(
            type: Command.terminalRename,
            operationID: UUID().uuidString,
            payload: ["terminal_id": .string(terminalID), "title": .string(title)]
        )
        try Self.confirmAcceptance(envelope, operation: Command.terminalRename)
    }

    public func closeTerminal(terminalID: String) async throws {
        let envelope = try await session.request(
            type: Command.terminalClose,
            operationID: UUID().uuidString,
            payload: ["terminal_id": .string(terminalID)]
        )
        try Self.confirmAcceptance(envelope, operation: Command.terminalClose)
    }

    /// Rename and close are applied by callers only after the host confirmed
    /// with `accepted`; anything else is a contract violation.
    private static func confirmAcceptance(_ envelope: RemoteControlEnvelope, operation: String) throws {
        let response: AcceptedResponseDTO = try decodeResult(envelope.payload, operation: operation)
        guard response.accepted else {
            throw RemoteError.invalidResponse("\(operation) was not accepted by the host")
        }
    }
}
