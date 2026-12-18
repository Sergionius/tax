import Foundation
import TaxDomain

struct QuickCommandDTO: Decodable {
    let id: String
    let label: String
    let scope: String
    let repoID: String?
    let action: String
    let command: String?
    let appendEnter: Bool?
    let agent: String?
    let prompt: String?

    enum CodingKeys: String, CodingKey {
        case id, label, scope, action, command, agent, prompt
        case repoID = "repo_id"
        case appendEnter = "append_enter"
    }

    var domain: RemoteQuickCommand {
        RemoteQuickCommand(id: id, label: label, scope: scope, repoID: repoID, action: action, command: command, appendEnter: appendEnter, agent: agent, prompt: prompt)
    }
}

struct QuickCommandListResponseDTO: Decodable {
    let workspaceID: String
    let commands: [QuickCommandDTO]

    enum CodingKeys: String, CodingKey {
        case commands
        case workspaceID = "workspace_id"
    }
}
