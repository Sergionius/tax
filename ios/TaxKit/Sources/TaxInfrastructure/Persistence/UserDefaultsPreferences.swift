import Foundation
import TaxDomain

/// System defaults adapter for lightweight preferences.
/// `UserDefaults` is documented thread-safe, hence the unchecked Sendable
/// conformance for its stored reference.
public struct UserDefaultsPreferences: PreferencesStoring, @unchecked Sendable {
    let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func string(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    public func set(_ value: String, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}
