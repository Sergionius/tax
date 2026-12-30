import XCTest
import TaxDomain
import TaxPresentation
import TaxInfrastructure
@testable import tax

@MainActor
final class AppContainerTests: XCTestCase {
    func testFactoriesUseConfiguredRepositoriesAndKeepSettingsAppScoped() {
        let settings = SettingsModel(
            preferences: PreferencesStub(),
            keychain: KeychainStub(),
            serviceFactory: { _, _ in ServiceStub() }
        )
        let repositories = MockRemoteRepositories()
        let container = AppContainer(
            settings: settings,
            workspaceRepository: repositories,
            quickCommandRepository: repositories,
            fileRepository: repositories,
            terminalRepository: repositories
        )

        XCTAssertTrue(container.makeSettingsModel() === settings)
        XCTAssertTrue(container.makeWorkspaceListModel() !== container.makeWorkspaceListModel())
        let terminalModel = container.featureFactory.makeTerminalModel("terminal")
        XCTAssertEqual(terminalModel.terminalID, "terminal")
    }
}

@MainActor
private final class PreferencesStub: PreferencesStoring {
    func string(forKey key: String) -> String? { nil }
    func set(_ value: String, forKey key: String) {}
}

@MainActor
private final class KeychainStub: KeychainStoring {
    func save(key: String, value: String) async throws {}
    func load(key: String) async throws -> String? { nil }
    func delete(key: String) async throws {}
}
