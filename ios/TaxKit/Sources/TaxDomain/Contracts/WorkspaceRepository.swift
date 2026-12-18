import Foundation

/// Typed workspace and terminal operations of the remote host. Implementations
/// share one connection and never open their own; the contract carries only
/// domain values and typed errors — no transport, envelope or JSON detail
/// crosses this boundary.
public protocol WorkspaceRepository: Sendable {
    /// Fetches the workspaces exposed by the host, in host order.
    func workspaces() async throws -> [RemoteWorkspace]

    /// Fetches the terminals of one workspace, in host order.
    func terminals(workspaceID: String) async throws -> [RemoteTerminal]

    /// Creates a terminal and returns it exactly as the host confirmed it.
    /// The call returns only after the confirmation; refreshing the list
    /// afterwards sees the confirmed state, and no artificial waiting delays
    /// exist on the way.
    func createTerminal(workspaceID: String, title: String?) async throws -> RemoteTerminal

    /// Renames a terminal; returns only after the host accepted the change,
    /// so callers update their data after a confirmed rename.
    func renameTerminal(terminalID: String, title: String) async throws

    /// Closes a terminal; returns only after the host accepted the closure,
    /// so callers update their data after a confirmed close.
    func closeTerminal(terminalID: String) async throws
}
