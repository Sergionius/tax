import Foundation

/// A remote destination extracted from a push notification.
public struct RemoteDeepLink: Codable, Equatable, Sendable {
    public let hostID: String
    public let workspaceID: String?
    public let terminalID: String?

    public init(hostID: String, workspaceID: String?, terminalID: String?) {
        self.hostID = hostID
        self.workspaceID = workspaceID
        self.terminalID = terminalID
    }
}
