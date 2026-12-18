import Foundation

/// A workspace exposed by the Mac host.
public struct RemoteWorkspace: Identifiable, Hashable, Sendable {
    public let id: String
    public let projectID: String
    public let projectName: String
    public let path: String
    public let branch: String
    public let displayName: String
    public let terminalCount: Int
    public let agentState: String


    public init(
        id: String,
        projectID: String,
        projectName: String,
        path: String,
        branch: String,
        displayName: String,
        terminalCount: Int,
        agentState: String
    ) {
        self.id = id
        self.projectID = projectID
        self.projectName = projectName
        self.path = path
        self.branch = branch
        self.displayName = displayName
        self.terminalCount = terminalCount
        self.agentState = agentState
    }
}
