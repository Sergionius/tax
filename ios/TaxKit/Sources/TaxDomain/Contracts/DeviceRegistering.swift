import Foundation

/// Registration of the device push token with the configured server.
public protocol DeviceRegistering: Sendable {
    func registerDevice(token: String, pushMode: PushMode) async throws
    func health() async throws -> Bool
}
