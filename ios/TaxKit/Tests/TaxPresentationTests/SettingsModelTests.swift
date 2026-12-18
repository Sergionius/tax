import TaxDomain
import XCTest

@testable import TaxPresentation

@MainActor
final class SettingsModelTests: XCTestCase {
    func testLoadsPreviouslySavedSettings() async {
        let preferences = PreferencesMock(values: [
            "tax.serverURL": "https://saved.example",
            "tax.deviceToken": "saved-token",
            "tax.pushMode": "off",
        ])
        let keychain = KeychainMock(values: ["tax.apiKey": "saved-key"])
        let store = SettingsModel(
            preferences: preferences, keychain: keychain, serviceFactory: UnusedServiceFactory.make)
        await store.load()

        XCTAssertEqual(store.apiKey, "saved-key")
        XCTAssertEqual(store.serverURL, "https://saved.example")
        XCTAssertEqual(store.deviceToken, "saved-token")
        XCTAssertEqual(store.pushMode, .off)
        XCTAssertTrue(store.isLoaded)
    }

    func testSecretsStayUnavailableUntilLoadCompletes() async {
        let keychain = KeychainMock(values: [
            "tax.apiKey": "saved-key", "tax.remoteE2EEKey": "e2ee",
        ])
        let store = SettingsModel(
            preferences: PreferencesMock(values: ["tax.serverURL": "https://server.example"]),
            keychain: keychain,
            serviceFactory: UnusedServiceFactory.make
        )

        // No connection or registration may start before the initial
        // configuration load has finished.
        XCTAssertFalse(store.isLoaded)
        XCTAssertNil(store.remoteConfiguration)
        XCTAssertNil(store.configuredService)

        await store.load()

        XCTAssertNotNil(store.remoteConfiguration)
        XCTAssertNotNil(store.configuredService)
    }

    func testLoadIsIdempotent() async {
        let keychain = KeychainMock(values: ["tax.apiKey": "first"])
        let store = SettingsModel(
            preferences: PreferencesMock(), keychain: keychain,
            serviceFactory: UnusedServiceFactory.make)
        await store.load()
        keychain.values["tax.apiKey"] = "second"

        await store.load()

        XCTAssertEqual(store.apiKey, "first")
    }

    func testDefaultsToEmptyServerURLWhenNothingIsSaved() async {
        let store = SettingsModel(
            preferences: PreferencesMock(), keychain: KeychainMock(),
            serviceFactory: UnusedServiceFactory.make)
        await store.load()

        XCTAssertEqual(store.serverURL, "")
        XCTAssertNil(store.configuredService)
        XCTAssertNil(store.remoteConfiguration)
    }

    func testUnconfiguredStoreCreatesNoServiceAndSendsNoRegistration() async {
        let factory = ServiceFactoryRecorder()
        let store = SettingsModel(
            preferences: PreferencesMock(values: ["tax.deviceToken": "token-1"]),
            keychain: KeychainMock(),
            serviceFactory: factory.make
        )

        try? await store.registerSavedDeviceToken()

        XCTAssertEqual(factory.creationCount, 0)
        XCTAssertNil(store.configuredService)
    }

    func testInvalidServerURLDoesNotCreateServiceEvenWithKey() async {
        let factory = ServiceFactoryRecorder()
        let store = SettingsModel(
            preferences: PreferencesMock(values: ["tax.serverURL": "not a server"]),
            keychain: KeychainMock(values: ["tax.apiKey": "key"]),
            serviceFactory: factory.make
        )
        await store.load()

        XCTAssertNil(store.configuredService)
        XCTAssertNil(store.remoteConfiguration)
        XCTAssertEqual(factory.creationCount, 0)
    }

    func testSavesAPIKeyOnlyToKeychainAndPreferencesSeparately() async {
        let preferences = PreferencesMock()
        let keychain = KeychainMock()
        let store = SettingsModel(
            preferences: preferences, keychain: keychain, serviceFactory: UnusedServiceFactory.make)
        store.apiKey = "  secret  "
        store.serverURL = "https://server.example"
        store.pushMode = .all

        let saved = await store.save()

        XCTAssertTrue(saved)
        XCTAssertEqual(keychain.values["tax.apiKey"], "secret")
        XCTAssertNil(preferences.values["tax.apiKey"])
        XCTAssertEqual(preferences.values["tax.serverURL"], "https://server.example")
        XCTAssertEqual(preferences.values["tax.pushMode"], "all")
    }

    func testRemoteConfigurationLoadsSecretsFromKeychainAndSavesRoutingIDs() async {
        let preferences = PreferencesMock(values: [
            "tax.serverURL": "https://server.example",
            "tax.hostID": "mac-1",
            "tax.remoteDeviceID": "phone-1",
        ])
        let keychain = KeychainMock(values: ["tax.apiKey": "api", "tax.remoteE2EEKey": "e2ee"])
        let store = SettingsModel(
            preferences: preferences, keychain: keychain, serviceFactory: UnusedServiceFactory.make)
        await store.load()

        XCTAssertEqual(store.remoteConfiguration?.hostID, "mac-1")
        XCTAssertEqual(store.remoteConfiguration?.deviceID, "phone-1")
        XCTAssertEqual(store.remoteConfiguration?.e2eeKey, "e2ee")
        store.e2eeKey = " replacement "
        store.hostID = "mac-2"
        let saved = await store.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(keychain.values["tax.remoteE2EEKey"], "replacement")
        XCTAssertEqual(preferences.values["tax.hostID"], "mac-2")
        XCTAssertNil(preferences.values["tax.remoteE2EEKey"])
    }

    func testInvalidatesCachedServiceWhenSettingsChange() async {
        let factory = ServiceFactoryRecorder()
        let store = SettingsModel(
            preferences: PreferencesMock(values: ["tax.serverURL": "https://server.example"]),
            keychain: KeychainMock(values: ["tax.apiKey": "key"]),
            serviceFactory: factory.make
        )
        await store.load()
        let first = store.configuredService as AnyObject?
        let same = store.configuredService as AnyObject?
        XCTAssertTrue(first === same)
        XCTAssertEqual(factory.creationCount, 1)

        store.serverURL = "https://other.example"
        let second = store.configuredService as AnyObject?
        XCTAssertFalse(first === second)
        XCTAssertEqual(factory.creationCount, 2)
    }

    func testDraftAndFailedSaveDoNotChangeAppliedConnectionOrPushTarget() async throws {
        let keychain = KeychainMock(values: ["tax.apiKey": "key", "tax.remoteE2EEKey": "encrypted"])
        let factory = ServiceFactoryRecorder()
        let model = SettingsModel(preferences: PreferencesMock(values: [
            "tax.serverURL": "https://first.example", "tax.deviceToken": "token"
        ]), keychain: keychain, serviceFactory: factory.make)
        await model.load()
        let original = try XCTUnwrap(model.remoteConfiguration)
        model.serverURL = "https://second.example"
        model.hostID = "other"
        model.apiKey = "another-key"
        try await model.registerSavedDeviceToken()
        XCTAssertEqual(model.remoteConfiguration, original)
        XCTAssertEqual(factory.creationCount, 1)
        keychain.saveError = TestError.keychainUnavailable
        await model.save()
        XCTAssertEqual(model.remoteConfiguration, original)
        keychain.saveError = nil
        await model.save()
        XCTAssertEqual(model.remoteConfiguration?.hostID, "other")
        XCTAssertEqual(model.remoteConfiguration?.serverURL.host, "second.example")
        XCTAssertEqual(factory.creationCount, 2)
    }

    func testClearingSecretsDeletesKeychainEntries() async {
        let keychain = KeychainMock(values: [
            "tax.apiKey": "old-key", "tax.remoteE2EEKey": "old-e2ee",
        ])
        let store = SettingsModel(
            preferences: PreferencesMock(), keychain: keychain,
            serviceFactory: UnusedServiceFactory.make)
        await store.load()

        store.apiKey = ""
        store.e2eeKey = ""
        let saved = await store.save()

        XCTAssertTrue(saved)
        XCTAssertNil(keychain.values["tax.apiKey"])
        XCTAssertNil(keychain.values["tax.remoteE2EEKey"])
        XCTAssertNil(store.remoteConfiguration)
        XCTAssertNil(store.lastSaveError)
    }

    func testKeychainLoadFailureLeavesSecretsEmptyAndReportsError() async {
        let keychain = KeychainMock()
        keychain.loadError = TestError.keychainUnavailable

        let store = SettingsModel(
            preferences: PreferencesMock(), keychain: keychain,
            serviceFactory: UnusedServiceFactory.make)
        await store.load()

        XCTAssertEqual(store.apiKey, "")
        XCTAssertEqual(store.e2eeKey, "")
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertNil(store.remoteConfiguration)
    }

    func testFailedSaveDoesNotOverwriteStoredValues() async {
        let keychain = KeychainMock(values: ["tax.apiKey": "stored-key"])
        keychain.saveError = TestError.keychainUnavailable
        let store = SettingsModel(
            preferences: PreferencesMock(), keychain: keychain,
            serviceFactory: UnusedServiceFactory.make)
        await store.load()

        store.apiKey = "replacement-key"
        let saved = await store.save()

        XCTAssertFalse(saved)
        XCTAssertEqual(keychain.values["tax.apiKey"], "stored-key")
        XCTAssertNotNil(store.lastSaveError)
    }

    func testHandlesKeychainFailureWithoutLeakingAPIKey() async {
        let keychain = KeychainMock()
        keychain.saveError = TestError.keychainUnavailable
        let store = SettingsModel(
            preferences: PreferencesMock(), keychain: keychain,
            serviceFactory: UnusedServiceFactory.make)
        await store.load()
        store.apiKey = "never-log-this-key"

        let saved = await store.save()

        XCTAssertFalse(saved)
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertFalse(store.lastSaveError?.contains("never-log-this-key") ?? true)
    }

    func testRegistersSavedDeviceAgainAfterSettingsChange() async throws {
        let service = ServiceStub()
        let store = SettingsModel(
            preferences: PreferencesMock(values: [
                "tax.serverURL": "https://server.example",
                "tax.deviceToken": "token-1",
            ]),
            keychain: KeychainMock(values: ["tax.apiKey": "key"]),
            serviceFactory: { _, _ in service }
        )
        await store.load()

        try await store.registerSavedDeviceToken()
        store.serverURL = "https://new.example"
        try await store.registerSavedDeviceToken()

        let registrations = await service.registrations
        XCTAssertEqual(registrations.count, 2)
        XCTAssertEqual(registrations.map(\.0), ["token-1", "token-1"])
    }

    func testRejectsMalformedServerURL() async {
        let store = SettingsModel(
            preferences: PreferencesMock(),
            keychain: KeychainMock(values: ["tax.apiKey": "key"]),
            serviceFactory: UnusedServiceFactory.make
        )
        await store.load()
        store.serverURL = "not a server"
        XCTAssertNil(store.configuredService)
    }

    func testKeepsExplicitlySetServerURLAndUsesItForServices() async {
        let preferences = PreferencesMock()
        let keychain = KeychainMock(values: ["tax.apiKey": "key"])
        let store = SettingsModel(
            preferences: preferences, keychain: keychain, serviceFactory: UnusedServiceFactory.make)
        await store.load()

        store.serverURL = "https://server.example"
        let saved = await store.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(preferences.values["tax.serverURL"], "https://server.example")
        XCTAssertNotNil(store.configuredService)

        let reloaded = SettingsModel(
            preferences: preferences, keychain: keychain, serviceFactory: UnusedServiceFactory.make)
        await reloaded.load()
        XCTAssertEqual(reloaded.serverURL, "https://server.example")
    }
}

private enum UnusedServiceFactory {
    static func make(url: URL, key: String) -> any DeviceRegistering { ServiceStub() }
}

@MainActor
private final class ServiceFactoryRecorder {
    private(set) var creationCount = 0

    func make(url: URL, key: String) -> any DeviceRegistering {
        creationCount += 1
        return ServiceStub()
    }
}
