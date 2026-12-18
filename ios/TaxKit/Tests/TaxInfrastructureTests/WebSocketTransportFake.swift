import Foundation
@testable import TaxInfrastructure

enum WebSocketTransportFakeError: Error, Sendable {
    case closed
    case injected(String)
}

/// Actor-isolated fake standing in for `WebSocketTransport` in client tests:
/// it records everything the client sends and lets tests feed inbound frames
/// or keep the single reader suspended on a pending receive.
actor WebSocketTransportFake: WebSocketTransport {
    private(set) var isConnected = false
    private(set) var isClosed = false
    private(set) var sent: [WebSocketMessage] = []
    private(set) var isReceivePending = false
    /// Number of successful `connect` calls; session tests assert that
    /// idempotent lifecycle calls never open a second connection.
    private(set) var connectCount = 0
    private var nextSendError: Error?
    private var nextConnectError: Error?
    private var pendingReceive: CheckedContinuation<WebSocketMessage, Error>?
    private var inbox: [WebSocketMessage] = []

    /// Makes exactly the next `send` call fail (e.g. a rejected handshake).
    func failNextSend(with error: Error) {
        nextSendError = error
    }

    /// Makes exactly the next `connect` call fail (e.g. an unreachable relay).
    func failNextConnect(with error: Error) {
        nextConnectError = error
    }

    func connect() throws {
        if let error = nextConnectError {
            nextConnectError = nil
            throw error
        }
        connectCount += 1
        // A reconnect over the same fake reopens the closed transport.
        isClosed = false
        isConnected = true
    }

    func send(_ message: WebSocketMessage) throws {
        if let error = nextSendError {
            nextSendError = nil
            throw error
        }
        sent.append(message)
    }

    func receive() async throws -> WebSocketMessage {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if isClosed { throw WebSocketTransportFakeError.closed }
        isReceivePending = true
        defer { isReceivePending = false }
        return try await withCheckedThrowingContinuation { pendingReceive = $0 }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        pendingReceive?.resume(throwing: WebSocketTransportFakeError.closed)
        pendingReceive = nil
    }

    // MARK: - Test helpers

    /// Delivers an inbound frame: resumes a waiting reader or queues it.
    func feed(_ message: WebSocketMessage) {
        if let pending = pendingReceive {
            pendingReceive = nil
            pending.resume(returning: message)
        } else {
            inbox.append(message)
        }
    }
}
