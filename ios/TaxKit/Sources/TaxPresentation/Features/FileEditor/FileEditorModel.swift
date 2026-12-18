import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class FileEditorModel {
    public let workspaceID: String
    public let path: String
    public private(set) var document: RemoteFileDocument?
    public var isLoading: Bool { request.isLoading }
    public private(set) var isSaving = false
    public private(set) var hasConflict = false
    public var error: String? { saveError ?? request.error }
    private var saveError: String?
    private let repository: any FileRepository
    private let request = LatestLoad<RemoteFileDocument>()

    public init(workspaceID: String, path: String, repository: any FileRepository) {
        self.workspaceID = workspaceID
        self.path = path
        self.repository = repository
    }

    func clearError() {
        saveError = nil
        request.clearError()
    }

    func dismissConflict() { hasConflict = false }

    public func load() async {
        guard !isSaving, !Task.isCancelled else { return }
        saveError = nil
        await request.run { [repository, workspaceID, path] in
            try await repository.read(workspaceID: workspaceID, path: path)
        } apply: { value in
            guard value.workspaceID == workspaceID, value.path == path else { return }
            document = value
            hasConflict = false
        }
    }

    public func edit(_ data: Data) {
        guard let document, document.data != data else { return }
        request.cancel()
        self.document?.data = data
    }

    public func edit(text: String) { edit(Data(text.utf8)) }

    public func save(force: Bool = false) async {
        guard !Task.isCancelled, !isSaving, !isLoading, let snapshot = document, snapshot.isModified else { return }
        isSaving = true
        saveError = nil
        hasConflict = false
        defer { isSaving = false }
        do {
            let confirmation = try await repository.write(
                workspaceID: workspaceID, path: path, data: snapshot.data,
                expectedRevision: snapshot.revision, force: force
            )
            guard !Task.isCancelled, document?.id == snapshot.id else { return }
            // Confirm the submitted bytes, not any edits made while awaiting the host.
            document?.revision = confirmation.revision
            document?.savedData = snapshot.data
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if (error as? RemoteError) == .fileConflict { hasConflict = true }
            else { saveError = error.localizedDescription }
        }
    }
}
