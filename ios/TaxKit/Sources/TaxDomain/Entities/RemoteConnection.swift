import Foundation

/// High-level connection state surfaced to the user interface.
public enum RemoteConnectionState: String, Sendable {
    case connecting
    case online
    case macOffline = "mac_offline"
    case orcaOffline = "orca_offline"
    case incompatible
    case reconnecting
}

/// Fully resolved connection configuration for the remote Mac host.
public struct RemoteConfiguration: Sendable, Equatable {
    public let serverURL: URL
    public let apiKey: String
    public let hostID: String
    public let deviceID: String
    public let e2eeKey: String

    public init(serverURL: URL, apiKey: String, hostID: String, deviceID: String, e2eeKey: String) {
        self.serverURL = serverURL
        self.apiKey = apiKey
        self.hostID = hostID
        self.deviceID = deviceID
        self.e2eeKey = e2eeKey
    }
}
