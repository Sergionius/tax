import Foundation

/// One binary or text WebSocket frame crossing the transport boundary.
enum WebSocketMessage: Sendable {
    case data(Data)
    case text(String)
}

/// Minimal replaceable WebSocket boundary used by `RemoteClient`: open, send,
/// receive, close. The remote client owns the protocol and crypto layers; the
/// transport only moves frames, so tests can substitute a deterministic fake.
protocol WebSocketTransport: Sendable {
    /// Opens the underlying connection. One-shot per transport instance.
    func connect() async throws

    func send(_ message: WebSocketMessage) async throws

    /// Receives the next frame. Exactly one receiver is active at a time.
    /// A pending receive must be unblocked by `close()`.
    func receive() async throws -> WebSocketMessage

    /// Closes the connection and unblocks any pending `receive()`.
    /// Safe to call more than once.
    func close() async
}

/// Default transport on top of `URLSessionWebSocketTask`. The task handle is
/// documented thread-safe and already `Sendable`, so no unchecked conformance
/// is required.
struct URLSessionWebSocketTransport: WebSocketTransport {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest, session: URLSession = .shared) {
        task = session.webSocketTask(with: request)
    }

    func connect() async throws {
        task.resume()
    }

    func send(_ message: WebSocketMessage) async throws {
        switch message {
        case let .data(data): try await task.send(.data(data))
        case let .text(string): try await task.send(.string(string))
        }
    }

    func receive() async throws -> WebSocketMessage {
        switch try await task.receive() {
        case let .data(data): return .data(data)
        case let .string(string): return .text(string)
        @unknown default: return .text("")
        }
    }

    func close() async {
        task.cancel(with: .goingAway, reason: nil)
    }
}
