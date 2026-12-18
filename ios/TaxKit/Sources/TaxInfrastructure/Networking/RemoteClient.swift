import CryptoKit
import Foundation
import Security
import TaxDomain

/// Actor owning one E2EE WebSocket connection to the remote host.
///
/// Primitive of the migration: full session management (reconnect, request
/// matching, generation checks) lives in `RemoteSession`, which owns one
/// client at a time. It provides the awaited `connect()` step plus the relay
/// request builder shared with the session factory.
///
/// Concurrency model:
/// - The non-Sendable `RemoteCryptoSession` never leaves this actor, which
///   serializes all encrypt/decrypt work; no lock is required.
/// - Concurrent sends are ordered by chaining each write onto the previous
///   one, so encryption order (fixed synchronously inside the actor before
///   any suspension) equals the actual wire order despite actor reentrancy.
/// - Exactly one reader task consumes the transport; it terminates reliably
///   on close (the transport unblocks the pending receive) or on consumer
///   cancellation.
actor RemoteClient {
    private let transport: any WebSocketTransport
    private let session: RemoteCryptoSession
    /// Plain `TAX-E2EE-1` hello sent before any encrypted frame.
    private let handshake: Data

    /// Send chain: each frame waits for the previous write to finish.
    private var lastSend: Task<Void, Error>?
    /// Single WebSocket reader; nil until the first event consumer appears.
    private var reader: Task<Void, Never>?
    private var eventSink: AsyncThrowingStream<RemoteEvent, Error>.Continuation?
    private var isConnected = false
    private var isClosed = false

    /// Creates a client on the standard URL session transport.
    /// (A static factory instead of a convenience initializer because actors
    /// do not support them.)
    static func urlSession(
        serverURL: URL, apiKey: String, hostID: String, deviceID: String, key: String
    ) throws -> RemoteClient {
        let configuration = RemoteConfiguration(serverURL: serverURL, apiKey: apiKey, hostID: hostID, deviceID: deviceID, e2eeKey: key)
        let transport = URLSessionWebSocketTransport(request: try relayRequest(for: configuration))
        return try RemoteClient(transport: transport, key: key, hostID: hostID, deviceID: deviceID)
    }

    /// Builds the relay WebSocket request (`wss://…/relay/device?host_id=…
    /// &device_id=…` with the Bearer authorization header) exactly as the
    /// server contract requires. Shared by the standard factory and the
    /// session's default connection factory, so both produce identical bytes.
    static func relayRequest(for configuration: RemoteConfiguration) throws -> URLRequest {
        guard var components = URLComponents(url: configuration.serverURL, resolvingAgainstBaseURL: false) else {
            throw RemoteClientError.invalidConfiguration
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/relay/device"
        if !components.path.hasPrefix("/") { components.path = "/" + components.path }
        components.queryItems = [
            URLQueryItem(name: "host_id", value: configuration.hostID),
            URLQueryItem(name: "device_id", value: configuration.deviceID)
        ]
        guard let url = components.url else { throw RemoteClientError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Creation only: nothing is sent and no socket is opened until
    /// `connect()` is awaited. Configuration problems (an invalid key) fail
    /// synchronously here; connection problems surface from `connect()`.
    init(transport: any WebSocketTransport, key: String, hostID: String, deviceID: String) throws {
        guard let secret = Data(base64URLEncoded: key), secret.count == 32 else { throw RemoteClientError.invalidKey }
        self.transport = transport
        let sessionID = Data.random(count: 16)
        let salt = Data.random(count: 32)
        session = try RemoteCryptoSession(secret: secret, hostID: hostID, deviceID: deviceID, sessionID: sessionID, salt: salt)
        handshake = Data("TAX-E2EE-1\0".utf8) + sessionID + salt
    }

    /// Fixed crypto parameters for deterministic session tests, which derive
    /// the peer side from the same values. Production uses `urlSession(...)`
    /// or the public initializer, which generate fresh parameters.
    init(transport: any WebSocketTransport, key: String, hostID: String, deviceID: String, sessionID: Data, salt: Data) throws {
        guard let secret = Data(base64URLEncoded: key), secret.count == 32 else { throw RemoteClientError.invalidKey }
        self.transport = transport
        session = try RemoteCryptoSession(secret: secret, hostID: hostID, deviceID: deviceID, sessionID: sessionID, salt: salt)
        handshake = Data("TAX-E2EE-1\0".utf8) + sessionID + salt
    }

    /// Opens the transport and delivers the awaited E2EE handshake. A failed
    /// handshake aborts here, before any regular command can be produced.
    func connect() async throws {
        guard !isClosed else { throw RemoteClientError.disconnected }
        guard !isConnected else { return }
        try await transport.connect()
        try await transport.send(.data(handshake))
        isConnected = true
    }

    func sendControl(type: String, requestID: String = UUID().uuidString, operationID: String? = nil, payload: [String: JSONValue] = [:]) async throws {
        let envelope = RemoteControlEnvelope(version: 1, type: type, requestID: requestID, operationID: operationID, payload: DataValue(payload))
        try await send(channel: 1, data: JSONEncoder().encode(envelope))
    }

    func sendTerminal(_ data: Data) async throws {
        try await send(channel: 2, data: data)
    }

    /// Returns the event stream of this connection. The first call starts the
    /// single WebSocket reader; further calls are refused, so there can never
    /// be two concurrent readers. Finishing (or cancelling) the stream stops
    /// the reader.
    func events() -> AsyncThrowingStream<RemoteEvent, Error> {
        let (stream, sink) = AsyncThrowingStream<RemoteEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        if eventSink != nil || isClosed {
            sink.finish(throwing: eventSink == nil ? RemoteClientError.disconnected : RemoteClientError.listenerAlreadyActive)
            return stream
        }
        eventSink = sink
        sink.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.eventStreamTerminated() }
        }
        reader = Task { await self.listen() }
        return stream
    }

    /// Closes the connection. The pending receive is unblocked by the
    /// transport, the reader terminates, and the event stream finishes so
    /// consumers observe a controlled end instead of a hang.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        lastSend = nil
        eventSink?.finish()
        eventSink = nil
        reader?.cancel()
        reader = nil
        await transport.close()
    }

    // MARK: - Sending

    private func send(channel: UInt8, data: Data) async throws {
        guard isConnected, !isClosed else { throw RemoteClientError.disconnected }
        // Encryption happens synchronously inside the actor: no suspension
        // point exists between the counter read and this line, so the frame
        // order below is the exact order concurrent callers entered the actor.
        let frame = try session.encrypt(channel: channel, plaintext: data)
        let previous = lastSend
        let write = Task<Void, Error> {
            _ = try? await previous?.value
            try await transport.send(.data(frame))
        }
        lastSend = write
        try await write.value
    }

    // MARK: - Reading

    /// The one and only reader loop. Every failure finishes the stream and
    /// closes the transport; consumer termination cancels the loop.
    private func listen() async {
        while !Task.isCancelled {
            do {
                let message = try await transport.receive()
                guard case let .data(frame) = message else { throw RemoteClientError.invalidFrame }
                let (channel, plaintext) = try session.decrypt(frame)
                let event: RemoteEvent
                switch channel {
                case 1: event = .control(try JSONDecoder().decode(RemoteControlEnvelope.self, from: plaintext))
                case 2: event = .terminal(try RemoteTerminalFrame(data: plaintext))
                default: throw RemoteClientError.invalidFrame
                }
                // A missing encrypted frame invalidates stream continuity. Force a fresh
                // session rather than silently dropping bytes or queuing without limit.
                guard let sink = eventSink else { return }
                switch sink.yield(event) {
                case .enqueued: break
                case .terminated: return
                case .dropped: throw RemoteClientError.disconnected
                @unknown default: throw RemoteClientError.invalidFrame
                }
            } catch {
                await connectionDidFail(error)
                return
            }
        }
        eventSink?.finish()
    }

    private func connectionDidFail(_ error: Error) async {
        // close() also wakes a pending receive. Do not close the transport twice.
        guard !isClosed else { return }
        isClosed = true
        eventSink?.finish(throwing: error)
        eventSink = nil
        reader = nil
        isConnected = false
        await transport.close()
    }

    private func eventStreamTerminated() {
        guard eventSink != nil else { return }
        eventSink = nil
        reader?.cancel()
        reader = nil
    }
}

private extension Data {
    init?(base64URLEncoded value: String) {
        var normalized = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        self.init(base64Encoded: normalized)
    }

    static func random(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }
}
