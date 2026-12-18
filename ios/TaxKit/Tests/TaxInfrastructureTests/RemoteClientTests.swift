import Foundation
import Testing
@testable import TaxInfrastructure

/// Deterministic client-level scenarios over the replaceable transport fake.
struct RemoteClientTests {
    private static let key = Data(0..<32).base64EncodedString()

    @Test func handshakeFailurePreventsAnyEncryptedCommand() async throws {
        let transport = WebSocketTransportFake()
        await transport.failNextSend(with: WebSocketTransportFakeError.injected("relay rejected the hello"))
        let client = try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone")

        // The handshake send is awaited; its failure aborts opening.
        await #expect(throws: WebSocketTransportFakeError.self) {
            try await client.connect()
        }
        #expect(await transport.sent.isEmpty)

        // Regular commands stay impossible without a successful handshake.
        await #expect(throws: RemoteClientError.self) {
            try await client.sendControl(type: "workspace.list")
        }
        #expect(await transport.sent.isEmpty)
    }

    @Test func invalidInboundFrameFinishesTheEventStreamWithError() async throws {
        let transport = WebSocketTransportFake()
        let client = try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone")
        try await client.connect()
        let stream = await client.events()

        let collector = EventCollector()
        let consumer = Task { await collector.consume(stream) }
        await transport.feed(.data(Data(repeating: 0xAB, count: 10)))

        try await Self.waitUpTo(.seconds(2)) { await collector.isFinished }
        let outcome = await collector.outcome
        await consumer.value

        #expect(outcome.events.isEmpty)
        let thrown = try #require(outcome.error as? RemoteClientError)
        guard case .invalidFrame = thrown else {
            Issue.record("expected invalidFrame, got \(thrown)")
            return
        }
        #expect(await transport.isClosed)
    }

    @Test func concurrentControlSendsKeepWireOrderOfEncryption() async throws {
        let transport = WebSocketTransportFake()
        let client = try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone")
        try await client.connect()

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask {
                    do { try await client.sendControl(type: "ping", requestID: "request-\(index)") }
                    catch { Issue.record("send failed: \(error)") }
                }
            }
        }

        let sent = await transport.sent
        // The recorded traffic is the handshake hello plus 24 control frames.
        #expect(sent.count == 25)
        guard case let .data(hello) = sent.first else {
            Issue.record("expected a handshake hello")
            return
        }
        #expect(String(decoding: hello.prefix(11), as: UTF8.self) == "TAX-E2EE-1\0")
        var previous: UInt64?
        for message in sent.dropFirst() {
            guard case let .data(frame) = message else {
                Issue.record("expected a binary control frame")
                continue
            }
            #expect(frame[0] == 1)
            #expect(frame[1] == 1)
            let sequence = frame[2 ..< 10].reduce(0) { ($0 << 8) | UInt64($1) }
            if let previous {
                #expect(sequence == previous + 1)
            } else {
                #expect(sequence == 0)
            }
            previous = sequence
        }
        #expect(previous == 23)
    }

    @Test func closeDuringPendingReceiveTerminatesReadingAndTheStream() async throws {
        let transport = WebSocketTransportFake()
        let client = try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone")
        try await client.connect()
        let stream = await client.events()

        let collector = EventCollector()
        let consumer = Task { await collector.consume(stream) }
        // Wait until the reader is actually suspended inside receive().
        try await Self.waitUpTo(.seconds(2)) { await transport.isReceivePending }

        await client.close()

        try await Self.waitUpTo(.seconds(2)) { await collector.isFinished }
        let outcome = await collector.outcome
        await consumer.value

        #expect(outcome.events.isEmpty)
        // A deliberate close ends the stream in a controlled way, without an error.
        #expect(outcome.error == nil)
        #expect(await transport.isClosed)
    }

    @Test func secondEventListenerIsRefusedKeepingASingleReader() async throws {
        let transport = WebSocketTransportFake()
        let client = try RemoteClient(transport: transport, key: Self.key, hostID: "mac", deviceID: "phone")
        try await client.connect()
        _ = await client.events()

        let duplicate = await client.events()
        await #expect(throws: RemoteClientError.self) {
            var iterator = duplicate.makeAsyncIterator()
            _ = try await iterator.next()
        }

        await client.close()
    }

    // MARK: - Helpers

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

/// Actor-collected stream outcome; avoids shared mutable test state.
actor EventCollector {
    private(set) var events: [RemoteEvent] = []
    private(set) var error: (any Error)?
    private(set) var isFinished = false

    func consume(_ stream: AsyncThrowingStream<RemoteEvent, Error>) async {
        do {
            for try await event in stream { events.append(event) }
        } catch {
            self.error = error
        }
        isFinished = true
    }

    var outcome: (events: [RemoteEvent], error: (any Error)?) { (events, error) }
}
