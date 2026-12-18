import CryptoKit
import Foundation
import Testing
import TaxDomain
@testable import TaxInfrastructure

/// Deterministic session scenarios over the real client and the replaceable
/// transport fake: lifecycle phases, reconnection with managed time, response
/// matching and the exactly-once completion of pending requests.
struct RemoteSessionTests {
    private static let key = Data(0..<32).base64EncodedString()
    private static let sessionID = Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!
    private static let salt = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!

    private static let firstConfiguration = RemoteConfiguration(
        serverURL: URL(string: "https://relay.example")!, apiKey: "key-one", hostID: "mac", deviceID: "phone", e2eeKey: key
    )
    private static let secondConfiguration = RemoteConfiguration(
        serverURL: URL(string: "https://relay.example")!, apiKey: "key-two", hostID: "mac-other", deviceID: "phone", e2eeKey: key
    )

    // MARK: - Response matching

    @Test func outOfOrderResponsesReachTheirOwnWaiters() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let first = Self.startRequest(bundle.session, requestID: "r1")
        let second = Self.startRequest(bundle.session, requestID: "r2")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 3 }

        // The answers arrive in the opposite order of the requests.
        try await Self.feed(Self.resultEnvelope(requestID: "r2", marker: "second"), from: bundle.peer, to: bundle.transport)
        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "first"), from: bundle.peer, to: bundle.transport)

        try await Self.waitUpTo(.seconds(2)) { await first.outcome.isFinished }
        try await Self.waitUpTo(.seconds(2)) { await second.outcome.isFinished }
        #expect(await first.outcome.envelope?.payload.value["marker"]?.string == "first")
        #expect(await second.outcome.envelope?.payload.value["marker"]?.string == "second")
    }

    @Test func unknownRequestIDDoesNotAffectPendingOperations() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let request = Self.startRequest(bundle.session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        // A response for an id nobody waits on must not touch the pending one.
        try await Self.feed(Self.resultEnvelope(requestID: "unknown-id", marker: "stray"), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.unhandledRequestIDs == ["unknown-id"] }

        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "own"), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.envelope?.payload.value["marker"]?.string == "own")
        #expect(await bundle.recorder.unhandledRequestIDs == ["unknown-id"])
    }

    @Test func duplicateResponseCompletesTheWaitOnlyOnce() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let request = Self.startRequest(bundle.session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "only-once"), from: bundle.peer, to: bundle.transport)
        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "replay"), from: bundle.peer, to: bundle.transport)

        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.envelope?.payload.value["marker"]?.string == "only-once")
        // The repeated delivery falls through to the unhandled seam instead
        // of completing the wait a second time.
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.unhandledRequestIDs == ["r1"] }
    }

    // MARK: - Cancellation, timeout, send failure

    @Test func cancellationBeforeSendCompletesTheWaitOnceWithoutSending() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let request = Self.startRequest(bundle.session, requestID: "r1")
        request.task.cancel()
        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.error is CancellationError)
        // Nothing beyond the handshake ever reached the transport.
        #expect(await bundle.transport.sent.count == 1)
    }

    @Test func cancellationAfterSendCompletesTheWaitOnceAndTheLateResponseIsIgnored() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let request = Self.startRequest(bundle.session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        request.task.cancel()
        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.error is CancellationError)

        // The response racing (or following) the cancellation must not complete
        // anything: the wait already ended exactly once.
        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "late"), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.unhandledRequestIDs == ["r1"] }
    }

    @Test func cancellationTimeoutAndResponseRaceCompletesTheWaitOnce() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let request = Self.startRequest(bundle.session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        // Cancellation and timeout race; a response arriving immediately
        // afterward must be ignored. A duplicate continuation resume would
        // trap, so successful completion proves exactly-once cleanup.
        let time = bundle.time
        let transport = bundle.transport
        let envelope = Self.resultEnvelope(requestID: "r1", marker: "raced")
        let encrypted = try bundle.peer.encrypt(channel: 1, plaintext: JSONEncoder().encode(envelope))
        async let cancellation: Void = { request.task.cancel() }()
        async let timeout: Void = time.advance()
        async let response: Void = transport.feed(.data(encrypted))
        _ = await (cancellation, timeout, response)

        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await bundle.session.phase == .online)
    }

    @Test func timeoutCompletesTheWaitExactlyOnce() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let request = Self.startRequest(bundle.session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        // Managed time: the timeout fires as soon as the manual source advances.
        await bundle.time.advance()
        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.isRemoteError(.requestTimedOut))

        // The late response must not complete the finished wait a second time.
        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "after-timeout"), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.unhandledRequestIDs == ["r1"] }
    }

    @Test func failedSendCompletesTheWaitExactlyOnce() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)
        await bundle.transport.failNextSend(with: WebSocketTransportFakeError.injected("relay closed the write"))

        let request = Self.startRequest(bundle.session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.error is WebSocketTransportFakeError)
    }

    // MARK: - Connection loss and generation fencing

    @Test func connectionLossCompletesEveryPendingWaitExactlyOnce() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        let first = Self.startRequest(bundle.session, requestID: "r1")
        let second = Self.startRequest(bundle.session, requestID: "r2")
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 3 }

        // The managed request timeouts also sleep on the injected time source,
        // so the reconnect delay is asserted as one more sleep than before the
        // drop, not as an absolute count.
        let sleepsBeforeDrop = await bundle.time.sleepCount

        // Simulated drop: the pending receive throws and the reader fails.
        await bundle.transport.close()

        try await Self.waitUpTo(.seconds(2)) { await first.outcome.isFinished }
        try await Self.waitUpTo(.seconds(2)) { await second.outcome.isFinished }
        #expect(await first.outcome.isRemoteError(.connectionLost))
        #expect(await second.outcome.isRemoteError(.connectionLost))
        // The session schedules a managed reconnect instead of retrying the
        // commands themselves.
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.reconnecting }
        try await Self.waitUpTo(.seconds(2)) { await bundle.time.sleepCount > sleepsBeforeDrop }
    }

    @Test func staleGenerationWorkIsExcludedFromTheNewConnection() async throws {
        let source = TransportSource()
        let firstFake = await source.current()
        let peer = try HostCryptoPeer(key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        let time = ManualSessionTime()
        let session = RemoteSession(
            time: time,
            reconnectDelay: .seconds(1),
            requestTimeout: .seconds(30)
        ) { _ in
            let transport = await source.current()
            return try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        }
        let recorder = EventRecorder()
        let bundle = Bundle(transport: firstFake, peer: peer, time: time, session: session, recorder: recorder)

        try await bringOnline(bundle, configuration: Self.firstConfiguration)
        let request = Self.startRequest(session, requestID: "r1")
        try await Self.waitUpTo(.seconds(2)) { await firstFake.sent.count == 2 }

        // A different configuration supersedes the active lifecycle: the old
        // waiter fails with connection loss, generation 2 starts on a new fake.
        let secondFake = await source.replace()
        await session.connect(configuration: Self.secondConfiguration)
        try await Self.waitUpTo(.seconds(2)) { await request.outcome.isFinished }
        #expect(await request.outcome.isRemoteError(.connectionLost))

        try await Self.waitUpTo(.seconds(2)) { await secondFake.isReceivePending }
        try await Self.feed(Self.helloEnvelope(), from: peer, to: secondFake)
        try await Self.waitUpTo(.seconds(2)) { await session.phase == RemoteSessionPhase.online }
        #expect(await firstFake.isClosed)

        // The previous generation's response can never complete anything on
        // the new connection: it lands on the unhandled seam.
        try await Self.feed(Self.resultEnvelope(requestID: "r1", marker: "stale"), from: peer, to: secondFake)
        try await Self.waitUpTo(.seconds(2)) { await recorder.unhandledRequestIDs == ["r1"] }

        // The new generation still serves its own requests.
        let fresh = Self.startRequest(session, requestID: "r2")
        try await Self.waitUpTo(.seconds(2)) { await secondFake.sent.count == 2 }
        try await Self.feed(Self.resultEnvelope(requestID: "r2", marker: "fresh"), from: peer, to: secondFake)
        try await Self.waitUpTo(.seconds(2)) { await fresh.outcome.isFinished }
        #expect(await fresh.outcome.envelope?.payload.value["marker"]?.string == "fresh")
    }

    // MARK: - Lifecycle: idempotency, reconnection, cancellation

    @Test func parallelConnectAndResumeAreIdempotentForOneConfiguration() async throws {
        let bundle = try makeBundle()
        let session = bundle.session
        async let first: Void = session.connect(configuration: Self.firstConfiguration)
        async let second: Void = session.connect(configuration: Self.firstConfiguration)
        async let third: Void = session.resume()
        _ = await (first, second, third)

        // The lifecycle calls book one attempt synchronously, but the client
        // factory/transport connection runs in its owned task.
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.connectCount == 1 }
        // Exactly one connection attempt exists for the repeated calls.
        #expect(await bundle.transport.connectCount == 1)
        #expect(await bundle.session.phase == RemoteSessionPhase.connecting)

        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
    }

    @Test func rapidBackgroundActiveCyclesDuringConnectionUseOnlyCurrentTransport() async throws {
        let source = TransportSource()
        let first = await source.current()
        let peer = try HostCryptoPeer(key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        let time = ManualSessionTime()
        let session = RemoteSession(time: time, reconnectDelay: .seconds(1), requestTimeout: .seconds(30)) { _ in
            let transport = await source.current()
            return try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        }

        await session.connect(configuration: Self.firstConfiguration)
        try await Self.waitUpTo(.seconds(2)) { await first.isReceivePending }
        await session.suspend()
        #expect(await session.phase == .suspended)

        let second = await source.replace()
        await session.resume()
        try await Self.waitUpTo(.seconds(2)) { await second.isReceivePending }
        try await Self.feed(Self.helloEnvelope(), from: peer, to: second)
        try await Self.waitUpTo(.seconds(2)) { await session.phase == .online }
        #expect(await first.isClosed)
        #expect(await second.connectCount == 1)

        // Another active/background/active transition is idempotent and only
        // establishes one replacement connection.
        await session.suspend()
        let third = await source.replace()
        await session.resume()
        try await Self.waitUpTo(.seconds(2)) { await third.isReceivePending }
        try await Self.feed(Self.helloEnvelope(), from: peer, to: third)
        try await Self.waitUpTo(.seconds(2)) { await session.phase == .online }
        #expect(await third.connectCount == 1)
        await session.disconnect()
    }

    @Test func failedAttemptSchedulesManagedReconnectAndRecovers() async throws {
        let bundle = try makeBundle()
        await bundle.transport.failNextConnect(with: WebSocketTransportFakeError.injected("relay unreachable"))

        await bundle.session.connect(configuration: Self.firstConfiguration)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.reconnecting }
        // The managed delay is pending: the failed attempt never opened a
        // connection and no retry happens without the time source advancing.
        #expect(await bundle.transport.connectCount == 0)
        try await Self.waitUpTo(.seconds(2)) { await bundle.time.sleepCount == 1 }

        await bundle.time.advance()
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.connectCount == 1 }
        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
    }

    @Test func explicitDisconnectCancelsScheduledReconnect() async throws {
        let bundle = try makeBundle()
        await bundle.transport.failNextConnect(with: WebSocketTransportFakeError.injected("relay unreachable"))
        await bundle.session.connect(configuration: Self.firstConfiguration)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.reconnecting }

        await bundle.session.disconnect()
        #expect(await bundle.session.phase == RemoteSessionPhase.offline)

        // Even if the pending managed delay resolves, the configuration is
        // gone and no further connection is opened.
        await bundle.time.advance()
        #expect(await bundle.transport.connectCount == 0)
        #expect(await bundle.session.phase == RemoteSessionPhase.offline)
    }

    @Test func suspendCancelsReconnectAndResumeReestablishes() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        // Simulated drop: the reader fails and a managed reconnect is scheduled.
        await bundle.transport.close()
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.reconnecting }

        await bundle.session.suspend()
        #expect(await bundle.session.phase == RemoteSessionPhase.suspended)
        // Even if the pending managed delay resolves, suspension keeps the
        // connection down.
        await bundle.time.advance()
        #expect(await bundle.transport.connectCount == 1)
        #expect(await bundle.session.phase == RemoteSessionPhase.suspended)

        await bundle.session.resume()
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.connectCount == 2 }
        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
    }

    @Test func configurationChangeCancelsScheduledReconnect() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)
        await bundle.transport.close()
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.reconnecting }

        // The new configuration supersedes the pending reconnect immediately.
        await bundle.session.connect(configuration: Self.secondConfiguration)
        #expect(await bundle.session.phase == RemoteSessionPhase.connecting)
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.connectCount == 2 }

        await bundle.time.advance()
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.connectCount == 2 }
        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
    }

    @Test func incompatibleHostStopsReconnecting() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        try await Self.feed(
            Self.helloEnvelope(state: "incompatible", missing: ["cap.one", "cap.two"]),
            from: bundle.peer,
            to: bundle.transport
        )
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.incompatible }
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.incompatibleReports.count == 1 }
        #expect(await bundle.recorder.incompatibleReports == [["cap.one", "cap.two"]])
        // Incompatibility never schedules a reconnect loop.
        #expect(await bundle.time.sleepCount == 0)

        // An explicit retry of the same configuration is still possible.
        await bundle.session.connect(configuration: Self.firstConfiguration)
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.connectCount == 2 }
        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
    }

    // MARK: - Routing seams and phase observation

    @Test func streamErrorsAndTerminalFramesReachTheirSeams() async throws {
        let bundle = try makeBundle()
        try await bringOnline(bundle, configuration: Self.firstConfiguration)

        // A stream-scoped protocol error (terminal identity, no request of its
        // own) is separated from unhandled traffic.
        try await Self.feed(
            Self.errorEnvelope(requestID: "stream-1", code: "error", message: "terminal stream failed", terminalID: "t1"),
            from: bundle.peer,
            to: bundle.transport
        )
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.streamErrorRequestIDs == ["stream-1"] }
        #expect(await bundle.recorder.unhandledRequestIDs.isEmpty)

        // A binary terminal frame reaches the terminal seam.
        let frame = RemoteTerminalFrame(opcode: .snapshot, streamID: 7, generation: 1, sequence: 1, payload: Data("SNAPSHOT".utf8))
        let encrypted = try bundle.peer.encrypt(channel: 2, plaintext: frame.encoded())
        await bundle.transport.feed(.data(encrypted))
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.terminalFrameStreamIDs == [7] }
    }

    @Test func phaseObservationReplaysCurrentStateToNewObservers() async throws {
        let bundle = try makeBundle()
        await Self.wire(seams: bundle.session, recorder: bundle.recorder)

        var fromStart = await bundle.session.phases().makeAsyncIterator()
        #expect(await fromStart.next() == RemoteSessionPhase.offline)

        await bundle.session.connect(configuration: Self.firstConfiguration)

        // A late observer immediately receives the actual phase.
        var lateObserver = await bundle.session.phases().makeAsyncIterator()
        #expect(await lateObserver.next() == RemoteSessionPhase.connecting)

        #expect(await fromStart.next() == RemoteSessionPhase.connecting)
        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        #expect(await fromStart.next() == RemoteSessionPhase.online)
        #expect(await lateObserver.next() == RemoteSessionPhase.online)
        try await Self.waitUpTo(.seconds(2)) { await bundle.recorder.readyCount == 1 }

        await bundle.session.disconnect()
        #expect(await fromStart.next() == RemoteSessionPhase.offline)
    }

    // MARK: - Fixtures and helpers

    private struct Bundle {
        let transport: WebSocketTransportFake
        let peer: HostCryptoPeer
        let time: ManualSessionTime
        let session: RemoteSession
        let recorder: EventRecorder
    }

    private func makeBundle() throws -> Bundle {
        let transport = WebSocketTransportFake()
        let peer = try HostCryptoPeer(key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        let time = ManualSessionTime()
        let session = RemoteSession(
            time: time,
            reconnectDelay: .seconds(1),
            requestTimeout: .seconds(30)
        ) { _ in
            try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone", sessionID: Self.sessionID, salt: Self.salt)
        }
        let recorder = EventRecorder()
        return Bundle(transport: transport, peer: peer, time: time, session: session, recorder: recorder)
    }

    /// Brings the session online: wire the seams, connect, park the reader,
    /// feed `host.hello`.
    private func bringOnline(_ bundle: Bundle, configuration: RemoteConfiguration) async throws {
        await Self.wire(seams: bundle.session, recorder: bundle.recorder)
        await bundle.session.connect(configuration: configuration)
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.isReceivePending }
        try await Self.feed(Self.helloEnvelope(), from: bundle.peer, to: bundle.transport)
        try await Self.waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
    }

    private static func wire(seams session: RemoteSession, recorder: EventRecorder) async {
        await session.setRoutingSeams(
            onSessionReady: { await recorder.recordReady() },
            onHostIncompatible: { await recorder.recordIncompatible($0) },
            onTerminalFrame: { await recorder.recordTerminalFrame($0) },
            onStreamError: { await recorder.recordStreamError($0) },
            onUnhandledControl: { await recorder.recordUnhandled($0) }
        )
    }

    private static func startRequest(
        _ session: RemoteSession,
        requestID: String,
        operationID: String? = nil
    ) -> (task: Task<Void, Never>, outcome: RequestOutcome) {
        let outcome = RequestOutcome()
        let task = Task {
            do {
                await outcome.succeed(try await session.request(type: "workspace.list", requestID: requestID, operationID: operationID))
            } catch {
                await outcome.fail(with: error)
            }
        }
        return (task, outcome)
    }

    private static func feed(_ envelope: RemoteControlEnvelope, from peer: HostCryptoPeer, to transport: WebSocketTransportFake) async throws {
        let plaintext = try JSONEncoder().encode(envelope)
        let frame = try peer.encrypt(channel: 1, plaintext: plaintext)
        await transport.feed(.data(frame))
    }

    private static func helloEnvelope(state: String? = nil, missing: [String] = []) -> RemoteControlEnvelope {
        var diagnostic: [String: JSONValue] = [:]
        if let state { diagnostic["state"] = .string(state) }
        if !missing.isEmpty { diagnostic["missing_capabilities"] = .array(missing.map(JSONValue.string)) }
        return RemoteControlEnvelope(
            version: 1,
            type: "host.hello",
            requestID: "hello",
            operationID: nil,
            payload: DataValue(["diagnostic": .object(diagnostic)])
        )
    }

    private static func resultEnvelope(requestID: String, operationID: String? = nil, marker: String) -> RemoteControlEnvelope {
        RemoteControlEnvelope(
            version: 1,
            type: "operation.result",
            requestID: requestID,
            operationID: operationID,
            payload: DataValue(["ok": .bool(true), "marker": .string(marker)])
        )
    }

    private static func errorEnvelope(requestID: String, code: String, message: String, terminalID: String? = nil) -> RemoteControlEnvelope {
        var payload: [String: JSONValue] = ["ok": .bool(false), "code": .string(code), "message": .string(message)]
        if let terminalID { payload["terminal_id"] = .string(terminalID) }
        return RemoteControlEnvelope(version: 1, type: "protocol.error", requestID: requestID, operationID: nil, payload: DataValue(payload))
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

/// Stand-in for the Mac side of the E2EE link: derives the same key material
/// as the client crypto but with swapped directions, so tests can feed frames
/// exactly as the host encrypts them. The derivation is pinned byte-for-byte
/// by the Python fixture vectors in `RemoteCryptoSessionTests`.
final class HostCryptoPeer {
    private let sendKey: SymmetricKey
    private let hostID: Data
    private let deviceID: Data
    private let sessionID: Data
    private var sendSequence: UInt64 = 0

    init(key: String, hostID: String, deviceID: String, sessionID: Data, salt: Data) throws {
        guard let secret = base64URLDecoded(key) else { throw RemoteClientError.invalidKey }
        self.hostID = Data(hostID.utf8)
        self.deviceID = Data(deviceID.utf8)
        self.sessionID = sessionID
        let info = Data("tax-remote-v1\0".utf8) + self.hostID + Data([0]) + self.deviceID + Data([0]) + sessionID
        let material = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info, outputByteCount: 64)
        let bytes = material.withUnsafeBytes { Data($0) }
        // The device sends with the first half; the host sends with the second.
        sendKey = SymmetricKey(data: bytes.suffix(32))
    }

    /// Seals one host-to-device control frame for `transport.feed(...)`.
    func encrypt(channel: UInt8, plaintext: Data) throws -> Data {
        let sequence = sendSequence
        sendSequence += 1
        let box = try ChaChaPoly.seal(
            plaintext,
            using: sendKey,
            nonce: ChaChaPoly.Nonce(data: Self.integerData(UInt32(2)) + Self.integerData(sequence)),
            authenticating: aad(channel: channel, sequence: sequence, direction: 2)
        )
        return Data([1, channel]) + Self.integerData(sequence) + box.ciphertext + box.tag
    }

    private func aad(channel: UInt8, sequence: UInt64, direction: UInt8) -> Data {
        Data([1, channel, direction]) + Self.integerData(sequence) + sessionID + hostID + Data([0]) + deviceID
    }

    private static func integerData<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

/// Manual time source: sleeps suspend until `advance()` is called, so
/// reconnection delays and request timeouts run without real waiting.
actor ManualSessionTime: SessionTime {
    private var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
    private var nextWaiterID = 0
    private var advanced = false
    private(set) var sleepCount = 0

    func sleep(for duration: Duration) async throws {
        sleepCount += 1
        let id = nextWaiterID
        nextWaiterID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Store first, then re-check: a cancellation racing the
                // registration is still picked up exactly once.
                waiters[id] = continuation
                if advanced {
                    waiters.removeValue(forKey: id)?.resume()
                } else if Task.isCancelled {
                    waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    /// Resumes every suspended sleep and makes later sleeps return at once.
    func advance() {
        advanced = true
        let suspended = Array(waiters.values)
        waiters.removeAll()
        for waiter in suspended {
            waiter.resume()
        }
    }

    private func cancelWaiter(id: Int) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

/// Collects the session seams that later tasks will wire to repositories.
actor EventRecorder {
    private(set) var unhandledRequestIDs: [String] = []
    private(set) var streamErrorRequestIDs: [String] = []
    private(set) var terminalFrameStreamIDs: [UInt32] = []
    private(set) var incompatibleReports: [[String]] = []
    private(set) var readyCount = 0

    func recordUnhandled(_ envelope: RemoteControlEnvelope) {
        unhandledRequestIDs.append(envelope.requestID)
    }

    func recordStreamError(_ error: RemoteEventRouter.StreamError) {
        if case let .control(envelope) = error {
            streamErrorRequestIDs.append(envelope.requestID)
        }
    }

    func recordTerminalFrame(_ frame: RemoteTerminalFrame) {
        terminalFrameStreamIDs.append(frame.streamID)
    }

    func recordIncompatible(_ missing: [String]) {
        incompatibleReports.append(missing)
    }

    func recordReady() {
        readyCount += 1
    }
}

/// Captures the outcome of one awaited request without unbounded suspends.
actor RequestOutcome {
    private(set) var envelope: RemoteControlEnvelope?
    private(set) var error: (any Error)?
    private(set) var isFinished = false

    func succeed(_ value: RemoteControlEnvelope) {
        envelope = value
        isFinished = true
    }

    func fail(with failure: any Error) {
        error = failure
        isFinished = true
    }

    func isRemoteError(_ expected: RemoteError) -> Bool {
        (error as? RemoteError) == expected
    }
}

/// Hands every connection attempt the current fake; tests replace it to
/// model a configuration change opening a new connection.
actor TransportSource {
    private var active: WebSocketTransportFake

    init() {
        active = WebSocketTransportFake()
    }

    func current() -> WebSocketTransportFake {
        active
    }

    func replace() -> WebSocketTransportFake {
        active = WebSocketTransportFake()
        return active
    }
}

private func base64URLDecoded(_ value: String) -> Data? {
    var normalized = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
    return Data(base64Encoded: normalized)
}
