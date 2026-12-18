import Foundation

/// A terminal inside a workspace, as reported by the Mac host.
public struct RemoteTerminal: Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceID: String
    public let title: String
    public let connected: Bool
    public let writable: Bool
    public let columns: Int?
    public let rows: Int?


    public init(
        id: String,
        workspaceID: String,
        title: String,
        connected: Bool,
        writable: Bool,
        columns: Int?,
        rows: Int?
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.connected = connected
        self.writable = writable
        self.columns = columns
        self.rows = rows
    }
}
