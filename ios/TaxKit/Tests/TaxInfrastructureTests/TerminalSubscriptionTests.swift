import Foundation
import TaxDomain
import Testing

@testable import TaxInfrastructure

@Suite("Terminal subscription safety")
struct TerminalSubscriptionTests {
  @Test func snapshotArrivingBeforeConsumerIsRetained() async throws {
    let subscription = TerminalSubscription()
    await subscription.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 4)
    await subscription.confirm(
      terminalID: "t1", requestID: "r1", connectionGeneration: 4, streamID: 8, generation: 2)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 8, generation: 2, sequence: 1, payload: Data("initial".utf8)),
      connectionGeneration: 4)
    let stream = await subscription.makeStream()
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == .snapshot(Data("initial".utf8)))
  }

  @Test func failureBeforeObserverIsDeliveredInsteadOfHanging() async throws {
    let subscription = TerminalSubscription(maximumBufferedBytes: 2)
    await subscription.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 4)
    await subscription.confirm(terminalID: "t1", requestID: "r1", connectionGeneration: 4, streamID: 8, generation: 2)
    await subscription.receive(
      RemoteTerminalFrame(opcode: .snapshot, streamID: 8, generation: 2, sequence: 1, payload: Data([1, 2, 3])),
      connectionGeneration: 4)
    var iterator = await subscription.makeStream().makeAsyncIterator()
    #expect(try await iterator.next() == .failed("Terminal snapshot exceeded the bounded buffer."))
  }

  @Test func staleFramesAndGenerationsAreIgnored() async throws {
    let subscription = TerminalSubscription()
    await subscription.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 4)
    await subscription.confirm(
      terminalID: "t1", requestID: "r1", connectionGeneration: 4, streamID: 8, generation: 2)
    let stream = await subscription.makeStream()
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 9, generation: 2, sequence: 1, payload: Data()),
      connectionGeneration: 4)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 8, generation: 2, sequence: 1, payload: Data("ok".utf8)),
      connectionGeneration: 3)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 8, generation: 2, sequence: 1, payload: Data("ok".utf8)),
      connectionGeneration: 4)
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == .snapshot(Data("ok".utf8)))
  }

  @Test func gapTerminatesInsteadOfSilentlyDroppingOutput() async throws {
    let subscription = TerminalSubscription()
    await subscription.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 4)
    await subscription.confirm(
      terminalID: "t1", requestID: "r1", connectionGeneration: 4, streamID: 8, generation: 2)
    let stream = await subscription.makeStream()
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 8, generation: 2, sequence: 1, payload: Data()),
      connectionGeneration: 4)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .output, streamID: 8, generation: 2, sequence: 3, payload: Data("lost".utf8)),
      connectionGeneration: 4)
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == .snapshot(Data()))
    #expect(
      try await iterator.next()
        == .failed("Terminal stream sequence gap; resubscribe to obtain a fresh snapshot."))
    do {
      _ = try await iterator.next()
      Issue.record("Expected stream termination after the failure event")
    } catch {
      #expect(
        error as? RemoteError
          == .invalidResponse(
            "Terminal stream sequence gap; resubscribe to obtain a fresh snapshot."))
    }
  }

  @Test func outputBeforeSnapshotAndOversizedSnapshotFailSafely() async throws {
    let subscription = TerminalSubscription(maximumBufferedBytes: 2)
    await subscription.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 1)
    await subscription.confirm(
      terminalID: "t1", requestID: "r1", connectionGeneration: 1, streamID: 1, generation: 1)
    let stream = await subscription.makeStream()
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 1, generation: 1, sequence: 1, payload: Data("large".utf8)),
      connectionGeneration: 1)
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == .failed("Terminal snapshot exceeded the bounded buffer."))
    do {
      _ = try await iterator.next()
      Issue.record("Expected stream termination after the failure event")
    } catch {
      #expect(
        error as? RemoteError == .invalidResponse("Terminal snapshot exceeded the bounded buffer."))
    }
  }

  @Test func nearbyOutputFramesAreCoalescedWithoutReordering() async throws {
    let subscription = TerminalSubscription()
    await subscription.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 1)
    await subscription.confirm(
      terminalID: "t1", requestID: "r1", connectionGeneration: 1, streamID: 1, generation: 1)
    let stream = await subscription.makeStream()
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 1, generation: 1, sequence: 1, payload: Data("S".utf8)),
      connectionGeneration: 1)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .output, streamID: 1, generation: 1, sequence: 2, payload: Data("A".utf8)),
      connectionGeneration: 1)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .output, streamID: 1, generation: 1, sequence: 3, payload: Data("B".utf8)),
      connectionGeneration: 1)
    try await Task.sleep(for: .milliseconds(25))
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == .snapshot(Data("S".utf8)))
    #expect(try await iterator.next() == .output(Data("AB".utf8)))
  }

  @Test func newerSubscriptionClearsOldStream() async throws {
    let subscription = TerminalSubscription()
    await subscription.begin(terminalID: "old", requestID: "old-request", connectionGeneration: 1)
    let oldStream = await subscription.makeStream()
    await subscription.begin(terminalID: "new", requestID: "new-request", connectionGeneration: 1)
    await subscription.confirm(
      terminalID: "new", requestID: "new-request", connectionGeneration: 1, streamID: 2,
      generation: 2)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 1, generation: 1, sequence: 1, payload: Data()),
      connectionGeneration: 1)
    await subscription.receive(
      RemoteTerminalFrame(
        opcode: .snapshot, streamID: 2, generation: 2, sequence: 1, payload: Data("new".utf8)),
      connectionGeneration: 1)
    var oldIterator = oldStream.makeAsyncIterator()
    #expect(try await oldIterator.next() == nil)
    let newStream = await subscription.makeStream()
    var newIterator = newStream.makeAsyncIterator()
    #expect(try await newIterator.next() == .snapshot(Data("new".utf8)))
  }

  @Test func stoppingSubscriptionReleasesItsRegistryAndFinishesStream() async throws {
    var subscription: TerminalSubscription? = TerminalSubscription()
    weak var weakSubscription = subscription
    await subscription?.begin(terminalID: "t1", requestID: "r1", connectionGeneration: 1)
    let stream = await subscription!.makeStream()
    await subscription?.stop()
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == nil)
    subscription = nil
    #expect(weakSubscription == nil)
    weakSubscription = nil
  }

  @Test func confirmationMustMatchRequestAndConnection() async {
    let subscription = TerminalSubscription()
    await subscription.begin(terminalID: "t", requestID: "right", connectionGeneration: 7)
    await subscription.confirm(
      terminalID: "t", requestID: "wrong", connectionGeneration: 7, streamID: 3, generation: 1)
    #expect(
      !(await subscription.isConfirmed(terminalID: "t", requestID: "right", connectionGeneration: 7))
    )
    await subscription.confirm(
      terminalID: "t", requestID: "right", connectionGeneration: 7, streamID: 3, generation: 1)
    #expect(
      await subscription.isConfirmed(terminalID: "t", requestID: "right", connectionGeneration: 7))
  }
}
