import Foundation
import TaxDomain

/// Server wire payload for the push preferences part of device registration.
struct DevicePreferences: Codable, Sendable {
    let pushMode: PushMode

    enum CodingKeys: String, CodingKey { case pushMode = "push_mode" }

    init(pushMode: PushMode) {
        self.pushMode = pushMode
    }
}

/// Server wire payload for device registration.
struct DeviceTokenPayload: Codable, Sendable {
    let deviceToken: String
    let preferences: DevicePreferences

    enum CodingKeys: String, CodingKey { case deviceToken = "device_token"; case preferences }

    init(deviceToken: String, preferences: DevicePreferences) {
        self.deviceToken = deviceToken
        self.preferences = preferences
    }
}

/// Server wire payload for the health check.
struct HealthResponse: Codable, Sendable { let ok: Bool }
