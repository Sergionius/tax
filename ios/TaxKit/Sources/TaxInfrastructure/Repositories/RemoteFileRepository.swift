import Foundation
import TaxDomain

/// File repository over the one shared `RemoteSession`. It builds the control
/// commands with the exact server request fields, encodes file data as
/// base64, decodes the responses into domain values and never opens a
/// connection of its own. Reads and listings are matched to their answers;
/// a write carries an operation id like the transitional store always sent,
/// returns only after the host confirmed it, and its confirmation belongs to
/// exactly the data snapshot that was sent. `file_conflict` refusals surface
/// as `RemoteError.fileConflict`, separated from generic protocol errors, and
/// a write is never repeated automatically.
public struct RemoteFileRepository: FileRepository {
    private enum Command {
        static let fileList = "file.list"
        static let fileSearch = "file.search"
        static let fileRead = "file.read"
        static let fileWrite = "file.write"
        static let fileConflictCode = "file_conflict"
    }

    private let session: RemoteSession

    public init(session: RemoteSession) {
        self.session = session
    }

    public func list(workspaceID: String, path: String, limit: Int) async throws -> [RemoteFileEntry] {
        let envelope = try await fileRequest(
            Command.fileList,
            payload: ["workspace_id": .string(workspaceID), "path": .string(path), "limit": .int(limit)]
        )
        let response: FileListResponseDTO = try decodeResult(envelope.payload, operation: Command.fileList)
        // The result must belong to the directory that was asked for.
        guard response.workspaceID == workspaceID, response.path == path else {
            throw RemoteError.invalidResponse(
                "\(Command.fileList) answered for \(response.workspaceID):\(response.path) instead of \(workspaceID):\(path)"
            )
        }
        return response.entries.map(\.domain)
    }

    public func search(workspaceID: String, query: String, limit: Int) async throws -> [RemoteFileEntry] {
        let envelope = try await fileRequest(
            Command.fileSearch,
            payload: ["workspace_id": .string(workspaceID), "query": .string(query), "limit": .int(limit)]
        )
        let response: FileSearchResponseDTO = try decodeResult(envelope.payload, operation: Command.fileSearch)
        // The result must belong to the query that was asked for.
        guard response.workspaceID == workspaceID, response.query == query else {
            throw RemoteError.invalidResponse(
                "\(Command.fileSearch) answered for \(response.workspaceID):\"\(response.query)\" instead of \(workspaceID):\"\(query)\""
            )
        }
        return response.entries.map(\.domain)
    }

    public func read(workspaceID: String, path: String) async throws -> RemoteFileDocument {
        let envelope = try await fileRequest(
            Command.fileRead,
            payload: ["workspace_id": .string(workspaceID), "path": .string(path)]
        )
        let response: FileReadResponseDTO = try decodeResult(envelope.payload, operation: Command.fileRead)
        // The result must belong to the workspace that was asked for.
        guard response.workspaceID == workspaceID else {
            throw RemoteError.invalidResponse(
                "\(Command.fileRead) answered for workspace \(response.workspaceID) instead of \(workspaceID)"
            )
        }
        guard let data = Data(base64Encoded: response.dataB64) else {
            throw RemoteError.invalidResponse("\(Command.fileRead) returned an undecodable data payload")
        }
        // A freshly opened document starts unmodified at the revision the
        // host reported; the path is the host's normalized form of the
        // requested relative path.
        return RemoteFileDocument(
            workspaceID: workspaceID,
            path: response.path,
            kind: response.kind,
            data: data,
            revision: response.revision,
            savedData: data
        )
    }

    public func write(
        workspaceID: String,
        path: String,
        data: Data,
        expectedRevision: String,
        force: Bool
    ) async throws -> RemoteFileSaveConfirmation {
        // The snapshot is sent exactly as given; `force` passes through the
        // caller's explicit decision unchanged.
        let envelope = try await fileRequest(
            Command.fileWrite,
            operationID: UUID().uuidString,
            payload: [
                "workspace_id": .string(workspaceID),
                "path": .string(path),
                "data_b64": .string(data.base64EncodedString()),
                "expected_revision": .string(expectedRevision),
                "force": .bool(force)
            ]
        )
        let response: FileWriteResponseDTO = try decodeResult(envelope.payload, operation: Command.fileWrite)
        // The confirmation must belong to the file that was written and must
        // actually have been applied.
        guard response.workspaceID == workspaceID, response.path == path else {
            throw RemoteError.invalidResponse(
                "\(Command.fileWrite) answered for \(response.workspaceID):\(response.path) instead of \(workspaceID):\(path)"
            )
        }
        guard response.saved else {
            throw RemoteError.invalidResponse("\(Command.fileWrite) was not applied by the host")
        }
        // The revision describes the content that was sent, so the caller can
        // mark exactly that snapshot saved and keep newer edits unsaved.
        return RemoteFileSaveConfirmation(revision: response.revision)
    }

    /// Sends one file command and maps host refusals before they reach the
    /// caller: a `file_conflict` refusal is a distinct, recoverable condition
    /// (reload or an explicit forced overwrite), never a generic protocol
    /// error.
    private func fileRequest(
        _ type: String,
        operationID: String? = nil,
        payload: [String: JSONValue]
    ) async throws -> RemoteControlEnvelope {
        do {
            return try await session.request(type: type, operationID: operationID, payload: payload)
        } catch let error as RemoteError {
            if case let .server(code, _) = error, code == Command.fileConflictCode {
                throw RemoteError.fileConflict
            }
            throw error
        }
    }
}
