import Foundation
import TaxDomain

actor ServiceStub: DeviceRegistering {
    private(set) var registrations: [(String, PushMode)] = []
    func registerDevice(token: String, pushMode: PushMode) async throws {
        registrations.append((token, pushMode))
    }
    func health() async throws -> Bool { true }
}

@MainActor
final class PreferencesMock: PreferencesStoring {
    var values: [String: String]
    init(values: [String: String] = [:]) { self.values = values }
    func string(forKey key: String) -> String? { values[key] }
    func set(_ value: String, forKey key: String) { values[key] = value }
}

@MainActor
final class KeychainMock: KeychainStoring {
    var values: [String: String]
    var saveError: Error?
    var loadError: Error?
    init(values: [String: String] = [:]) { self.values = values }
    func save(key: String, value: String) throws {
        if let saveError { throw saveError }
        values[key] = value
    }
    func load(key: String) throws -> String? {
        if let loadError { throw loadError }
        return values[key]
    }
    func delete(key: String) throws { values[key] = nil }
}

enum TestError: LocalizedError {
    case keychainUnavailable
    var errorDescription: String? { "Keychain unavailable" }
}
