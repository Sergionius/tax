import CryptoKit
import Foundation
import Testing
import TaxDomain
@testable import TaxInfrastructure

/// Deterministic repository scenarios over the managed `RemoteSession`, the
/// transport fake and a host-side crypto peer: command formation, payload and
/// response decoding, workspace correspondence, typed failures and identifier
/// matching. Managed time keeps every scenario free of real delays.
struct WorkspaceRepositoryTests {
    private static let key = Data(0..<32).base64EncodedString()
    private static let sessionID = Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!
    private static let salt = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!
    private static let configuration = RemoteConfiguration(
        serverURL: URL(string: "https://relay.example")!, apiKey: "key", hostID: "mac", deviceID: "phone", e2eeKey: key
    )

    // MARK: - Fixtures

    private static let workspaceJSON: [String: JSONValue] = [
        "id": .string("ws-1"), "project_id": .string("repo-1"), "project_name": .string("Tax"),
        "path": .string("/workspace/Tax"), "branch": .string("main"), "display_name": .string("Tax"),
        "terminal_count": .int(2), "agent_state": .string("idle")
    ]

    private static func terminalJSON(id: String, workspaceID: String = "ws-1", title: String) -> [String: JSONValue] {
        [
            "id": .string(id), "workspace_id": .string(workspaceID), "title": .string(title),
            "connected": .bool(true), "writable": .bool(true), "columns": .int(80), "rows": .int(24)
        ]
    }

    // MARK: - Workspaces

    @Test func workspacesDecodeIntoDomainValuesInHostOrder() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.workspaces() }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "workspace.list")
        #expect(request.operationID == nil)

        let second: [String: JSONValue] = [
            "id": .string("ws-2"), "project_id": .string("repo-2"), "project_name": .string("Orca"),
            "path": .string("/workspace/Orca"), "branch": .string("develop"), "display_name": .string("Orca"),
            "terminal_count": .int(0), "agent_state": .string("running")
        ]
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspaces": .array([.object(Self.workspaceJSON), .object(second)])]
        )
        let workspaces = try await task.value
        #expect(workspaces.map(\.id) == ["ws-1", "ws-2"])
        #expect(workspaces[0].projectID == "repo-1")
        #expect(workspaces[0].terminalCount == 2)
        #expect(workspaces[1].agentState == "running")
    }

    @Test func emptyWorkspaceListReturnsAnEmptyArray() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.workspaces() }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: ["workspaces": .array([])])
        #expect(try await task.value.isEmpty)
    }

    // MARK: - Terminal list and workspace correspondence

    @Test func terminalListDecodesAndChecksTheWorkspaceCorrespondence() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.terminals(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "terminal.list")
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")

        try await Self.respond(
            to: request, on: bundle,
            payload: [
                "workspace_id": .string("ws-1"),
                "terminals": .array([
                    .object(Self.terminalJSON(id: "t-1", title: "build")),
                    .object(Self.terminalJSON(id: "t-2", title: "watch"))
                ])
            ]
        )
        let terminals = try await task.value
        #expect(terminals.map(\.id) == ["t-1", "t-2"])
        #expect(terminals.allSatisfy { $0.workspaceID == "ws-1" })
    }

    @Test func terminalListForAnotherWorkspaceIsRejected() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.terminals(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-other"), "terminals": .array([])]
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("terminal.list answered for workspace ws-other instead of ws-1"))
    }

    // MARK: - Create: the server-returned terminal, no artificial delays

    @Test func createTerminalReturnsExactlyTheConfirmedTerminal() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.createTerminal(workspaceID: "ws-1", title: "build") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "terminal.create")
        #expect(request.operationID != nil)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")
        #expect(request.payload.value["title"]?.string == "build")
        #expect(request.payload.value.count == 2)

        try await Self.respond(
            to: request, on: bundle,
            payload: ["terminal": .object(Self.terminalJSON(id: "t-9", title: "build"))]
        )
        let terminal = try await task.value
        #expect(terminal == RemoteTerminal(
            id: "t-9", workspaceID: "ws-1", title: "build", connected: true, writable: true, columns: 80, rows: 24
        ))
        // The only managed wait is the request timeout: creation uses the
        // confirmation terminal instead of sleeping and refreshing.
        #expect(await bundle.time.sleepCount == 1)
    }

    @Test func createTerminalWithAnEmptyTitleSendsNoTitleKey() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.createTerminal(workspaceID: "ws-1", title: nil) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.payload.value.count == 1)
        #expect(request.payload.value["title"] == nil)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["terminal": .object(Self.terminalJSON(id: "t-9", title: ""))]
        )
        #expect(try await task.value.id == "t-9")
    }

    @Test func createTerminalFromAnotherWorkspaceIsRejected() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.createTerminal(workspaceID: "ws-1", title: nil) }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["terminal": .object(Self.terminalJSON(id: "t-9", workspaceID: "ws-other", title: "x"))]
        )
        let error = try await Self.finishedRemoteError(task)
        guard case .invalidResponse = error else {
            Issue.record("expected invalidResponse, got \(error)")
            return
        }
    }

    // MARK: - Rename and close: acceptance required

    @Test func renameTerminalReturnsOnlyAfterAcceptance() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.renameTerminal(terminalID: "t-1", title: "renamed") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "terminal.rename")
        #expect(request.operationID != nil)
        #expect(request.payload.value["terminal_id"]?.string == "t-1")
        #expect(request.payload.value["title"]?.string == "renamed")

        try await Self.respond(to: request, on: bundle, payload: ["accepted": .bool(true)])
        _ = try await task.value // Returns without throwing once accepted.
    }

    @Test func closeTerminalReturnsOnlyAfterAcceptance() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.closeTerminal(terminalID: "t-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "terminal.close")
        #expect(request.payload.value["terminal_id"]?.string == "t-1")

        try await Self.respond(to: request, on: bundle, payload: ["accepted": .bool(true)])
        _ = try await task.value
    }

    @Test func missingAcceptanceSurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.renameTerminal(terminalID: "t-1", title: "renamed") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: ["accepted": .bool(false)])
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("terminal.rename was not accepted by the host"))
    }

    // MARK: - Typed failures

    @Test func serverRefusalSurfacesAsTypedServerError() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.terminals(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.feed(
            RemoteControlEnvelope(
                version: 1, type: "protocol.error", requestID: request.requestID, operationID: nil,
                payload: DataValue(["ok": .bool(false), "code": .string("unknown_workspace"), "message": .string("no such workspace")])
            ),
            on: bundle
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .server(code: "unknown_workspace", message: "no such workspace"))
    }

    @Test func malformedResultSurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.workspaces() }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        // A string where the contract promises an array of workspaces.
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: ["workspaces": .string("nope")])
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("workspace.list returned an unexpected result shape"))
    }

    @Test func missingResultKeySurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.terminals(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: ["workspace_id": .string("ws-1")])
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("terminal.list returned an unexpected result shape"))
    }

    @Test func callsBeforeTheSessionIsOnlineFailAsNotConnected() async throws {
        let bundle = try Self.makeBundle()
        do {
            _ = try await bundle.repository.workspaces()
            Issue.record("expected notConnected")
        } catch let error as RemoteError {
            #expect(error == .notConnected)
        }
    }

    // MARK: - Identifier matching

    @Test func activeTerminalCanSubscribeAgainAfterResumeWithoutBlockingTheReader() async throws {
        // Each connection needs a distinct socket: a delayed close of the old
        // reader must not close a test double that has already been reopened.
        let source = TransportSource()
        let time = ManualSessionTime()
        let session = RemoteSession(time: time, reconnectDelay: .seconds(1), requestTimeout: .seconds(30)) { _ in
            try await RemoteClient(transport: source.current(), key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        }
        let terminal = RemoteTerminalRepository(session: session)
        for epoch in 1...2 {
            let transport = await source.replace()
            let bundle = Bundle(transport: transport,
                peer: try HostCryptoPeer(key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt),
                reader: try DeviceFrameReader(key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt),
                time: time, session: session, repository: RemoteWorkspaceRepository(session: session))
            if epoch == 1 { await session.connect(configuration: Self.configuration) }
            else { await session.resume() }
            try await Self.waitUpTo(.seconds(2)) { await transport.isReceivePending }
            try await Self.feed(.init(version: 1, type: "host.hello", requestID: "hello", operationID: nil, payload: DataValue()), on: bundle)
            try await Self.waitUpTo(.seconds(2)) { await session.phase == .online }
            let subscribe = Task { try await terminal.activate(terminalID: "term", viewport: .init(columns: 52, rows: 35)) }
            defer { subscribe.cancel() }
            try await Self.waitUpTo(.seconds(2)) { await transport.sent.count >= 2 }
            let request = try await Self.sentControlEnvelope(at: 1, bundle: bundle)
            #expect(request.type == "terminal.subscribe")
            #expect(request.payload.value["columns"]?.int == 52)
            try await Self.respond(to: request, on: bundle, payload: ["terminal_id": .string("term"), "stream_id": .int(epoch), "generation": .int(epoch)])
            let bytes = Data([UInt8(epoch)])
            let snapshot = RemoteTerminalFrame(opcode: .snapshot, streamID: UInt32(epoch), generation: UInt64(epoch), sequence: 1, payload: bytes)
            await bundle.transport.feed(.data(try bundle.peer.encrypt(channel: 2, plaintext: snapshot.encoded())))
            try await Self.waitUpTo(.seconds(2)) { await bundle.session.terminalSubscription.registration?.streamID == UInt32(epoch) }
            try await subscribe.value
            var iterator = await terminal.events().makeAsyncIterator()
            let event = try await iterator.next()
            #expect(event == .snapshot(bytes))
            #expect(await transport.sent.count == 2)
            if epoch == 1 { await session.suspend() }
        }
        await session.disconnect()
    }

    @Test func outOfOrderResultsReachTheirOwnRepositoryCalls() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let workspacesTask = Task { try await repository.workspaces() }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let terminalsTask = Task { try await repository.terminals(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 3 }

        // The answers arrive in the opposite order of the requests.
        let first = try await Self.sentControlEnvelope(at: 1, bundle: bundle)
        let second = try await Self.sentControlEnvelope(at: 2, bundle: bundle)
        #expect(first.type == "workspace.list")
        #expect(second.type == "terminal.list")

        try await Self.respond(
            to: second, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "terminals": .array([.object(Self.terminalJSON(id: "t-1", title: "watch"))])]
        )
        try await Self.respond(to: first, on: bundle, payload: ["workspaces": .array([.object(Self.workspaceJSON)])])

        let workspaces = try await workspacesTask.value
        let terminals = try await terminalsTask.value
        #expect(workspaces.map(\.id) == ["ws-1"])
        #expect(terminals.map(\.id) == ["t-1"])
    }

    // MARK: - Fixtures and helpers

    private struct Bundle {
        let transport: WebSocketTransportFake
        let peer: HostCryptoPeer
        let reader: DeviceFrameReader
        let time: ManualSessionTime
        let session: RemoteSession
        let repository: RemoteWorkspaceRepository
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
            repository: RemoteWorkspaceRepository(session: session)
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

    private static func waitUpTo(_ duration: Duration, until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + duration
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                throw WebSocketTransportFakeError.injected("condition not met within \(duration)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Opens the device-to-host frames recorded by the transport fake, so tests
/// can assert the exact command bytes and echo the matching request id.
/// Mirrors `HostCryptoPeer` with the swapped direction: the device sends with
/// the first key half, direction 1.
final class DeviceFrameReader {
    private let deviceKey: SymmetricKey
    private let hostID: Data
    private let deviceID: Data
    private let sessionID: Data
    private var lastSequence: UInt64?

    init(key: String, hostID: String, deviceID: String, sessionID: Data, salt: Data) throws {
        guard let secret = Self.base64URLDecoded(key) else { throw RemoteClientError.invalidKey }
        self.hostID = Data(hostID.utf8)
        self.deviceID = Data(deviceID.utf8)
        self.sessionID = sessionID
        let info = Data("tax-remote-v1\0".utf8) + self.hostID + Data([0]) + self.deviceID + Data([0]) + sessionID
        let material = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info, outputByteCount: 64)
        let bytes = material.withUnsafeBytes { Data($0) }
        deviceKey = SymmetricKey(data: bytes.prefix(32))
    }

    func decrypt(_ frame: Data) throws -> Data {
        guard frame.count >= 26, frame[0] == 1 else { throw RemoteClientError.invalidFrame }
        let channel = frame[1]
        let sequence: UInt64 = frame[2 ..< 10].reduce(0) { ($0 << 8) | UInt64($1) }
        if let lastSequence, sequence <= lastSequence { throw RemoteClientError.invalidFrame }
        let nonce = try ChaChaPoly.Nonce(data: Self.integerData(UInt32(1)) + Self.integerData(sequence))
        let box = try ChaChaPoly.SealedBox(
            nonce: nonce,
            ciphertext: frame[10 ..< frame.count - 16],
            tag: frame.suffix(16)
        )
        let plaintext = try ChaChaPoly.open(box, using: deviceKey, authenticating: aad(channel: channel, sequence: sequence))
        lastSequence = sequence
        return plaintext
    }

    private func aad(channel: UInt8, sequence: UInt64) -> Data {
        Data([1, channel, 1]) + Self.integerData(sequence) + sessionID + hostID + Data([0]) + deviceID
    }

    private static func integerData<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func base64URLDecoded(_ value: String) -> Data? {
        var normalized = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        return Data(base64Encoded: normalized)
    }
}
