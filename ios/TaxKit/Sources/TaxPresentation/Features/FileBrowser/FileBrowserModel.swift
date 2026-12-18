import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class FileBrowserModel {
    public let workspaceID: String
    public private(set) var path: String
    public private(set) var entries: [RemoteFileEntry] = []
    public private(set) var searchResults: [RemoteFileEntry] = []
    public var isLoading: Bool { listing.isLoading }
    public var isSearching: Bool { searchRequest.isLoading }
    public var error: String? { searchRequest.error ?? listing.error }
    private let repository: any FileRepository
    private let listing = LatestLoad<[RemoteFileEntry]>()
    private let searchRequest = LatestLoad<[RemoteFileEntry]>()

    public init(workspaceID: String, path: String = "", repository: any FileRepository) {
        self.workspaceID = workspaceID
        self.path = path
        self.repository = repository
    }

    func clearError() {
        listing.clearError()
        searchRequest.clearError()
    }

    public func load(path newPath: String? = nil) async {
        guard !Task.isCancelled else { return }
        if let newPath, newPath != path {
            path = newPath
            entries = []
            searchRequest.cancel()
            searchResults = []
        }
        await listing.run { [repository, workspaceID, path] in
            try await repository.list(workspaceID: workspaceID, path: path, limit: 200)
        } apply: { entries = $0 }
    }

    public func search(_ query: String) async {
        guard !Task.isCancelled else { return }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchResults = []
        guard !query.isEmpty else {
            searchRequest.cancel()
            return
        }
        await searchRequest.run { [repository, workspaceID] in
            try await repository.search(workspaceID: workspaceID, query: query, limit: 100)
        } apply: { searchResults = $0 }
    }

    public func editor(for entry: RemoteFileEntry) -> FileEditorModel {
        FileEditorModel(workspaceID: workspaceID, path: entry.path, repository: repository)
    }
}
