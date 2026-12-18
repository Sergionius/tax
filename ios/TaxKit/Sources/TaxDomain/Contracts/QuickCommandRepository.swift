import Foundation

/// Typed Quick Command operations of the remote host. TAX never edits the
/// command list; it reads it and launches commands by identifiers only — the
/// host re-reads the command content from Orca. A launch is never repeated
/// automatically after an ambiguous failure.
public protocol QuickCommandRepository: Sendable {
    /// Fetches the host's Quick Commands in the order defined by Orca.
    /// Workspace applicability stays a domain rule (`visible(in:)`); the
    /// repository returns the list exactly as the host reported it.
    func commands(workspaceID: String) async throws -> [RemoteQuickCommand]

    /// Runs one command by identifiers only and returns the terminal the host
    /// launched for it. The command content is fetched by the host; the call
    /// is never repeated automatically.
    func run(commandID: String, workspaceID: String) async throws -> RemoteTerminal
}
