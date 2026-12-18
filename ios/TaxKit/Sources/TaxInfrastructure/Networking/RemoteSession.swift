import Foundation
import TaxDomain

/// Managed time for reconnection delays and request timeouts. Production uses
/// the continuous clock; unit tests inject a manual time source so no real
/// delays run while reconnection and timeout behavior stays fully exercised.
protocol SessionTime: Sendable {
    /// Suspends for the duration; throws `CancellationError` when the waiting
    /// task is cancelled first.
    func sleep(for duration: Duration) async throws
}

/// Wall-clock time source used in production.
struct ContinuousSessionTime: SessionTime {
    init() {}

    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// Sole owner of the remote connection: the active configuration, the client
/// and its single reader task, reconnection with a managed delay, and the
/// matching of responses to requests. It is the single connection owner and
/// never runs two connections at once.
///
/// Concurrency model:
/// - Every `await` inside the actor is treated as a potential state change by
///   concurrent operations: the connection generation is checked again after
///   suspending operations, before results are written and before errors are
///   handled.
/// - Events of a previous connection are dropped by generation and client
///   identity before routing, so they can never reach the new connection.
/// - Requests register their wait synchronously before the message is sent
///   (see `PendingRequests`), and every wait completes exactly once — on
///   response, server error, send failure, cancellation, timeout or
///   connection loss. Commands, terminal input and file mutations are never
///   repeated automatically: after an ambiguous failure the caller decides.
public actor RemoteSession: RemoteSessionManaging {
    // MARK: Tuning

    private let time: any SessionTime
    private let reconnectDelay: Duration
    private let requestTimeout: Duration
    private let makeConnection: @Sendable (RemoteConfiguration) async throws -> RemoteClient

    // MARK: Owned state

    private var configuration: RemoteConfiguration?
    private var connection: RemoteClient?
    /// Lifecycle phase; observed via `phases()`.
    private(set) var phase: RemoteSessionPhase = .offline
    /// Identity of the current connection cycle. Every attempt and every
    /// teardown advances it, which fences results, events and errors of
    /// previous cycles away from the current one.
    private var generation = 0
    private var connectTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?
    private let pending: PendingRequests
    private let router: RemoteEventRouter
    let terminalSubscription = TerminalSubscription()
    private var terminalClientSequence: UInt64 = 0
    private var terminalSendTail: Task<Void, Error>?
    private var activeTerminal: (id: String, viewport: TerminalViewport)?
    private var terminalSentViewport: TerminalViewport?
    private var activeTerminalRegistration: TerminalSubscription.Registration?
    private var subscriptionID: String?

    // MARK: Observation

    private final class PhaseObserver {
        let continuation: AsyncStream<RemoteSessionPhase>.Continuation

        init(continuation: AsyncStream<RemoteSessionPhase>.Continuation) {
            self.continuation = continuation
        }
    }

    private var observers: [ObjectIdentifier: PhaseObserver] = [:]

    // Internal observation seams used by deterministic Infrastructure tests.
    private var onSessionReady: (@Sendable () async -> Void)?
    private var onHostIncompatible: (@Sendable ([String]) async -> Void)?
    private var onTerminalFrame: (@Sendable (RemoteTerminalFrame) async -> Void)?
    private var onStreamError: (@Sendable (RemoteEventRouter.StreamError) async -> Void)?
    private var onUnhandledControl: (@Sendable (RemoteControlEnvelope) async -> Void)?

    public init() {
        self.init(time: ContinuousSessionTime(), reconnectDelay: .seconds(1), requestTimeout: .seconds(30), makeConnection: nil)
    }

    init(
        time: any SessionTime,
        reconnectDelay: Duration,
        requestTimeout: Duration,
        makeConnection: (@Sendable (RemoteConfiguration) async throws -> RemoteClient)?
    ) {
        self.time = time
        self.reconnectDelay = reconnectDelay
        self.requestTimeout = requestTimeout
        self.makeConnection = makeConnection ?? Self.defaultConnectionFactory
        pending = PendingRequests()
        router = RemoteEventRouter(pending: pending)
    }

    /// Builds the relay connection for the active configuration.
    private static let defaultConnectionFactory: @Sendable (RemoteConfiguration) async throws -> RemoteClient = { configuration in
        let transport = URLSessionWebSocketTransport(request: try RemoteClient.relayRequest(for: configuration))
        return try RemoteClient(transport: transport, key: configuration.e2eeKey, hostID: configuration.hostID, deviceID: configuration.deviceID)
    }

    /// Installs internal event observers for deterministic tests. Passing
    /// `nil` leaves an existing observer unchanged.
    func setRoutingSeams(
        onSessionReady seamOnSessionReady: (@Sendable () async -> Void)? = nil,
        onHostIncompatible seamOnHostIncompatible: (@Sendable ([String]) async -> Void)? = nil,
        onTerminalFrame seamOnTerminalFrame: (@Sendable (RemoteTerminalFrame) async -> Void)? = nil,
        onStreamError seamOnStreamError: (@Sendable (RemoteEventRouter.StreamError) async -> Void)? = nil,
        onUnhandledControl seamOnUnhandledControl: (@Sendable (RemoteControlEnvelope) async -> Void)? = nil
    ) {
        if let seamOnSessionReady { self.onSessionReady = seamOnSessionReady }
        if let seamOnHostIncompatible { self.onHostIncompatible = seamOnHostIncompatible }
        if let seamOnTerminalFrame { self.onTerminalFrame = seamOnTerminalFrame }
        if let seamOnStreamError { self.onStreamError = seamOnStreamError }
        if let seamOnUnhandledControl { self.onUnhandledControl = seamOnUnhandledControl }
    }

    // MARK: - Lifecycle (RemoteSessionManaging)

    public func connect(configuration newConfiguration: RemoteConfiguration) async {
        if configuration == newConfiguration {
            switch phase {
            case .connecting, .online, .reconnecting:
                // Idempotent for one configuration: the in-flight attempt or
                // the live connection stays; no second connection is created.
                return
            case .suspended, .incompatible, .offline:
                // The same configuration is requested again after suspension,
                // incompatibility or an offline gap: reconnect without
                // duplicating the connection.
                reconnectTask?.cancel()
                reconnectTask = nil
                startConnectionAttempt(initialPhase: .reconnecting)
                return
            }
        }
        // A different (or first) configuration supersedes the active
        // lifecycle. The whole transition is booked synchronously — before
        // any await — so a concurrent call with the same configuration
        // observes it and stays idempotent instead of opening a second
        // connection.
        cancelScheduledWork()
        generation += 1
        configuration = newConfiguration
        let closing = connection
        connection = nil
        pending.failAll(error: RemoteError.connectionLost)
        startConnectionAttempt(initialPhase: .connecting)
        await stopTerminalObservation()
        await closing?.close()
    }

    public func resume() async {
        guard phase == .suspended, configuration != nil else { return }
        startConnectionAttempt(initialPhase: .reconnecting)
    }

    public func suspend() async {
        guard phase != .suspended else { return }
        // Background: reconnection and pending operations are cancelled, the
        // configuration stays for `resume()`.
        cancelScheduledWork()
        generation += 1
        setPhase(configuration == nil ? .offline : .suspended)
        await closeConnection()
    }

    public func disconnect() async {
        cancelScheduledWork()
        generation += 1
        configuration = nil
        setPhase(.offline)
        await closeConnection()
    }

    /// Memory-bounded phase observation: buffering keeps only the newest
    /// phase, and every new observer immediately receives the current one.
    public func phases() async -> AsyncStream<RemoteSessionPhase> {
        let (stream, continuation) = AsyncStream.makeStream(of: RemoteSessionPhase.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(phase)
        let observer = PhaseObserver(continuation: continuation)
        observers[ObjectIdentifier(observer)] = observer
        let key = ObjectIdentifier(observer)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(forKey: key) }
        }
        return stream
    }

    private func removeObserver(forKey key: ObjectIdentifier) {
        observers.removeValue(forKey: key)
    }

    private func setPhase(_ newPhase: RemoteSessionPhase) {
        guard phase != newPhase else { return }
        phase = newPhase
        for observer in observers.values {
            observer.continuation.yield(newPhase)
        }
    }

    // MARK: - Connection attempts

    private func startConnectionAttempt(initialPhase initial: RemoteSessionPhase) {
        generation += 1
        let g = generation
        setPhase(initial)
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            await self?.attemptConnection(generation: g)
        }
    }

    private func attemptConnection(generation g: Int) async {
        guard let configuration, g == generation, !Task.isCancelled else { return }
        let client: RemoteClient
        do {
            client = try await makeConnection(configuration)
        } catch {
            handleConnectionFailure(error, generation: g)
            return
        }
        do {
            try await client.connect()
            // Generation check after the suspending handshake: the lifecycle
            // may have been superseded or cancelled while connecting.
            guard g == generation, !Task.isCancelled else {
                await client.close()
                return
            }
            connection = client
            pending.failStale(currentGeneration: g, error: RemoteError.staleConnection)
            startReader(client: client, generation: g)
        } catch {
            await client.close()
            handleConnectionFailure(error, generation: g)
        }
    }

    private func handleConnectionFailure(_ error: any Error, generation g: Int) {
        // A superseded cycle never writes results or errors: the new
        // connection owns the lifecycle.
        guard g == generation else { return }
        connection = nil
        pending.failAll(error: RemoteError.connectionLost)
        guard configuration != nil else {
            setPhase(.offline)
            return
        }
        if Self.isPermanentConfigurationError(error) {
            // A bad key or URL never becomes transient: stop instead of
            // looping reconnection.
            setPhase(.offline)
            return
        }
        scheduleReconnect()
    }

    private static func isPermanentConfigurationError(_ error: any Error) -> Bool {
        guard let clientError = error as? RemoteClientError else { return false }
        switch clientError {
        case .invalidConfiguration, .invalidKey: return true
        default: return false
        }
    }

    private func scheduleReconnect() {
        setPhase(.reconnecting)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Managed delay: no reconnection happens unless this time
                // source advances, which keeps tests free of real delays.
                try await self.time.sleep(for: self.reconnectDelay)
            } catch {
                return // Reconnect cancelled (disconnect, suspend, new configuration, incompatibility).
            }
            let g = await self.generation
            await self.reconnectAfterDelay(generation: g)
        }
    }

    private func reconnectAfterDelay(generation g: Int) {
        guard configuration != nil, phase == .reconnecting, g == generation else { return }
        reconnectTask = nil
        startConnectionAttempt(initialPhase: .reconnecting)
    }

    private func cancelScheduledWork() {
        reconnectTask?.cancel()
        reconnectTask = nil
        connectTask?.cancel()
        connectTask = nil
    }

    private func closeConnection() async {
        let client = connection
        connection = nil
        pending.failAll(error: RemoteError.connectionLost)
        await stopTerminalObservation()
        await client?.close()
    }

    // MARK: - Reading

    private func startReader(client: RemoteClient, generation g: Int) {
        readerTask?.cancel()
        readerTask = Task { [weak self] in
            guard let self else { return }
            let events = await client.events()
            do {
                for try await event in events {
                    await self.deliver(event, generation: g, client: client)
                }
                await self.connectionDidFinish(client: client, generation: g, error: nil)
            } catch {
                await self.connectionDidFinish(client: client, generation: g, error: error)
            }
        }
    }

    /// Recheck ownership after confirming a subscription on the stream actor,
    /// before releasing the waiter and reading the first snapshot.
    private func deliver(_ event: RemoteEvent, generation g: Int, client: RemoteClient) async {
        guard g == generation, client === connection else { return }
        if case let .control(envelope) = event, envelope.type == RemoteControlMessageType.operationResult,
           subscriptionID == envelope.requestID,
           let terminalID = envelope.payload.value["terminal_id"]?.string, activeTerminal?.id == terminalID,
           let stream = envelope.payload.value["stream_id"]?.int.flatMap(UInt32.init(exactly:)), stream > 0,
           let streamGeneration = envelope.payload.value["generation"]?.int, streamGeneration > 0 {
            await terminalSubscription.confirm(terminalID: terminalID, requestID: envelope.requestID, connectionGeneration: g, streamID: stream, generation: UInt64(streamGeneration))
            guard g == generation, client === connection, subscriptionID == envelope.requestID else { return }
            activeTerminalRegistration = TerminalSubscription.Registration(terminalID: terminalID, requestID: envelope.requestID, connectionGeneration: g, streamID: stream, generation: UInt64(streamGeneration))
        }
        switch router.route(event) {
        case .handled:
            break
        case let .hello(envelope):
            await handleHello(envelope, generation: g, client: client)
        case let .streamError(streamError):
            switch streamError {
            case let .frame(frame):
                await terminalSubscription.failIfMatching(terminalID: nil, streamID: frame.streamID, message: String(data: frame.payload, encoding: .utf8) ?? "Terminal stream failed.")
            case let .control(envelope):
                let stream = envelope.payload.value["stream_id"]?.int.flatMap(UInt32.init(exactly:))
                await terminalSubscription.failIfMatching(terminalID: envelope.payload.value["terminal_id"]?.string, streamID: stream, message: envelope.payload.value["message"]?.string ?? "Terminal subscription failed.")
            }
            await onStreamError?(streamError)
        case let .terminalFrame(frame):
            await terminalSubscription.receive(frame, connectionGeneration: g)
            await onTerminalFrame?(frame)
        case let .unhandled(envelope):
            await onUnhandledControl?(envelope)
        }
    }

    private func handleHello(_ envelope: RemoteControlEnvelope, generation g: Int, client: RemoteClient) async {
        guard g == generation, client === connection else { return }
        let diagnostic = envelope.payload.value["diagnostic"]?.object
        if diagnostic?["state"]?.string == "incompatible" {
            // Incompatibility is a stop state, not a retry loop: cancel any
            // scheduled reconnect and tear the connection down. The generation
            // bump keeps the finishing reader from scheduling anything.
            reconnectTask?.cancel()
            reconnectTask = nil
            generation += 1
            setPhase(.incompatible)
            let missing = diagnostic?["missing_capabilities"]?.array?.compactMap(\.string) ?? []
            await closeConnection()
            await onHostIncompatible?(missing)
            return
        }
        // The visible terminal starts a fresh subscription for this online epoch.
        // Never await a request in the only loop that can deliver its reply.
        setPhase(.online)
        await onSessionReady?()
    }

    private func connectionDidFinish(client: RemoteClient, generation g: Int, error: (any Error)?) async {
        guard g == generation, client === connection else {
            // Superseded cycle: whoever tore it down already closed this
            // client; closing again is idempotent and keeps nothing dangling.
            await client.close()
            return
        }
        connection = nil
        pending.failAll(error: RemoteError.connectionLost)
        scheduleReconnect()
        await stopTerminalObservation()
        await client.close()
    }

    // MARK: - Terminal stream

    func activateTerminal(terminalID: String, viewport: TerminalViewport) async throws {
        guard (1...1000).contains(viewport.columns), (1...1000).contains(viewport.rows) else {
            throw RemoteError.invalidResponse("Terminal viewport is outside the supported range")
        }
        try Task.checkCancellation()
        guard phase == .online else { throw RemoteError.notConnected }
        activeTerminal = (terminalID, viewport)
        try await subscribeTerminal(terminalID: terminalID, viewport: viewport)
    }

    func resubscribeTerminal(terminalID: String, viewport: TerminalViewport) async throws {
        try await activateTerminal(terminalID: terminalID, viewport: viewport)
    }

    private func subscribeTerminal(terminalID: String, viewport: TerminalViewport) async throws {
        let requestID = UUID().uuidString
        let g = generation
        subscriptionID = requestID
        terminalSendTail?.cancel()
        terminalSendTail = nil
        terminalClientSequence = 0
        terminalSentViewport = viewport
        activeTerminalRegistration = nil
        await terminalSubscription.begin(terminalID: terminalID, requestID: requestID, connectionGeneration: g)
        do {
            guard subscriptionID == requestID, generation == g else { throw CancellationError() }
            _ = try await request(type: "terminal.subscribe", requestID: requestID, payload: [
                "terminal_id": .string(terminalID), "columns": .int(viewport.columns), "rows": .int(viewport.rows)
            ])
            guard await terminalSubscription.isConfirmed(terminalID: terminalID, requestID: requestID, connectionGeneration: g) else {
                throw RemoteError.invalidResponse("terminal.subscribe did not register a stream")
            }
            guard subscriptionID == requestID, generation == g else { throw CancellationError() }
            if let activeTerminal, activeTerminal.viewport != terminalSentViewport {
                try await resizeTerminal(terminalID: terminalID, viewport: activeTerminal.viewport)
            }
        } catch {
            if subscriptionID == requestID { await stopTerminalObservation() }
            throw error
        }
    }

    func terminalEvents() async -> AsyncThrowingStream<TerminalEvent, any Error> {
        await terminalSubscription.makeStream()
    }

    func stopTerminalObservation() async {
        subscriptionID = nil
        activeTerminalRegistration = nil
        activeTerminal = nil
        terminalSentViewport = nil
        terminalSendTail?.cancel()
        terminalSendTail = nil
        terminalClientSequence = 0
        await terminalSubscription.stop()
    }

    func sendTerminalInput(terminalID: String, data: Data) async throws {
        try await sendTerminalFrame(terminalID: terminalID, opcode: .input, payload: data)
    }

    func resizeTerminal(terminalID: String, viewport: TerminalViewport) async throws {
        guard (1...1000).contains(viewport.columns), (1...1000).contains(viewport.rows) else {
            throw RemoteError.invalidResponse("Terminal viewport is outside the supported range")
        }
        guard activeTerminal?.id == terminalID else { throw RemoteError.notConnected }
        activeTerminal = (terminalID, viewport)
        guard activeTerminalRegistration != nil, terminalSentViewport != viewport else { return }
        let id = subscriptionID
        try await sendTerminalFrame(terminalID: terminalID, opcode: .resize, payload: try JSONSerialization.data(withJSONObject: ["columns": viewport.columns, "rows": viewport.rows]))
        if id == subscriptionID { terminalSentViewport = viewport }
    }

    private func sendTerminalFrame(terminalID: String, opcode: RemoteTerminalFrame.Opcode, payload: Data) async throws {
        guard let registration = activeTerminalRegistration,
              registration.terminalID == terminalID, registration.streamID != 0,
              registration.connectionGeneration == generation,
              let connection, phase == .online else { throw RemoteError.notConnected }
        terminalClientSequence &+= 1
        let frame = RemoteTerminalFrame(opcode: opcode, streamID: registration.streamID, generation: registration.generation, sequence: terminalClientSequence, payload: payload).encoded()
        let previous = terminalSendTail
        let write = Task<Void, Error> {
            try await previous?.value
            try Task.checkCancellation()
            guard subscriptionID == registration.requestID else { throw CancellationError() }
            try await connection.sendTerminal(frame)
        }
        terminalSendTail = write
        try await write.value
    }

    // MARK: - Requests

    /// Registers the wait synchronously before the message is sent and
    /// completes the wait exactly once — on response, server error, send
    /// failure, cancellation, timeout or connection loss. A request is never
    /// repeated automatically: after an ambiguous failure the caller decides.
    func request(
        type: String,
        requestID: String = UUID().uuidString,
        operationID: String? = nil,
        payload: [String: JSONValue] = [:]
    ) async throws -> RemoteControlEnvelope {
        guard phase == .online, connection != nil else { throw RemoteError.notConnected }
        let g = generation
        // 1. The wait exists before the message does: a reply racing the send
        //    can never miss its waiter.
        pending.openSlot(requestID: requestID, operationID: operationID, generation: g)
        pending.attachTimeout(requestID: requestID, task: timeoutTask(requestID: requestID, generation: g))
        // 2. Send. Cancellation before the send leaves the slot closed and
        //    nothing is written to the connection.
        do {
            try Task.checkCancellation()
            try await connection?.sendControl(type: type, requestID: requestID, operationID: operationID, payload: payload)
        } catch {
            // A send failure completes the slot once; the outcome surfaces
            // through the await below instead of a second completion path.
            pending.fail(requestID: requestID, error: error)
        }
        // 3. Await the one and only completion.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.attachContinuation(requestID: requestID, continuation: continuation)
            }
        } onCancel: { [weak self] in
            Task { await self?.cancelWait(requestID: requestID) }
        }
    }

    private func cancelWait(requestID: String) {
        pending.fail(requestID: requestID, error: CancellationError())
    }

    private func timeoutTask(requestID: String, generation g: Int) -> Task<Void, Never> {
        let timeout = requestTimeout
        return Task { [weak self] in
            guard let self else { return }
            do {
                try await self.time.sleep(for: timeout)
            } catch {
                return // Cancelled together with its wait.
            }
            await self.timeoutFired(requestID: requestID, generation: g)
        }
    }

    private func timeoutFired(requestID: String, generation g: Int) {
        // A timeout of a superseded generation must not touch the new one:
        // that generation's waits were completed by its teardown.
        guard g == generation else { return }
        pending.fail(requestID: requestID, error: RemoteError.requestTimedOut)
    }
}
