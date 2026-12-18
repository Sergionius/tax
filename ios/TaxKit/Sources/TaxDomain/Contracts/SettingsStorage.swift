import Foundation

/// Key-value preferences independent of any concrete storage system.
/// Access is owned by the MainActor settings store.
@MainActor
public protocol PreferencesStoring: Sendable {
    func string(forKey key: String) -> String?
    func set(_ value: String, forKey key: String)
}

/// Secure secret storage independent of the Security framework.
/// Access is owned by the MainActor settings store; implementations may
/// perform potentially blocking work away from the main actor, callers
/// await the outcome.
@MainActor
public protocol KeychainStoring: Sendable {
    func save(key: String, value: String) async throws
    func load(key: String) async throws -> String?
    func delete(key: String) async throws
}
