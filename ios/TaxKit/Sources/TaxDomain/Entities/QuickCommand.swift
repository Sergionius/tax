import Foundation

/// A Quick Command saved in Orca (`terminal-command` or `agent-prompt`).
/// TAX never edits this list; it only reads it on the Mac and launches it.
public struct RemoteQuickCommand: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let scope: String
    public let repoID: String?
    public let action: String
    public let command: String?
    public let appendEnter: Bool?
    public let agent: String?
    public let prompt: String?


    public init(
        id: String,
        label: String,
        scope: String,
        repoID: String?,
        action: String,
        command: String?,
        appendEnter: Bool?,
        agent: String?,
        prompt: String?
    ) {
        self.id = id
        self.label = label
        self.scope = scope
        self.repoID = repoID
        self.action = action
        self.command = command
        self.appendEnter = appendEnter
        self.agent = agent
        self.prompt = prompt
    }

    public var isAgentPrompt: Bool { action == "agent-prompt" }

    /// Orca runs the command once the shell is ready unless it was saved with
    /// `appendEnter=false`; then TAX pastes the text without pressing Enter.
    public var appendsEnter: Bool { appendEnter ?? true }

    /// Short type explanation shown under the command label.
    public var kindSummary: String {
        if isAgentPrompt { return agent.map { "Agent prompt · \($0)" } ?? "Agent prompt" }
        if action == "terminal-command" { return appendsEnter ? "Terminal command" : "Terminal command · pasted without run" }
        return action
    }

    /// Only global commands and commands scoped to this workspace's repository.
    public func applies(to workspace: RemoteWorkspace) -> Bool {
        scope == "global" || (scope == "repo" && repoID == workspace.projectID)
    }
}

public extension Array where Element == RemoteQuickCommand {
    /// Filters by workspace repository while keeping the order returned by Orca.
    func visible(in workspace: RemoteWorkspace) -> [RemoteQuickCommand] {
        filter { $0.applies(to: workspace) }
    }
}
