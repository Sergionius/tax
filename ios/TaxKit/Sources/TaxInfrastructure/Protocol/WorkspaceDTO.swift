import Foundation
import TaxDomain

struct WorkspaceDTO: Decodable {
    let id: String
    let projectID: String
    let projectName: String
    let path: String
    let branch: String
    let displayName: String
    let terminalCount: Int
    let agentState: String

    enum CodingKeys: String, CodingKey {
        case id, path, branch
        case projectID = "project_id"
        case projectName = "project_name"
        case displayName = "display_name"
        case terminalCount = "terminal_count"
        case agentState = "agent_state"
    }

    var domain: RemoteWorkspace {
        RemoteWorkspace(id: id, projectID: projectID, projectName: projectName, path: path, branch: branch, displayName: displayName, terminalCount: terminalCount, agentState: agentState)
    }
}

struct TerminalDTO: Decodable {
    let id: String
    let workspaceID: String
    let title: String
    let connected: Bool
    let writable: Bool
    let columns: Int?
    let rows: Int?

    enum CodingKeys: String, CodingKey {
        case id, title, connected, writable, columns, rows
        case workspaceID = "workspace_id"
    }

    var domain: RemoteTerminal {
        RemoteTerminal(id: id, workspaceID: workspaceID, title: title, connected: connected, writable: writable, columns: columns, rows: rows)
    }
}

struct WorkspaceListResponseDTO: Decodable { let workspaces: [WorkspaceDTO] }

struct TerminalListResponseDTO: Decodable {
    let workspaceID: String?
    let terminals: [TerminalDTO]

    enum CodingKeys: String, CodingKey {
        case terminals
        case workspaceID = "workspace_id"
    }
}

struct TerminalResponseDTO: Decodable { let terminal: TerminalDTO }
struct AcceptedResponseDTO: Decodable { let accepted: Bool }

func decodeResult<T: Decodable>(_ payload: DataValue, operation: String) throws -> T {
    do {
        let data = try JSONEncoder().encode(payload)
        return try JSONDecoder().decode(T.self, from: data)
    } catch {
        throw RemoteError.invalidResponse("\(operation) returned an unexpected result shape")
    }
}
