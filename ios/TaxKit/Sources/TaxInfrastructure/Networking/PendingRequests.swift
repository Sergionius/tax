import Foundation
import TaxDomain

/// Outcome stored while the owning task is still between the send and the
/// await: responses, timeouts and send failures can all arrive before the
/// request task reaches its own await.
enum RemoteRequestOutcome {
    case success(RemoteControlEnvelope)
    case failure(any Error)
}

/// Registry of requests awaiting their server response.
///
/// Deliberately **not** `Sendable`: the owning `RemoteSession` actor
/// serializes every access, and the synchronous open → send → attach sequence
/// removes the classic registration race — a reply can never arrive between
/// registering the wait and sending the message. Every completion resumes a
/// continuation at most once and cancels the managed timeout task with it, so
/// neither a response, cancellation, timeout, send failure nor connection
/// loss can double-complete or leak a wait.
final class PendingRequests {
    private struct Slot {
        let operationID: String?
        let generation: Int
        var continuation: CheckedContinuation<RemoteControlEnvelope, any Error>?
        var outcome: RemoteRequestOutcome?
        var timeoutTask: Task<Void, Never>?
    }

    private var slots: [String: Slot] = [:]

    /// Open slots and slots holding an unconsumed outcome.
    var count: Int { slots.count }

    func contains(_ requestID: String) -> Bool { slots[requestID] != nil }

    /// Registers the wait. Must run synchronously **before** the request
    /// message is sent.
    func openSlot(requestID: String, operationID: String?, generation: Int) {
        slots[requestID] = Slot(operationID: operationID, generation: generation, continuation: nil, outcome: nil, timeoutTask: nil)
    }

    /// Attaches the managed timeout task; it is cancelled whenever the slot
    /// completes by any other path.
    func attachTimeout(requestID: String, task: Task<Void, Never>) {
        guard slots[requestID] != nil else {
            task.cancel()
            return
        }
        slots[requestID]?.timeoutTask = task
    }

    /// Attaches the awaiting continuation. If the slot already holds an
    /// outcome (fast reply, send failure or timeout during the send), that
    /// outcome is delivered immediately instead.
    func attachContinuation(requestID: String, continuation: CheckedContinuation<RemoteControlEnvelope, any Error>) {
        guard let slot = slots[requestID] else {
            continuation.resume(throwing: RemoteError.staleConnection)
            return
        }
        if let outcome = slot.outcome {
            slots.removeValue(forKey: requestID)
            resume(continuation, with: outcome)
            return
        }
        var updated = slot
        updated.continuation = continuation
        slots[requestID] = updated
    }

    /// Completes the wait with an `operation.result` matched by `request_id`.
    /// A registered `operation_id` must match the response; a mismatch leaves
    /// the wait untouched and returns `false`, so the caller can fall back to
    /// `operation_id` matching — the server caches results by `operation_id`
    /// and replays the original bytes, including the original `request_id`.
    @discardableResult
    func fulfill(requestID: String, envelope: RemoteControlEnvelope) -> Bool {
        complete(requestID: requestID, accepting: { slot in
            slot.operationID == nil || slot.operationID == envelope.operationID
        }, outcome: { .success(envelope) })
    }

    /// Completes the first wait registered with this `operation_id`.
    @discardableResult
    func fulfill(operationID: String, envelope: RemoteControlEnvelope) -> Bool {
        completeFirst(where: { $0.operationID == operationID }, outcome: { .success(envelope) })
    }

    /// Fails the wait addressed by `request_id`. One-shot: `false` when the
    /// wait is unknown or already completed.
    @discardableResult
    func fail(requestID: String, error: any Error) -> Bool {
        complete(requestID: requestID, accepting: { _ in true }, outcome: { .failure(error) })
    }

    /// Fails the first wait registered with this `operation_id` (server
    /// `protocol.error` echoes of cached operations carry the original
    /// `request_id`, so this is the fallback path).
    @discardableResult
    func fail(operationID: String, error: any Error) -> Bool {
        completeFirst(where: { $0.operationID == operationID }, outcome: { .failure(error) })
    }

    /// Completes every wait — connection teardown or connection loss.
    func failAll(error: any Error) {
        for requestID in Array(slots.keys) {
            _ = complete(requestID: requestID, accepting: { _ in true }, outcome: { .failure(error) })
        }
    }

    /// Completes only the waits of superseded connection generations.
    func failStale(currentGeneration: Int, error: any Error) {
        let stale = slots.filter { $0.value.generation < currentGeneration }.map(\.key)
        for requestID in stale {
            _ = complete(requestID: requestID, accepting: { _ in true }, outcome: { .failure(error) })
        }
    }

    // MARK: - Completion

    private func complete(requestID: String, accepting: (Slot) -> Bool, outcome: () -> RemoteRequestOutcome) -> Bool {
        guard var slot = slots[requestID], slot.outcome == nil, accepting(slot) else { return false }
        let result = outcome()
        slot.outcome = result
        slot.timeoutTask?.cancel()
        slot.timeoutTask = nil
        if let continuation = slot.continuation {
            slots.removeValue(forKey: requestID)
            resume(continuation, with: result)
        } else {
            slots[requestID] = slot
        }
        return true
    }

    private func completeFirst(where matches: (Slot) -> Bool, outcome: () -> RemoteRequestOutcome) -> Bool {
        let requestID = slots.first(where: { $0.value.outcome == nil && matches($0.value) })?.key
        guard let requestID else { return false }
        return complete(requestID: requestID, accepting: { _ in true }, outcome: outcome)
    }

    private func resume(_ continuation: CheckedContinuation<RemoteControlEnvelope, any Error>, with outcome: RemoteRequestOutcome) {
        switch outcome {
        case let .success(envelope): continuation.resume(returning: envelope)
        case let .failure(error): continuation.resume(throwing: error)
        }
    }

    /// Safety net: a wait caught while the owning session deallocates must
    /// still resume exactly once instead of leaking.
    deinit {
        for slot in slots.values {
            slot.continuation?.resume(throwing: RemoteError.connectionLost)
        }
    }
}
