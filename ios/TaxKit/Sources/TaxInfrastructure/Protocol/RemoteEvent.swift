import Foundation

/// One decrypted inbound message: a JSON control envelope on channel 1 or a
/// binary terminal frame on channel 2.
enum RemoteEvent: Sendable {
    case control(RemoteControlEnvelope)
    case terminal(RemoteTerminalFrame)
}

/// Well-known inbound control message types of the server contract that the
/// session router treats specially. Everything else is asynchronous host
/// traffic and reaches the session as an unhandled event.
enum RemoteControlMessageType {
    static let hostHello = "host.hello"
    static let operationResult = "operation.result"
    static let protocolError = "protocol.error"
}
