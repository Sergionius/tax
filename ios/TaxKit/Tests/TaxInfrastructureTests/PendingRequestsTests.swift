import Foundation
import Testing
import TaxDomain
@testable import TaxInfrastructure

/// Unit coverage of the request registry: exactly-once completion, request_id
/// and operation_id matching, generation scoping and timeout cleanup. The
/// registry lives in one actor here, mirroring its `RemoteSession` confinement.
struct PendingRequestsTests {
    private actor Harness {
        let registry = PendingRequests()

        func open(requestID: String, operationID: String? = nil, generation: Int) {
            registry.openSlot(requestID: requestID, operationID: operationID, generation: generation)
        }

        func contains(_ requestID: String) -> Bool {
            registry.contains(requestID)
        }

        var slotCount: Int { registry.count }

        func awaitResult(requestID: String) async throws -> RemoteControlEnvelope {
            try await withCheckedThrowingContinuation { continuation in
                registry.attachContinuation(requestID: requestID, continuation: continuation)
            }
        }

        func attachTimeout(requestID: String, task: Task<Void, Never>) {
            registry.attachTimeout(requestID: requestID, task: task)
        }

        func fulfill(requestID: String, envelope: RemoteControlEnvelope) -> Bool {
            registry.fulfill(requestID: requestID, envelope: envelope)
        }

        func fulfillByOperation(operationID: String, envelope: RemoteControlEnvelope) -> Bool {
            registry.fulfill(operationID: operationID, envelope: envelope)
        }

        func fail(requestID: String, error: any Error) -> Bool {
            registry.fail(requestID: requestID, error: error)
        }

        func failAll(error: any Error) {
            registry.failAll(error: error)
        }

        func failStale(currentGeneration: Int, error: any Error) {
            registry.failStale(currentGeneration: currentGeneration, error: error)
        }
    }

    private actor Slot {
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

    private actor Flag {
        private(set) var isMarked = false

        func mark() {
            isMarked = true
        }
    }

    @Test func fulfillCompletesTheWaitExactlyOnce() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", operationID: "op-1", generation: 1)
        let slot = Self.startWait(harness, requestID: "r1").outcome

        let envelope = Self.result(requestID: "r1", operationID: "op-1")
        #expect(await harness.fulfill(requestID: "r1", envelope: envelope) == true)
        try await Self.waitUpTo(.seconds(2)) { await slot.isFinished }
        #expect(await slot.envelope?.requestID == "r1")
        #expect(await slot.error == nil)

        // The slot is consumed: a repeated response is ignored.
        #expect(await harness.fulfill(requestID: "r1", envelope: envelope) == false)
        #expect(await harness.slotCount == 0)
    }

    @Test func failCompletesTheWaitExactlyOnceAndLateFulfillIsIgnored() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", generation: 1)
        let slot = Self.startWait(harness, requestID: "r1").outcome

        #expect(await harness.fail(requestID: "r1", error: RemoteError.connectionLost) == true)
        try await Self.waitUpTo(.seconds(2)) { await slot.isFinished }
        #expect(await slot.isRemoteError(.connectionLost))

        #expect(await harness.fulfill(requestID: "r1", envelope: Self.result(requestID: "r1")) == false)
        #expect(await harness.slotCount == 0)
    }

    @Test func operationIDFallbackCompletesTheRightWaiter() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", operationID: "op-a", generation: 1)
        await harness.open(requestID: "r2", operationID: "op-b", generation: 1)
        let first = Self.startWait(harness, requestID: "r1").outcome
        let second = Self.startWait(harness, requestID: "r2").outcome

        // A cached replay carries the original request_id: matching by
        // request_id finds nothing, the operation_id fallback matches r2.
        #expect(await harness.fulfill(requestID: "unknown", envelope: Self.result(requestID: "r1", operationID: "op-b", marker: "cached")) == false)
        #expect(await harness.fulfillByOperation(operationID: "op-b", envelope: Self.result(requestID: "r1", operationID: "op-b", marker: "cached")) == true)

        try await Self.waitUpTo(.seconds(2)) { await second.isFinished }
        #expect(await second.envelope?.payload.value["marker"]?.string == "cached")
        #expect(await first.isFinished == false)
        #expect(await harness.contains("r1"))
        #expect(await harness.contains("r2") == false)
    }

    @Test func operationIDMismatchIsRejected() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", operationID: "op-a", generation: 1)
        let slot = Self.startWait(harness, requestID: "r1").outcome

        // A response whose operation_id does not match the registered one
        // never completes the wait.
        #expect(await harness.fulfill(requestID: "r1", envelope: Self.result(requestID: "r1", operationID: "op-other")) == false)
        #expect(await slot.isFinished == false)
        #expect(await harness.contains("r1"))

        #expect(await harness.fulfill(requestID: "r1", envelope: Self.result(requestID: "r1", operationID: "op-a")) == true)
        try await Self.waitUpTo(.seconds(2)) { await slot.isFinished }
        #expect(await slot.error == nil)
    }

    @Test func attachContinuationAfterOutcomeResumesImmediately() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", generation: 1)
        // The send failed (or the timeout fired) before the task reached its
        // await: the stored outcome is delivered on attach.
        #expect(await harness.fail(requestID: "r1", error: RemoteError.staleConnection) == true)

        await #expect(throws: RemoteError.staleConnection) {
            try await harness.awaitResult(requestID: "r1")
        }
        #expect(await harness.slotCount == 0)
    }

    @Test func failAllCompletesEveryWaiterExactlyOnce() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", generation: 1)
        await harness.open(requestID: "r2", generation: 1)
        await harness.open(requestID: "r3", operationID: "op-3", generation: 1)
        let first = Self.startWait(harness, requestID: "r1").outcome
        let second = Self.startWait(harness, requestID: "r2").outcome
        let third = Self.startWait(harness, requestID: "r3").outcome

        await harness.failAll(error: RemoteError.connectionLost)

        for slot in [first, second, third] {
            try await Self.waitUpTo(.seconds(2)) { await slot.isFinished }
            #expect(await slot.isRemoteError(.connectionLost))
        }
        #expect(await harness.slotCount == 0)
    }

    @Test func failStaleOnlyCompletesOlderGenerations() async throws {
        let harness = Harness()
        await harness.open(requestID: "old", generation: 1)
        await harness.open(requestID: "current", generation: 2)
        let old = Self.startWait(harness, requestID: "old").outcome
        let current = Self.startWait(harness, requestID: "current").outcome

        await harness.failStale(currentGeneration: 2, error: RemoteError.staleConnection)

        try await Self.waitUpTo(.seconds(2)) { await old.isFinished }
        #expect(await old.isRemoteError(.staleConnection))
        #expect(await current.isFinished == false)
        #expect(await harness.contains("current"))

        await harness.failAll(error: RemoteError.connectionLost)
        try await Self.waitUpTo(.seconds(2)) { await current.isFinished }
        #expect(await current.isRemoteError(.connectionLost))
    }

    @Test func attachTimeoutIsCancelledWithTheSlot() async throws {
        let harness = Harness()
        await harness.open(requestID: "r1", generation: 1)

        let flag = Flag()
        let timeout = Task<Void, Never> {
            // A real long sleep proves the cancellation: the task must finish
            // as soon as the slot completes, not after thirty seconds.
            try? await Task.sleep(for: .seconds(30))
            await flag.mark()
        }
        await harness.attachTimeout(requestID: "r1", task: timeout)

        #expect(await harness.fulfill(requestID: "r1", envelope: Self.result(requestID: "r1")) == true)
        try await Self.waitUpTo(.seconds(2)) { await flag.isMarked }

        // Attaching a timeout for an unknown slot cancels the task instead of
        // leaking it.
        let orphanFlag = Flag()
        let orphan = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(30))
            await orphanFlag.mark()
        }
        await harness.attachTimeout(requestID: "unknown", task: orphan)
        try await Self.waitUpTo(.seconds(2)) { await orphanFlag.isMarked }
    }

    // MARK: - Fixtures and helpers

    private static func startWait(_ harness: Harness, requestID: String) -> (task: Task<Void, Never>, outcome: Slot) {
        let slot = Slot()
        let task = Task {
            do {
                await slot.succeed(try await harness.awaitResult(requestID: requestID))
            } catch {
                await slot.fail(with: error)
            }
        }
        return (task, slot)
    }

    private static func result(requestID: String, operationID: String? = nil, marker: String = "ok") -> RemoteControlEnvelope {
        RemoteControlEnvelope(
            version: 1,
            type: "operation.result",
            requestID: requestID,
            operationID: operationID,
            payload: DataValue(["ok": .bool(true), "marker": .string(marker)])
        )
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
