import Foundation

/// Typed failures of the remote session and its requests, shared with domain
/// consumers. Transport-level detail stays in infrastructure error types and
/// is mapped here at the session boundary.
public enum RemoteError: Error, Sendable, Equatable, LocalizedError {
    /// A request was attempted while the session is not online.
    case notConnected
    /// The connection dropped (or was torn down) while requests were pending.
    case connectionLost
    /// The managed timeout elapsed before a response arrived.
    case requestTimedOut
    /// The result belonged to a superseded connection generation.
    case staleConnection
    /// `host.hello` reported an incompatible host.
    case incompatibleHost(missingCapabilities: [String])
    /// The server answered with `protocol.error`.
    case server(code: String?, message: String)
    /// The server answered a request, but the result did not match the
    /// expected response shape, so no domain value could be produced.
    case invalidResponse(String)
    /// The host rejected a file write with `file_conflict`: the file changed
    /// on the host since the revision the caller read. Reloading the file or
    /// an explicit forced overwrite are the ways forward; nothing is
    /// overwritten silently.
    case fileConflict

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "The remote session is not connected."
        case .connectionLost:
            "The connection to the remote host was lost."
        case .requestTimedOut:
            "The remote host did not answer in time."
        case .staleConnection:
            "The result belonged to a superseded connection."
        case let .incompatibleHost(missing):
            missing.isEmpty
                ? "This Orca version is incompatible."
                : "This Orca version is incompatible. Missing: \(missing.joined(separator: ", "))."
        case let .server(_, message):
            message
        case let .invalidResponse(detail):
            "The remote host sent an unexpected response: \(detail)."
        case .fileConflict:
            "The file changed on the remote host since it was loaded. Reload it or overwrite it explicitly."
        }
    }
}
