import Foundation

/// JSON control envelope of the remote protocol. The wire keys
/// (`request_id`, `operation_id`) follow the server contract and must not be
/// renamed without a matching server change.
struct RemoteControlEnvelope: Codable, Sendable {
    let version: Int
    let type: String
    let requestID: String
    let operationID: String?
    let payload: DataValue

    enum CodingKeys: String, CodingKey {
        case version, type, payload
        case requestID = "request_id"
        case operationID = "operation_id"
    }

    init(version: Int, type: String, requestID: String, operationID: String?, payload: DataValue) {
        self.version = version
        self.type = type
        self.requestID = requestID
        self.operationID = operationID
        self.payload = payload
    }
}

/// JSON object payload of a control envelope.
struct DataValue: Codable, Sendable {
    let value: [String: JSONValue]

    init(_ value: [String: JSONValue] = [:]) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try decoder.singleValueContainer().decode([String: JSONValue].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}
