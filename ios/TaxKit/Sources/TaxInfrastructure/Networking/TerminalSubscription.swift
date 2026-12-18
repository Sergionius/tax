import Foundation
import TaxDomain

/// Actor-confined registry for the one active terminal stream. Confirmation
/// is installed synchronously by RemoteSession's event router before it reads
/// the next event, preventing the first snapshot from racing subscription.
actor TerminalSubscription {
  struct Registration: Sendable, Equatable {
    let terminalID: String
    let requestID: String
    let connectionGeneration: Int
    let streamID: UInt32
    let generation: UInt64
  }

  private(set) var registration: Registration?
  private var expectedSequence: UInt64 = 1
  private var snapshotSeen = false
  private var continuation: AsyncThrowingStream<TerminalEvent, any Error>.Continuation?
  private var streamToken: UUID?
  private var earlyFailure: String?
  private let maximumBufferedBytes: Int
  private var bufferedBytes = 0
  private var queuedEvents: [TerminalEvent] = []
  private let maximumQueuedEvents = 256
  private var pendingOutput = Data()
  private var outputFlushTask: Task<Void, Never>?
  private var queuedDataBytes = 0

  init(maximumBufferedBytes: Int = 1_048_576) {
    self.maximumBufferedBytes = maximumBufferedBytes
  }

  func begin(terminalID: String, requestID: String, connectionGeneration: Int) {
    continuation?.finish()
    continuation = nil
    streamToken = nil
    earlyFailure = nil
    registration = Registration(
      terminalID: terminalID, requestID: requestID, connectionGeneration: connectionGeneration,
      streamID: 0, generation: 0)
    expectedSequence = 1
    snapshotSeen = false
    bufferedBytes = 0
    queuedEvents.removeAll(keepingCapacity: true)
    queuedDataBytes = 0
    pendingOutput.removeAll(keepingCapacity: true)
    outputFlushTask?.cancel()
    outputFlushTask = nil
  }

  func isPending(requestID: String, connectionGeneration: Int) -> Bool {
    guard let registration else { return false }
    return registration.requestID == requestID
      && registration.connectionGeneration == connectionGeneration
  }

  func confirm(
    terminalID: String, requestID: String, connectionGeneration: Int, streamID: UInt32,
    generation: UInt64
  ) {
    guard var current = registration,
      current.terminalID == terminalID,
      current.requestID == requestID,
      current.connectionGeneration == connectionGeneration
    else { return }
    current = Registration(
      terminalID: terminalID, requestID: requestID, connectionGeneration: connectionGeneration,
      streamID: streamID, generation: generation)
    registration = current
    expectedSequence = 1
    snapshotSeen = false
  }

  func isConfirmed(terminalID: String, requestID: String, connectionGeneration: Int) -> Bool {
    guard let registration else { return false }
    return registration.terminalID == terminalID && registration.requestID == requestID
      && registration.connectionGeneration == connectionGeneration && registration.streamID != 0
  }

  func makeStream() -> AsyncThrowingStream<TerminalEvent, any Error> {
    continuation?.finish()
    let (stream, continuation) = AsyncThrowingStream<TerminalEvent, any Error>.makeStream(
      bufferingPolicy: .bufferingOldest(maximumQueuedEvents))
    if let earlyFailure {
      continuation.yield(.failed(earlyFailure))
      continuation.finish(throwing: RemoteError.invalidResponse(earlyFailure))
      return stream
    }
    let token = UUID()
    streamToken = token
    self.continuation = continuation
    for event in queuedEvents {
      if case .dropped = continuation.yield(event) {
        fail("Terminal event queue overflow; resubscribe to obtain a fresh snapshot.")
        break
      }
    }
    queuedEvents.removeAll(keepingCapacity: true)
    queuedDataBytes = 0
    continuation.onTermination = { [weak self] _ in Task { await self?.stop(ifStreamToken: token) }
    }
    return stream
  }

  func receive(_ frame: RemoteTerminalFrame, connectionGeneration: Int) {
    guard let registration,
      registration.streamID != 0,
      registration.connectionGeneration == connectionGeneration,
      frame.streamID == registration.streamID,
      frame.generation == registration.generation
    else { return }
    guard frame.sequence == expectedSequence else {
      fail("Terminal stream sequence gap; resubscribe to obtain a fresh snapshot.")
      return
    }
    expectedSequence &+= 1
    switch frame.opcode {
    case .snapshot:
      guard !snapshotSeen else {
        fail("Duplicate terminal snapshot.")
        return
      }
      snapshotSeen = true
      guard frame.payload.count <= maximumBufferedBytes else {
        fail("Terminal snapshot exceeded the bounded buffer.")
        return
      }
      flushOutput()
      publish(.snapshot(frame.payload))
    case .output:
      guard snapshotSeen else {
        fail("Terminal output arrived before its snapshot.")
        return
      }
      bufferedBytes += frame.payload.count
      guard bufferedBytes <= maximumBufferedBytes else {
        fail("Terminal output exceeded the bounded buffer; resubscribe to recover.")
        return
      }
      pendingOutput.append(frame.payload)
      if outputFlushTask == nil {
        outputFlushTask = Task { [weak self] in
          do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
          await self?.flushOutput()
        }
      }
    case .error:
      fail(String(data: frame.payload, encoding: .utf8) ?? "Terminal stream failed.")
    default:
      break
    }
  }

  func failIfMatching(terminalID: String?, streamID: UInt32?, message: String) {
    guard let registration,
      terminalID == nil || terminalID == registration.terminalID,
      streamID == nil || streamID == registration.streamID
    else { return }
    fail(message)
  }

  func stop() {
    flushOutput()
    continuation?.finish()
    continuation = nil
    streamToken = nil
    earlyFailure = nil
    registration = nil
    queuedEvents.removeAll(keepingCapacity: true)
    queuedDataBytes = 0
    bufferedBytes = 0
    expectedSequence = 1
    snapshotSeen = false
  }

  private func flushOutput() {
    guard !pendingOutput.isEmpty else {
      outputFlushTask = nil
      return
    }
    let data = pendingOutput
    pendingOutput.removeAll(keepingCapacity: true)
    outputFlushTask?.cancel()
    outputFlushTask = nil
    bufferedBytes = max(0, bufferedBytes - data.count)
    publish(.output(data))
  }

  private func publish(_ event: TerminalEvent) {
    guard let continuation else {
      let size: Int
      switch event {
      case .snapshot(let data), .output(let data): size = data.count
      case .failed: size = 0
      }
      guard queuedEvents.count < maximumQueuedEvents, queuedDataBytes + size <= maximumBufferedBytes
      else {
        fail("Terminal event queue overflow; resubscribe to obtain a fresh snapshot.")
        return
      }
      queuedDataBytes += size
      queuedEvents.append(event)
      return
    }
    if case .dropped = continuation.yield(event) {
      fail("Terminal event queue overflow; resubscribe to obtain a fresh snapshot.")
    }
  }

  private func stop(ifStreamToken token: UUID) {
    guard streamToken == token else { return }
    stop()
  }

  private func fail(_ message: String) {
    // A snapshot/error can arrive before events() attaches to the confirmed subscription.
    if continuation == nil { earlyFailure = message }
    pendingOutput.removeAll()
    outputFlushTask?.cancel()
    outputFlushTask = nil
    queuedEvents.removeAll()
    queuedDataBytes = 0
    continuation?.yield(.failed(message))
    continuation?.finish(throwing: RemoteError.invalidResponse(message))
    continuation = nil
    streamToken = nil
    registration = nil
    bufferedBytes = 0
  }
}
