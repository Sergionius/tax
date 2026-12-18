import Foundation
import TaxDomain

struct FileEntryDTO: Decodable {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int?

    enum CodingKeys: String, CodingKey {
        case name, path, size
        case isDirectory = "is_directory"
    }

    var domain: RemoteFileEntry { RemoteFileEntry(name: name, path: path, isDirectory: isDirectory, size: size) }
}

struct FileListResponseDTO: Decodable {
    let workspaceID: String
    let path: String
    let entries: [FileEntryDTO]

    enum CodingKeys: String, CodingKey { case entries, workspaceID = "workspace_id", path }
}

struct FileSearchResponseDTO: Decodable {
    let workspaceID: String
    let query: String
    let entries: [FileEntryDTO]

    enum CodingKeys: String, CodingKey { case entries, workspaceID = "workspace_id", query }
}

struct FileReadResponseDTO: Decodable {
    let workspaceID: String
    let path: String
    let kind: String
    let dataB64: String
    let revision: String

    enum CodingKeys: String, CodingKey {
        case path, kind, revision
        case workspaceID = "workspace_id"
        case dataB64 = "data_b64"
    }
}

struct FileWriteResponseDTO: Decodable {
    let workspaceID: String
    let path: String
    let revision: String
    let saved: Bool

    enum CodingKeys: String, CodingKey { case path, revision, saved, workspaceID = "workspace_id" }
}
