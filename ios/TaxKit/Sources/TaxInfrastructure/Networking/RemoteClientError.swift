import Foundation

/// Transport-level failures surfaced by the remote client and crypto session.
enum RemoteClientError: LocalizedError, Sendable {
    case invalidConfiguration, invalidKey, invalidFrame, disconnected, listenerAlreadyActive, server(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Configure server URL, API key, host ID, device ID, and encryption key."
        case .invalidKey: "The encryption key must be a 256-bit base64url value."
        case .invalidFrame: "The remote host returned an invalid encrypted frame."
        case .disconnected: "The remote host disconnected."
        case .listenerAlreadyActive: "Another event listener is already attached to this client."
        case let .server(message): message
        }
    }
}
