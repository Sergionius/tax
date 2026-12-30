import Foundation
import TaxDomain
import TaxPresentation
import TaxInfrastructure
import UIKit
import UserNotifications

@MainActor
enum AppEnvironment {
    static let arguments = ProcessInfo.processInfo.arguments
    static var isUITesting: Bool { arguments.contains("--ui-testing") }

    #if DEBUG
    static var screenshotScreen: ScreenshotScreen? {
        guard isUITesting, arguments.contains("--screenshot-mode") else { return nil }
        return argument(after: "--screenshot-screen").flatMap(ScreenshotScreen.init(rawValue:)) ?? .workspaces
    }
    #endif

    static var isScreenshotMode: Bool {
        #if DEBUG
        screenshotScreen != nil
        #else
        false
        #endif
    }

    static var usesMockTransport: Bool {
        #if DEBUG
        if isUITesting, !isScreenshotMode, arguments.contains("--live-relay") { return false }
        #endif
        return isUITesting
    }

    static func makeSettingsModel() -> SettingsModel {
        guard isUITesting else {
            return SettingsModel(
                preferences: UserDefaultsPreferences(),
                keychain: SystemKeychainStore(),
                serviceFactory: { url, key in DeviceRegistrationService(baseURL: url, apiKey: key) }
            )
        }
        if !usesMockTransport {
            let env = ProcessInfo.processInfo.environment
            return SettingsModel(
                preferences: MemoryPreferencesStore(values: [
                    "tax.serverURL": env["TAX_UI_SERVER"] ?? "",
                    "tax.hostID": env["TAX_UI_HOST_ID"] ?? "mac-main",
                    "tax.remoteDeviceID": env["TAX_UI_DEVICE_ID"] ?? "iphone-main"
                ]),
                keychain: MemoryKeychainStore(apiKey: env["TAX_UI_API_KEY"], e2eeKey: env["TAX_UI_E2EE_KEY"]),
                serviceFactory: { _, _ in MockDeviceRegistrationService() }
            )
        }
        let preconfigured = arguments.contains("--mock-configured") || isScreenshotMode
        let preferences = MemoryPreferencesStore(values: [
            // Neutral mock URL only: real owner values are passed explicitly
            // via --mock-server-url or live in the owner's private settings.
            "tax.serverURL": argument(after: "--mock-server-url") ?? "https://tax.example.com",
            "tax.hostID": argument(after: "--mock-host-id") ?? (isScreenshotMode ? "studio-mac" : "mac-main"),
            "tax.remoteDeviceID": argument(after: "--mock-device-id") ?? (isScreenshotMode ? "demo-iphone" : "iphone-main")
        ])
        return SettingsModel(
            preferences: preferences,
            keychain: MemoryKeychainStore(
                apiKey: preconfigured ? (argument(after: "--mock-api-key") ?? "demo-api-key") : nil,
                e2eeKey: argument(after: "--mock-e2ee-key") ?? (isScreenshotMode ? String(repeating: "a", count: 64) : nil)
            ),
            serviceFactory: { _, _ in MockDeviceRegistrationService() }
        )
    }

    static func requestPushAuthorizationAndRegister() async throws -> Bool {
        let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        if granted { UIApplication.shared.registerForRemoteNotifications() }
        return granted
    }

    static func makePendingDestinationStore() -> PendingRemoteDestinationStore {
        if isUITesting {
            return PendingRemoteDestinationStore(defaults: UserDefaults(suiteName: "tax.ui-testing.pending")!)
        }
        return PendingRemoteDestinationStore()
    }

    static func makeContainer() -> AppContainer {
        let settings = makeSettingsModel()
        if usesMockTransport {
            #if DEBUG
            let repositories = isScreenshotMode ? ScreenshotFixtures.makeRepositories() : MockRemoteRepositories()
            return AppContainer(
                settings: settings,
                phaseSource: repositories,
                workspaceRepository: repositories,
                quickCommandRepository: repositories,
                fileRepository: repositories,
                terminalRepository: repositories,
                requestPushAuthorization: { isUITesting ? false : try await requestPushAuthorizationAndRegister() },
                isScreenshotMode: isScreenshotMode,
                isMockMode: usesMockTransport
            )
            #else
            return AppContainer(settings: settings)
            #endif
        }
        return AppContainer(
            settings: settings,
            requestPushAuthorization: { isUITesting ? false : try await requestPushAuthorizationAndRegister() },
            isScreenshotMode: isScreenshotMode,
            isMockMode: usesMockTransport
        )
    }

    private static func argument(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

private actor MockDeviceRegistrationService: DeviceRegistering {
    func registerDevice(token: String, pushMode: PushMode) async throws {}
    func health() async throws -> Bool { true }
}

@MainActor
private final class MemoryPreferencesStore: PreferencesStoring {
    private var values: [String: String]

    init(values: [String: String] = [:]) { self.values = values }

    func string(forKey key: String) -> String? { values[key] }
    func set(_ value: String, forKey key: String) { values[key] = value }
}

@MainActor
private final class MemoryKeychainStore: KeychainStoring {
    private var values: [String: String]

    init(apiKey: String? = nil, e2eeKey: String? = nil) {
        values = [:]
        values["tax.apiKey"] = apiKey
        values["tax.remoteE2EEKey"] = e2eeKey
    }

    func save(key: String, value: String) throws { values[key] = value }
    func load(key: String) throws -> String? { values[key] }
    func delete(key: String) throws { values[key] = nil }
}
