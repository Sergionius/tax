import Foundation
import OSLog
import Observation
import TaxDomain

@MainActor
@Observable
public final class SettingsModel {
    public typealias ServiceFactory = (URL, String) -> any DeviceRegistering

    public var apiKey: String {
        didSet { if apiKey != oldValue { cachedService = nil } }
    }
    public var serverURL: String {
        didSet { if serverURL != oldValue { cachedService = nil } }
    }
    public var deviceToken: String
    public var pushMode: PushMode
    public var hostID: String
    public var remoteDeviceID: String
    public var e2eeKey: String
    public var lastSaveError: String?
    public var statusMessage: String?
    public private(set) var isCheckingHealth = false
    public private(set) var isRegisteringDevice = false
    public private(set) var isSyncingPushMode = false
    /// Becomes true once the explicit Keychain load sequence has finished.
    public private(set) var isLoaded = false
    public private(set) var isSaving = false
    public private(set) var remoteConfiguration: RemoteConfiguration?
    @ObservationIgnored private var appliedService: (any DeviceRegistering)?
    @ObservationIgnored private var loading: Task<Void, Never>?

    @ObservationIgnored private let apiKeyKey = "tax.apiKey"
    @ObservationIgnored private let serverURLKey = "tax.serverURL"
    @ObservationIgnored private let deviceTokenKey = "tax.deviceToken"
    @ObservationIgnored private let pushModeKey = "tax.pushMode"
    @ObservationIgnored private let hostIDKey = "tax.hostID"
    @ObservationIgnored private let remoteDeviceIDKey = "tax.remoteDeviceID"
    @ObservationIgnored private let e2eeKeyKey = "tax.remoteE2EEKey"
    @ObservationIgnored private let keychain: any KeychainStoring
    @ObservationIgnored private let preferences: any PreferencesStoring
    @ObservationIgnored private let serviceFactory: ServiceFactory
    @ObservationIgnored private var cachedService: (any DeviceRegistering)?
    @ObservationIgnored private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.example.tax", category: "SettingsModel")

    private var normalizedAPIKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// - Note: Preferences are read here because they are cheap; Keychain
    ///   secrets are loaded later by ``load()`` away from the main actor.
    ///   Until that sequence completes the store holds no secrets, so no
    ///   service or remote configuration can be built from it.
    public init(
        preferences: any PreferencesStoring,
        keychain: any KeychainStoring,
        serviceFactory: @escaping ServiceFactory
    ) {
        self.keychain = keychain
        self.preferences = preferences
        self.serviceFactory = serviceFactory
        apiKey = ""
        serverURL = preferences.string(forKey: serverURLKey) ?? ""
        deviceToken = preferences.string(forKey: deviceTokenKey) ?? ""
        pushMode =
            preferences.string(forKey: pushModeKey).flatMap(PushMode.init(rawValue:)) ?? .taxOnly
        hostID = preferences.string(forKey: hostIDKey) ?? "mac-main"
        remoteDeviceID = preferences.string(forKey: remoteDeviceIDKey) ?? "iphone-main"
        e2eeKey = ""
        lastSaveError = nil
        statusMessage = nil
    }

    /// Loads Keychain secrets once, away from the main actor. A read error is
    /// reported without wiping any previously loaded values; stored secrets
    /// are never overwritten by a failed load.
    public func load() async {
        guard !isLoaded else { return }
        if let loading { return await loading.value }
        let task = Task { await self.loadOnce() }
        loading = task
        await task.value
        loading = nil
    }

    private func loadOnce() async {
        do {
            let loadedAPIKey = try await keychain.load(key: apiKeyKey) ?? ""
            let loadedE2EEKey = try await keychain.load(key: e2eeKeyKey) ?? ""
            apiKey = loadedAPIKey
            e2eeKey = loadedE2EEKey
            apply(serverURL: serverURL, apiKey: normalizedAPIKey, hostID: hostID, deviceID: remoteDeviceID, key: e2eeKey)
            lastSaveError = nil
        } catch {
            lastSaveError = error.localizedDescription
        }
        isLoaded = true
        // Never log the configured server URL: it is part of the owner's
        // private infrastructure.
        logger.info(
            "Loaded settings: apiKeyPresent=\(!self.apiKey.isEmpty), apiKeyLength=\(self.apiKey.count), serverURLPresent=\(!self.serverURL.isEmpty)"
        )
    }

    @discardableResult
    public func save() async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        await loading?.value
        let originalAPIKey = apiKey
        let originalE2EEKey = e2eeKey
        // Snapshot first so the persisted data matches exactly what the user
        // confirmed, even if a field changes while the Keychain writes run.
        let normalizedAPIKey = self.normalizedAPIKey
        let trimmedKey = originalE2EEKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverURL = self.serverURL
        let pushMode = self.pushMode
        let hostID = self.hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteDeviceID = self.remoteDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if normalizedAPIKey.isEmpty {
                try await keychain.delete(key: apiKeyKey)
            } else {
                try await keychain.save(key: apiKeyKey, value: normalizedAPIKey)
            }
            if trimmedKey.isEmpty {
                try await keychain.delete(key: e2eeKeyKey)
            } else {
                try await keychain.save(key: e2eeKeyKey, value: trimmedKey)
            }
            if apiKey == originalAPIKey { apiKey = normalizedAPIKey }
            if e2eeKey == originalE2EEKey { e2eeKey = trimmedKey }
            preferences.set(serverURL, forKey: serverURLKey)
            preferences.set(pushMode.rawValue, forKey: pushModeKey)
            preferences.set(hostID, forKey: hostIDKey)
            preferences.set(remoteDeviceID, forKey: remoteDeviceIDKey)
            apply(serverURL: serverURL, apiKey: normalizedAPIKey, hostID: hostID, deviceID: remoteDeviceID, key: trimmedKey)
            lastSaveError = nil
            logger.info(
                "Saved settings: apiKeyPresent=\(!self.apiKey.isEmpty), apiKeyLength=\(self.apiKey.count)"
            )
            return true
        } catch {
            lastSaveError = error.localizedDescription
            logger.error("Failed to save settings: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    public func savePushMode() {
        preferences.set(pushMode.rawValue, forKey: pushModeKey)
    }

    public func saveSettings() async {
        guard await save() else {
            statusMessage = lastSaveError
            return
        }
        statusMessage = "Settings saved."
        guard !deviceToken.isEmpty else { return }
        await registerDeviceToken()
    }

    public func registerDeviceToken() async {
        guard let service = appliedService, !deviceToken.isEmpty else {
            statusMessage = "Configure API key and server URL first."
            return
        }
        isRegisteringDevice = true
        defer { isRegisteringDevice = false }
        do {
            try await service.registerDevice(token: deviceToken, pushMode: pushMode)
            statusMessage = "Settings saved and device token registered."
        } catch {
            statusMessage = "Device registration failed: \(error.localizedDescription)"
        }
    }

    public func synchronizePushMode() async {
        savePushMode()
        guard !deviceToken.isEmpty else {
            statusMessage = "Push mode saved locally. Device token is not available yet."
            return
        }
        guard let service = appliedService else {
            statusMessage = "Push mode saved locally. Configure API key and server URL to sync it."
            return
        }
        isSyncingPushMode = true
        defer { isSyncingPushMode = false }
        do {
            try await service.registerDevice(token: deviceToken, pushMode: pushMode)
            statusMessage = "Push mode synced."
        } catch {
            statusMessage =
                "Push mode saved locally, but sync failed: \(error.localizedDescription)"
        }
    }

    public func checkServerHealth() async {
        guard let service = configuredService else {
            statusMessage = "Configure API key and server URL first."
            return
        }
        isCheckingHealth = true
        defer { isCheckingHealth = false }
        do {
            statusMessage =
                try await service.health() ? "Server is healthy." : "Server health check failed."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    public func saveDeviceToken(_ token: String) {
        deviceToken = token
        preferences.set(token, forKey: deviceTokenKey)
        logger.info("Saved a device token of length \(token.count)")
    }

    // Draft edits are never connection credentials. Publish only a loaded or persisted snapshot.
    private func apply(serverURL: String, apiKey: String, hostID: String, deviceID: String, key: String) {
        let host = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: serverURL), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, !apiKey.isEmpty else {
            appliedService = nil
            remoteConfiguration = nil
            return
        }
        appliedService = self.serverURL == serverURL && normalizedAPIKey == apiKey ? configuredService : serviceFactory(url, apiKey)
        remoteConfiguration = host.isEmpty || device.isEmpty || key.isEmpty ? nil : RemoteConfiguration(
            serverURL: url, apiKey: apiKey, hostID: host, deviceID: device, e2eeKey: key
        )
    }

    public var configuredService: (any DeviceRegistering)? {
        let normalizedAPIKey = self.normalizedAPIKey
        guard !normalizedAPIKey.isEmpty,
            let url = URL(string: serverURL),
            let scheme = url.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            url.host != nil
        else { return nil }
        if let cachedService { return cachedService }
        let service = serviceFactory(url, normalizedAPIKey)
        cachedService = service
        return service
    }

    public func registerSavedDeviceToken() async throws {
        guard let service = appliedService, !deviceToken.isEmpty else { return }
        try await service.registerDevice(token: deviceToken, pushMode: pushMode)
    }
}
