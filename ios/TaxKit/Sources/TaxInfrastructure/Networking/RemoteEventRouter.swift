import Foundation
import TaxDomain

/// Splits decrypted inbound traffic into request responses, session
/// lifecycle, terminal stream errors, terminal events and everything else.
///
/// Owned by the `RemoteSession` actor and only called synchronously from it,
/// so the registry access needs no additional synchronization. `route` is
/// synchronous and returns a classification; the session applies it in the
/// same actor step as its freshness check, which keeps them atomic.
final class RemoteEventRouter {
    /// Terminal stream failure surfaces; the typed terminal subscription of a
    /// later task maps these onto local terminal state.
    enum StreamError: Sendable {
        case frame(RemoteTerminalFrame)
        case control(RemoteControlEnvelope)
    }

    /// What the session must do with one inbound event.
    enum Dispatch {
        /// Fully handled: a response (or server error) matched a waiter.
        case handled
        case hello(RemoteControlEnvelope)
        case streamError(StreamError)
        case terminalFrame(RemoteTerminalFrame)
        case unhandled(RemoteControlEnvelope)
    }

    private let pending: PendingRequests

    init(pending: PendingRequests) {
        self.pending = pending
    }

    func route(_ event: RemoteEvent) -> Dispatch {
        switch event {
        case let .control(envelope): route(envelope)
        case let .terminal(frame):
            frame.opcode == .error ? .streamError(.frame(frame)) : .terminalFrame(frame)
        }
    }

    private func route(_ envelope: RemoteControlEnvelope) -> Dispatch {
        switch envelope.type {
        case RemoteControlMessageType.hostHello:
            return .hello(envelope)
        case RemoteControlMessageType.operationResult:
            // Responses match by request_id first. The server caches results
            // by operation_id and replays the original bytes — including the
            // original request_id — so a waiter that reused an operation id
            // is matched by it as the fallback.
            if pending.fulfill(requestID: envelope.requestID, envelope: envelope) { return .handled }
            if let operationID = envelope.operationID, pending.fulfill(operationID: operationID, envelope: envelope) { return .handled }
            return .unhandled(envelope)
        case RemoteControlMessageType.protocolError:
            let error = Self.serverError(from: envelope)
            if pending.fail(requestID: envelope.requestID, error: error) { return .handled }
            if let operationID = envelope.operationID, pending.fail(operationID: operationID, error: error) { return .handled }
            // Stream-scoped failures carry terminal identity and have no
            // request of their own.
            if envelope.payload.value["terminal_id"] != nil || envelope.payload.value["stream_id"] != nil {
                return .streamError(.control(envelope))
            }
            return .unhandled(envelope)
        default:
            return .unhandled(envelope)
        }
    }

    private static func serverError(from envelope: RemoteControlEnvelope) -> RemoteError {
        .server(
            code: envelope.payload.value["code"]?.string,
            message: envelope.payload.value["message"]?.string ?? "The remote host rejected the request."
        )
    }
}
