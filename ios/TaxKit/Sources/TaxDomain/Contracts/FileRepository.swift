import Foundation

/// Typed file operations of the remote host over workspace-scoped relative
/// paths. Implementations share one connection and never open their own; the
/// contract carries only domain values and typed errors — no transport,
/// envelope, base64 or JSON detail crosses this boundary.
public protocol FileRepository: Sendable {
    /// Fetches one page of a directory listing in host order (directories
    /// first, names sorted case-insensitively by the host). The path is
    /// relative to the workspace root; the empty path is the root itself.
    func list(workspaceID: String, path: String, limit: Int) async throws -> [RemoteFileEntry]

    /// Searches files by filename inside the workspace, in host order. The
    /// search is bounded by the host; content is never searched.
    func search(workspaceID: String, query: String, limit: Int) async throws -> [RemoteFileEntry]

    /// Reads one file and returns the freshly opened document: the loaded
    /// content marked as saved at the revision the host reported, so it never
    /// starts out as modified.
    func read(workspaceID: String, path: String) async throws -> RemoteFileDocument

    /// Saves one data snapshot. The call returns only after the host
    /// confirmed the write, and the confirmation carries the revision of
    /// exactly the snapshot that was sent — edits made while the save was in
    /// flight are not covered by it and stay locally unsaved. The write fails
    /// with `RemoteError.fileConflict` when the file changed on the host
    /// since `expectedRevision`; overwriting the host copy requires an
    /// explicit `force: true`, which must only happen after an explicit user
    /// action — implementations and callers never force on their own. A write
    /// is never repeated automatically after an ambiguous failure.
    func write(
        workspaceID: String,
        path: String,
        data: Data,
        expectedRevision: String,
        force: Bool
    ) async throws -> RemoteFileSaveConfirmation
}
