import Foundation
import Testing
import TaxDomain

/// Domain rules of file entries, documents and save confirmations: the real
/// wire shapes of host entries, the unmodified start of opened documents and
/// the snapshot semantics a save confirmation guarantees.
struct FileDocumentTests {
    @Test func directoryEntryRepresentsNullSize() {
        let entry = RemoteFileEntry(name: "docs", path: "docs", isDirectory: true, size: nil)
        #expect(entry.id == "docs")
        #expect(entry.isDirectory)
        #expect(entry.size == nil)
    }

    @Test func binaryDocumentKeepsDataAndDegradesTextGracefully() {
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF])
        let document = RemoteFileDocument(
            workspaceID: "ws-1", path: "logo.png", kind: "image", data: bytes, revision: "rev-1", savedData: bytes
        )
        #expect(document.kind == "image")
        #expect(document.data == bytes)
        // Binary content is preserved; the text view degrades to empty
        // instead of losing bytes.
        #expect(document.text == "")
        #expect(!document.isModified)
    }

    @Test func saveConfirmationCoversOnlyTheSnapshotThatWasSent() {
        let snapshot = Data("sent".utf8)
        var document = RemoteFileDocument(
            workspaceID: "ws-1", path: "README.md", kind: "text", data: snapshot, revision: "rev-0", savedData: snapshot
        )
        #expect(!document.isModified)

        // The user edits while the save is in flight.
        document.data = Data("edited during save".utf8)
        #expect(document.isModified)

        // Applying the confirmation to the sent snapshot — never to the
        // current buffer — keeps the newer edit unsaved.
        let confirmation = RemoteFileSaveConfirmation(revision: "rev-1")
        document.revision = confirmation.revision
        document.savedData = snapshot
        #expect(document.isModified, "the edit made during the save stays unsaved")
    }

    @Test func saveConfirmationsCompareByRevision() {
        #expect(RemoteFileSaveConfirmation(revision: "rev-2") == RemoteFileSaveConfirmation(revision: "rev-2"))
        #expect(RemoteFileSaveConfirmation(revision: "rev-2") != RemoteFileSaveConfirmation(revision: "rev-3"))
    }
}
