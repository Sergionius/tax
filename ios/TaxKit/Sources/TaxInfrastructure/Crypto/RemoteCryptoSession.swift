import CryptoKit
import Foundation

/// E2EE channel keys and sequence bookkeeping for one remote session.
///
/// The class is deliberately **not** `Sendable`: its mutable send and receive
/// counters are confined to the owning `RemoteClient` actor, which serializes
/// every `encrypt`/`decrypt` call. Actor isolation alone preserves the
/// atomicity of the counters and the incoming-sequence replay check; neither
/// `NSLock` nor `@unchecked Sendable` is needed.
final class RemoteCryptoSession {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let hostID: Data
    private let deviceID: Data
    private let sessionID: Data
    private var sendSequence: UInt64 = 0
    private var receiveSequence: UInt64?

    init(secret: Data, hostID: String, deviceID: String, sessionID: Data, salt: Data) throws {
        self.hostID = Data(hostID.utf8)
        self.deviceID = Data(deviceID.utf8)
        self.sessionID = sessionID
        let info = Data("tax-remote-v1\0".utf8) + self.hostID + Data([0]) + self.deviceID + Data([0]) + sessionID
        let material = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info, outputByteCount: 64)
        let bytes = material.withUnsafeBytes { Data($0) }
        sendKey = SymmetricKey(data: bytes.prefix(32))
        receiveKey = SymmetricKey(data: bytes.suffix(32))
    }

    /// Seals one device-to-host frame. Runs without suspension points, so the
    /// send counter read-and-advance is atomic under the owning actor.
    func encrypt(channel: UInt8, plaintext: Data) throws -> Data {
        let sequence = sendSequence
        sendSequence += 1
        let nonce = try ChaChaPoly.Nonce(data: integerData(UInt32(1)) + integerData(sequence))
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad(channel: channel, sequence: sequence, direction: 1))
        return Data([1, channel]) + integerData(sequence) + box.ciphertext + box.tag
    }

    /// Opens one host-to-device frame and rejects any sequence at or below
    /// the last accepted one (replayed or reordered traffic).
    func decrypt(_ frame: Data) throws -> (UInt8, Data) {
        guard frame.count >= 26, frame[0] == 1 else { throw RemoteClientError.invalidFrame }
        let channel = frame[1]
        let sequence: UInt64 = frame[2 ..< 10].reduce(0) { ($0 << 8) | UInt64($1) }
        if let receiveSequence, sequence <= receiveSequence { throw RemoteClientError.invalidFrame }
        let nonce = try ChaChaPoly.Nonce(data: integerData(UInt32(2)) + integerData(sequence))
        let ciphertext = frame[10 ..< frame.count - 16]
        let tag = frame.suffix(16)
        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext = try ChaChaPoly.open(box, using: receiveKey, authenticating: aad(channel: channel, sequence: sequence, direction: 2))
        receiveSequence = sequence
        return (channel, plaintext)
    }

    private func aad(channel: UInt8, sequence: UInt64, direction: UInt8) -> Data {
        Data([1, channel, direction]) + integerData(sequence) + sessionID + hostID + Data([0]) + deviceID
    }

    private func integerData<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
