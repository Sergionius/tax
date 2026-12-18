import Foundation
import Testing
import TaxDomain
@testable import TaxPresentation

@MainActor
struct FileModelTests {
    @Test func editorTracksEditsAndConfirmedSave() async {
        let repository = FeatureFileRepository()
        let model = FileEditorModel(workspaceID: "ws", path: "a.txt", repository: repository)
        await model.load()
        model.edit(text: "changed")
        #expect(model.document?.isModified == true)
        await model.save()
        #expect(model.document?.revision == "r2")
        #expect(model.document?.isModified == false)
    }

    @Test func oldSearchAndOldDirectoryCannotReplaceCurrentResults() async {
        let lists = Responses<[RemoteFileEntry]>()
        let searches = Responses<[RemoteFileEntry]>()
        let model = FileBrowserModel(workspaceID: "ws", repository: FeatureFileRepository(lists: lists, searches: searches))
        let entry = RemoteFileEntry(name: "b", path: "new/b", isDirectory: false, size: 2)
        let first = Task { await model.load() }
        let oldList = await lists.next()
        let search = Task { await model.search("a") }
        let oldSearch = await searches.next()
        let second = Task { await model.load(path: "new") }
        let newList = await lists.next()
        newList.resume(returning: [entry])
        await second.value
        oldList.resume(throwing: RemoteError.notConnected)
        oldSearch.resume(returning: [entry])
        await first.value
        await search.value
        #expect(model.entries == [entry])
        #expect(model.searchResults.isEmpty)
        #expect(model.error == nil)
        #expect(!model.isLoading && !model.isSearching)
    }

    @Test func newerQueryWinsAndClearingSearchInvalidatesPendingResult() async {
        let searches = Responses<[RemoteFileEntry]>()
        let model = FileBrowserModel(workspaceID: "ws", repository: FeatureFileRepository(searches: searches))
        let entry = RemoteFileEntry(name: "ab", path: "ab", isDirectory: false, size: 2)
        let first = Task { await model.search("a") }
        let old = await searches.next()
        let second = Task { await model.search("ab") }
        let fresh = await searches.next()
        fresh.resume(returning: [entry])
        await second.value
        old.resume(returning: [])
        await first.value
        #expect(model.searchResults == [entry])
        let third = Task { await model.search("abc") }
        let late = await searches.next()
        await model.search(" ")
        late.resume(returning: [entry])
        await third.value
        #expect(model.searchResults.isEmpty)
        #expect(!model.isSearching)
    }

    @Test func delayedReloadCannotReplaceNewerDocumentOrEdits() async throws {
        let reads = Responses<RemoteFileDocument>()
        let model = FileEditorModel(workspaceID: "ws", path: "a", repository: FeatureFileRepository(reads: reads))
        let first = Task { await model.load() }
        let old = await reads.next()
        let second = Task { await model.load() }
        let new = await reads.next()
        let document = try await FeatureFileRepository().read(workspaceID: "ws", path: "a")
        new.resume(returning: document)
        await second.value
        model.edit(text: "local")
        old.resume(returning: document)
        await first.value
        #expect(model.document?.text == "local")
        #expect(model.document?.isModified == true)
        #expect(!model.isLoading)
    }

    @Test func editDuringSaveRemainsDirtyAfterConfirmation() async {
        let writes = Responses<RemoteFileSaveConfirmation>()
        let model = FileEditorModel(workspaceID: "ws", path: "a", repository: FeatureFileRepository(writes: writes))
        await model.load()
        model.edit(text: "sent")
        let save = Task { await model.save() }
        let reply = await writes.next()
        model.edit(text: "newer")
        reply.resume(returning: .init(revision: "r2"))
        await save.value
        #expect(model.document?.text == "newer")
        #expect(model.document?.savedData == Data("sent".utf8))
        #expect(model.document?.revision == "r2")
        #expect(model.document?.isModified == true)
        #expect(!model.isSaving)
    }

    @Test func conflictKeepsEditsUntilExplicitReload() async {
        let writes = Responses<RemoteFileSaveConfirmation>()
        let model = FileEditorModel(workspaceID: "ws", path: "a", repository: FeatureFileRepository(writes: writes))
        await model.load()
        model.edit(text: "unsaved")
        let save = Task { await model.save() }
        let reply = await writes.next()
        reply.resume(throwing: RemoteError.fileConflict)
        await save.value
        #expect(model.hasConflict)
        #expect(model.document?.text == "unsaved")
        await model.load()
        #expect(!model.hasConflict)
        #expect(model.document?.isModified == false)
    }

    @Test func browserCreatesScreenScopedEditor() {
        let model = FileBrowserModel(workspaceID: "ws", path: "folder", repository: FeatureFileRepository())
        let entry = RemoteFileEntry(name: "a.txt", path: "folder/a.txt", isDirectory: false, size: 1)
        let editor = model.editor(for: entry)
        #expect(editor.workspaceID == "ws")
        #expect(editor.path == "folder/a.txt")
    }
}
