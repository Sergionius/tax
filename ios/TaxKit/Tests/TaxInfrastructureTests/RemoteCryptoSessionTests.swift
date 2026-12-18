import Foundation
import Testing
@testable import TaxInfrastructure

/// Cryptographic contract vectors shared with the Python reference
/// implementation (`src/tax/remote_protocol.py`).
struct RemoteCryptoSessionTests {
    @Test func cryptoMatchesPythonContractFixture() throws {
        let session = try Self.makeSession()

        let encrypted = try session.encrypt(channel: 1, plaintext: Data("hello".utf8))
        #expect(encrypted.base64EncodedString() == "AQEAAAAAAAAAAHsQ2uO95kMq2fPCu3n5MHwVQM0Rpg==")

        let hostFrame = Data(base64Encoded: "AQEAAAAAAAAAAP5DcaO4tdwqQGPIXbld2wZcRMh56A==")!
        let (channel, plaintext) = try session.decrypt(hostFrame)
        #expect(channel == 1)
        #expect(String(decoding: plaintext, as: UTF8.self) == "world")
        #expect(throws: (any Error).self) { try session.decrypt(hostFrame) }
    }

    @Test func decryptRejectsReplayedHostFrame() throws {
        let session = try Self.makeSession()
        let hostFrame = Data(base64Encoded: "AQEAAAAAAAAAAP5DcaO4tdwqQGPIXbld2wZcRMh56A==")!
        _ = try session.decrypt(hostFrame)
        // The exact same frame must never be accepted twice.
        #expect(throws: RemoteClientError.self) { try session.decrypt(hostFrame) }
    }

    @Test func encryptAdvancesSendSequenceMonotonically() throws {
        let session = try Self.makeSession()
        let first = try session.encrypt(channel: 1, plaintext: Data("a".utf8))
        let second = try session.encrypt(channel: 1, plaintext: Data("a".utf8))

        #expect(Self.sequence(of: first) == 0)
        #expect(Self.sequence(of: second) == 1)
        #expect(first != second)
    }

    @Test func decryptRejectsShortFrames() throws {
        let session = try Self.makeSession()
        #expect(throws: RemoteClientError.self) { try session.decrypt(Data(repeating: 1, count: 8)) }
    }

    // MARK: Fixtures

    private static func makeSession() throws -> RemoteCryptoSession {
        try RemoteCryptoSession(
            secret: Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=")!,
            hostID: "mac",
            deviceID: "phone",
            sessionID: Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!,
            salt: Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!
        )
    }

    private static func sequence(of frame: Data) -> UInt64 {
        frame[2 ..< 10].reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
