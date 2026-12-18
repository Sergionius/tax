import Foundation

/// An entry in a remote directory listing.
public struct RemoteFileEntry: Identifiable, Hashable, Sendable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: Int?

    public var id: String { path }


    public init(name: String, path: String, isDirectory: Bool, size: Int?) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
    }
}

/// A opened remote document: the local edit buffer together with the revision
/// it was loaded at and the last snapshot confirmed as saved by the server.
public struct RemoteFileDocument: Identifiable, Equatable, Sendable {
    public var workspaceID: String
    public var path: String
    public var kind: String
    public var data: Data
    public var revision: String
    public var savedData: Data

    public var id: String { "\(workspaceID):\(path)" }
    public var isModified: Bool { data != savedData }
    public var text: String { String(data: data, encoding: .utf8) ?? "" }

    public init(
        workspaceID: String,
        path: String,
        kind: String,
        data: Data,
        revision: String,
        savedData: Data
    ) {
        self.workspaceID = workspaceID
        self.path = path
        self.kind = kind
        self.data = data
        self.revision = revision
        self.savedData = savedData
    }
}

/// The host's confirmation of a successful save: the revision the host stored
/// for exactly the data snapshot that was sent. Applying it is the caller's
/// job — the snapshot it sent becomes the saved state, while edits made
/// during the save stay unsaved.
public struct RemoteFileSaveConfirmation: Equatable, Sendable {
    public let revision: String

    public init(revision: String) {
        self.revision = revision
    }
}
