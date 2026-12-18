import Foundation

/// Binary terminal stream frame. Layout (protocol v1, big endian):
/// `[version:1][opcode:1][reserved:2][stream_id:4][generation:8][sequence:8][payload...]`.
struct RemoteTerminalFrame: Sendable {
    enum Opcode: UInt8, Sendable { case snapshot = 1, output, input, resize, ack, error }
    let opcode: Opcode
    let streamID: UInt32
    let generation: UInt64
    let sequence: UInt64
    let payload: Data

    init(opcode: Opcode, streamID: UInt32, generation: UInt64, sequence: UInt64, payload: Data) {
        self.opcode = opcode
        self.streamID = streamID
        self.generation = generation
        self.sequence = sequence
        self.payload = payload
    }

    init(data: Data) throws {
        guard data.count >= 24, data[0] == 1, let opcode = Opcode(rawValue: data[1]) else {
            throw RemoteClientError.invalidFrame
        }
        self.opcode = opcode
        streamID = data.readInteger(at: 4)
        generation = data.readInteger(at: 8)
        sequence = data.readInteger(at: 16)
        payload = data.dropFirst(24)
    }

    func encoded() -> Data {
        Data([1, opcode.rawValue, 0, 0])
            + streamID.bigEndianData
            + generation.bigEndianData
            + sequence.bigEndianData
            + payload
    }
}

private extension FixedWidthInteger {
    var bigEndianData: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}

private extension Data {
    func readInteger<T: FixedWidthInteger>(at offset: Int) -> T {
        self[offset ..< offset + MemoryLayout<T>.size].reduce(T.zero) { ($0 << 8) | T($1) }
    }
}
