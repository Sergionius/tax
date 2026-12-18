import CryptoKit
import Foundation
import Testing
import TaxDomain
@testable import TaxInfrastructure

/// Deterministic file repository scenarios over the managed `RemoteSession`,
/// the transport fake and a host-side crypto peer: existing server request
/// fields, base64 snapshot fidelity, document kind decoding, echo checks,
/// typed conflict separation, save confirmation and wait cancellation.
/// Managed time keeps every scenario free of real delays.
struct FileRepositoryTests {
    private static let key = Data(0..<32).base64EncodedString()
    private static let sessionID = Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!
    private static let salt = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!
    private static let configuration = RemoteConfiguration(
        serverURL: URL(string: "https://relay.example")!, apiKey: "key", hostID: "mac", deviceID: "phone", e2eeKey: key
    )

    // MARK: - Fixtures

    private static let textData = Data("hello workspace\n".utf8)

    private static func entryJSON(name: String, path: String, isDirectory: Bool, size: Int?) -> [String: JSONValue] {
        [
            "name": .string(name),
            "path": .string(path),
            "is_directory": .bool(isDirectory),
            "size": size.map { .int($0) } ?? .null
        ]
    }

    private static func readPayload(kind: String, path: String, data: Data, revision: String = "rev-1") -> [String: JSONValue] {
        [
            "workspace_id": .string("ws-1"),
            "path": .string(path),
            "kind": .string(kind),
            "data_b64": .string(data.base64EncodedString()),
            "revision": .string(revision)
        ]
    }

    // MARK: - List

    @Test func listSendsTheExistingRequestFieldsAndDecodesEntriesInHostOrder() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.list(workspaceID: "ws-1", path: "docs", limit: 200) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "file.list")
        #expect(request.operationID == nil)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")
        #expect(request.payload.value["path"]?.string == "docs")
        #expect(request.payload.value["limit"]?.int == 200)
        #expect(request.payload.value.count == 3)

        try await Self.respond(
            to: request, on: bundle,
            payload: [
                "workspace_id": .string("ws-1"),
                "path": .string("docs"),
                "entries": .array([
                    .object(Self.entryJSON(name: "notes", path: "docs/notes", isDirectory: true, size: nil)),
                    .object(Self.entryJSON(name: "README.md", path: "docs/README.md", isDirectory: false, size: 16))
                ])
            ]
        )
        let entries = try await task.value
        #expect(entries.map(\.path) == ["docs/notes", "docs/README.md"])
        #expect(entries[0].isDirectory)
        #expect(entries[0].size == nil)
        #expect(!entries[1].isDirectory)
        #expect(entries[1].size == 16)
    }

    @Test func emptyDirectoryDecodesToAnEmptyArray() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.list(workspaceID: "ws-1", path: "", limit: 200) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.payload.value["path"]?.string == "")
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "path": .string(""), "entries": .array([])]
        )
        #expect(try await task.value.isEmpty)
    }

    @Test func listAnswerForAnotherDirectoryIsRejected() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.list(workspaceID: "ws-1", path: "docs", limit: 200) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "path": .string("other"), "entries": .array([])]
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("file.list answered for ws-1:other instead of ws-1:docs"))
    }

    // MARK: - Search

    @Test func searchSendsQueryAndLimitAndDecodesFilenameResults() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.search(workspaceID: "ws-1", query: "read", limit: 100) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "file.search")
        #expect(request.operationID == nil)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")
        #expect(request.payload.value["query"]?.string == "read")
        #expect(request.payload.value["limit"]?.int == 100)
        #expect(request.payload.value.count == 3)

        try await Self.respond(
            to: request, on: bundle,
            payload: [
                "workspace_id": .string("ws-1"),
                "query": .string("read"),
                "entries": .array([.object(Self.entryJSON(name: "README.md", path: "README.md", isDirectory: false, size: 12))])
            ]
        )
        let entries = try await task.value
        #expect(entries.map(\.name) == ["README.md"])
        #expect(entries[0].path == "README.md")
    }

    @Test func searchAnswerForAnotherQueryIsRejected() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.search(workspaceID: "ws-1", query: "read", limit: 100) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: [
                "workspace_id": .string("ws-1"), "query": .string("other"), "entries": .array([])
            ]
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("file.search answered for ws-1:\"other\" instead of ws-1:\"read\""))
    }

    // MARK: - Read: text and binary documents

    @Test func readSendsTheExistingRequestFieldsAndDecodesATextDocument() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.read(workspaceID: "ws-1", path: "docs/README.md") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "file.read")
        #expect(request.operationID == nil)
        #expect(request.payload.value.count == 2)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")
        #expect(request.payload.value["path"]?.string == "docs/README.md")

        try await Self.respond(to: request, on: bundle, payload: Self.readPayload(kind: "text", path: "docs/README.md", data: Self.textData))
        let document = try await task.value
        #expect(document.workspaceID == "ws-1")
        #expect(document.path == "docs/README.md")
        #expect(document.kind == "text")
        #expect(document.data == Self.textData)
        #expect(document.revision == "rev-1")
        // A freshly opened document starts unmodified.
        #expect(document.savedData == Self.textData)
        #expect(!document.isModified)
        #expect(document.text == "hello workspace\n")
    }

    @Test func readDecodesABinaryImageDocumentByteForByte() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.read(workspaceID: "ws-1", path: "logo.png") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF])
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: Self.readPayload(kind: "image", path: "logo.png", data: png))
        let document = try await task.value
        #expect(document.kind == "image")
        #expect(document.data == png)
        #expect(document.savedData == png)
        #expect(!document.isModified)
    }

    @Test func readWithCorruptedBase64SurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.read(workspaceID: "ws-1", path: "docs/README.md") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        var payload = Self.readPayload(kind: "text", path: "docs/README.md", data: Self.textData)
        payload["data_b64"] = .string("not-base64!")
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: payload)
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("file.read returned an undecodable data payload"))
    }

    @Test func readWithMalformedPayloadSurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.read(workspaceID: "ws-1", path: "docs/README.md") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        // A revision of the wrong shape violates the response contract.
        var payload = Self.readPayload(kind: "text", path: "docs/README.md", data: Self.textData)
        payload["revision"] = .int(7)
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: payload)
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("file.read returned an unexpected result shape"))
    }

    // MARK: - Write: confirmation of the sent snapshot

    @Test func writeSendsTheExactSnapshotAndReturnsTheConfirmedRevision() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let snapshot = Data("saved content".utf8)
        let task = Task {
            try await repository.write(workspaceID: "ws-1", path: "docs/README.md", data: snapshot, expectedRevision: "rev-1", force: false)
        }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "file.write")
        #expect(request.operationID != nil)
        #expect(request.payload.value.count == 5)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")
        #expect(request.payload.value["path"]?.string == "docs/README.md")
        // The snapshot arrives on the wire exactly as it was given.
        #expect(request.payload.value["data_b64"]?.string == snapshot.base64EncodedString())
        #expect(request.payload.value["expected_revision"]?.string == "rev-1")
        #expect(request.payload.value["force"]?.bool == false)

        try await Self.respond(
            to: request, on: bundle,
            payload: [
                "workspace_id": .string("ws-1"),
                "path": .string("docs/README.md"),
                "revision": .string("rev-2"),
                "saved": .bool(true)
            ]
        )
        let confirmation = try await task.value
        #expect(confirmation == RemoteFileSaveConfirmation(revision: "rev-2"))
    }

    @Test func forcedOverwriteSendsForceTrueOnlyAfterTheCallerAsks() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let snapshot = Data("overwrite".utf8)
        let task = Task {
            try await repository.write(workspaceID: "ws-1", path: "docs/README.md", data: snapshot, expectedRevision: "rev-1", force: true)
        }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        // The repository never forces on its own: true arrives because the
        // caller explicitly asked for it.
        #expect(request.payload.value["force"]?.bool == true)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "path": .string("docs/README.md"), "revision": .string("rev-9"), "saved": .bool(true)]
        )
        #expect(try await task.value.revision == "rev-9")
    }

    @Test func unappliedWriteSurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task {
            try await repository.write(workspaceID: "ws-1", path: "docs/README.md", data: Data("x".utf8), expectedRevision: "rev-1", force: false)
        }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "path": .string("docs/README.md"), "revision": .string("rev-2"), "saved": .bool(false)]
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("file.write was not applied by the host"))
    }

    @Test func writeAnswerForAnotherPathIsRejected() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task {
            try await repository.write(workspaceID: "ws-1", path: "docs/README.md", data: Data("x".utf8), expectedRevision: "rev-1", force: false)
        }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "path": .string("other.md"), "revision": .string("rev-2"), "saved": .bool(true)]
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("file.write answered for ws-1:other.md instead of ws-1:docs/README.md"))
    }

    // MARK: - Conflict separation and typed failures

    @Test func fileConflictSurfacesAsItsOwnTypedError() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task {
            try await repository.write(workspaceID: "ws-1", path: "docs/README.md", data: Data("x".utf8), expectedRevision: "rev-1", force: false)
        }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.feed(
            RemoteControlEnvelope(
                version: 1, type: "protocol.error", requestID: request.requestID, operationID: nil,
                payload: DataValue([
                    "ok": .bool(false), "code": .string("file_conflict"), "message": .string("file changed since it was read")
                ])
            ),
            on: bundle
        )
        // Distinct from `.server` and every other failure: the caller can
        // offer reload and explicit overwrite instead of a generic error.
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .fileConflict)
    }

    @Test func otherServerRefusalsStayGenericServerErrors() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.read(workspaceID: "ws-1", path: "missing.txt") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.feed(
            RemoteControlEnvelope(
                version: 1, type: "protocol.error", requestID: request.requestID, operationID: nil,
                payload: DataValue(["ok": .bool(false), "code": .string("not_found"), "message": .string("no such file")])
            ),
            on: bundle
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .server(code: "not_found", message: "no such file"))
    }

    @Test func callsBeforeTheSessionIsOnlineFailAsNotConnected() async throws {
        let bundle = try Self.makeBundle()
        do {
            _ = try await bundle.repository.read(workspaceID: "ws-1", path: "docs/README.md")
            Issue.record("expected notConnected")
        } catch let error as RemoteError {
            #expect(error == .notConnected)
        }
    }

    // MARK: - Wait cancellation

    @Test func cancellingTheWaitFailsTheCallWithoutResending() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task {
            try await repository.write(workspaceID: "ws-1", path: "docs/README.md", data: Data("ambiguous".utf8), expectedRevision: "rev-1", force: false)
        }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        task.cancel()
        // The write was already sent: the outcome stays ambiguous and the
        // repository completes the wait once with cancellation, never by
        // repeating the mutation.
        try await Self.finishedCancellation(task)
        #expect(await bundle.transport.sent.count == 2)
    }

    // MARK: - Fixtures and helpers

    private struct Bundle {
        let transport: WebSocketTransportFake
        let peer: HostCryptoPeer
        let reader: DeviceFrameReader
        let time: ManualSessionTime
        let session: RemoteSession
        let repository: RemoteFileRepository
    }

    private static func makeBundle() throws -> Bundle {
        let transport = WebSocketTransportFake()
        let peer = try HostCryptoPeer(key: key, hostID: "mac", deviceID: "phone", sessionID: sessionID, salt: salt)
        let reader = try DeviceFrameReader(key: key, hostID: "mac", deviceID: "phone", sessionID: sessionID, salt: salt)
        let time = ManualSessionTime()
        let session = RemoteSession(time: time, reconnectDelay: .seconds(1), requestTimeout: .seconds(30)) { _ in
            try RemoteClient(transport: transport, key: key, hostID: "mac", deviceID: "phone", sessionID: sessionID, salt: salt)
        }
        return Bundle(
            transport: transport, peer: peer, reader: reader, time: time, session: session,
            repository: RemoteFileRepository(session: session)
        )
    }

    private static func makeOnlineBundle() async throws -> Bundle {
        let bundle = try makeBundle()
        await bundle.session.connect(configuration: configuration)
        try await waitUpTo(.seconds(2)) { await bundle.transport.isReceivePending }
        try await feed(
            RemoteControlEnvelope(
                version: 1, type: "host.hello", requestID: "hello", operationID: nil,
                payload: DataValue(["diagnostic": .object(["state": .string("ok")])])
            ),
            on: bundle
        )
        try await waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
        return bundle
    }

    /// Decrypts and decodes one recorded device-to-host control frame.
    private static func sentControlEnvelope(at index: Int, bundle: Bundle) async throws -> RemoteControlEnvelope {
        let sent = await bundle.transport.sent
        guard case let .data(frame) = sent[index] else {
            Issue.record("expected a binary control frame at \(index)")
            throw WebSocketTransportFakeError.injected("no control frame")
        }
        let plaintext = try bundle.reader.decrypt(frame)
        return try JSONDecoder().decode(RemoteControlEnvelope.self, from: plaintext)
    }

    private static func lastSentControlEnvelope(_ bundle: Bundle) async throws -> RemoteControlEnvelope {
        let count = await bundle.transport.sent.count
        return try await sentControlEnvelope(at: count - 1, bundle: bundle)
    }

    /// Answers a request with `operation.result` carrying the same request id.
    private static func respond(
        to request: RemoteControlEnvelope, on bundle: Bundle, payload: [String: JSONValue]
    ) async throws {
        try await feed(
            RemoteControlEnvelope(
                version: 1, type: "operation.result", requestID: request.requestID,
                operationID: request.operationID, payload: DataValue(payload)
            ),
            on: bundle
        )
    }

    private static func feed(_ envelope: RemoteControlEnvelope, on bundle: Bundle) async throws {
        let plaintext = try JSONEncoder().encode(envelope)
        let frame = try bundle.peer.encrypt(channel: 1, plaintext: plaintext)
        await bundle.transport.feed(.data(frame))
    }

    /// Awaits the task and returns its typed `RemoteError`; records an issue
    /// when the call unexpectedly succeeded or failed with another error.
    private static func finishedRemoteError<T: Sendable>(_ task: Task<T, any Error>) async throws -> RemoteError {
        do {
            _ = try await task.value
        } catch {
            guard let remote = error as? RemoteError else {
                Issue.record("expected RemoteError, got \(error)")
                throw WebSocketTransportFakeError.injected("not a RemoteError")
            }
            return remote
        }
        Issue.record("expected the call to fail")
        throw WebSocketTransportFakeError.injected("expected the call to fail")
    }

    /// Awaits a cancelled task; records an issue when the call unexpectedly
    /// succeeded or failed with anything but `CancellationError`.
    private static func finishedCancellation<T: Sendable>(_ task: Task<T, any Error>) async throws {
        do {
            _ = try await task.value
            Issue.record("expected the call to be cancelled")
        } catch is CancellationError {
            return
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
    }

    private static func waitUpTo(_ duration: Duration, until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + duration
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                Issue.record("condition not met within \(duration)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
