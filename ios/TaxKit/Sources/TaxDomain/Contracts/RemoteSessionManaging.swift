/// Internal lifecycle of the managed remote session. Deliberately distinct
/// from the user-facing `RemoteConnectionState`: the session reports what it
/// is doing, and the layer that surfaces the session to the interface decides
/// which user-facing indicators (if any) a phase produces.
public enum RemoteSessionPhase: String, Sendable, Equatable {
    /// No configuration, or an explicit disconnect cleared it.
    case offline
    /// First connection attempt for the active configuration is in flight.
    case connecting
    /// The E2EE handshake succeeded and `host.hello` was accepted.
    case online
    /// Configured; retrying the connection after a failure with a managed delay.
    case reconnecting
    /// Suspended for background: reconnection cancelled, configuration kept.
    case suspended
    /// `host.hello` reported an incompatible host; no automatic reconnection.
    case incompatible
}

/// Lifecycle ownership of the remote connection. One implementation instance
/// owns the single production connection. Repeated calls are idempotent for
/// one configuration, and a different configuration supersedes the active
/// connection without ever running two connections at once.
public protocol RemoteSessionManaging: Sendable {
    /// Connects to the given configuration. Idempotent for a repeated equal
    /// configuration; a different configuration tears the old connection down
    /// before a new attempt starts.
    func connect(configuration: RemoteConfiguration) async

    /// Resumes a suspended session with its kept configuration. Idempotent:
    /// no-op unless the session is suspended.
    func resume() async

    /// Suspends for background: cancels reconnection and pending requests and
    /// keeps the configuration for `resume()`.
    func suspend() async

    /// Explicit disconnect: cancels reconnection, fails pending requests and
    /// clears the configuration.
    func disconnect() async

    /// Memory-bounded stream of lifecycle phases; every new observer first
    /// receives the current phase.
    func phases() async -> AsyncStream<RemoteSessionPhase>
}
