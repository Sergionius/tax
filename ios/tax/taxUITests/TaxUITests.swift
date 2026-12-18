import XCTest

@MainActor
final class TaxUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testFirstLaunchShowsRemoteConfigurationState() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Remote workspace not configured"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Add host, device, and encryption settings."].exists)
        XCTAssertFalse(app.staticTexts["Mock tax task"].exists)
    }

    func testSettingsExposeRemoteConfigurationAndNoTaskReplyControls() {
        let app = launch()
        app.buttons["settings.open"].tap()
        XCTAssertTrue(app.textFields["settings.serverURL"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["settings.apiKey"].exists)
        XCTAssertTrue(app.textFields["Host ID"].exists)
        XCTAssertTrue(app.textFields["Device ID"].exists)
        XCTAssertTrue(app.secureTextFields["256-bit encryption key"].exists)
        XCTAssertFalse(app.buttons["reply.send"].exists)

        XCTAssertFalse(app.staticTexts["Renderer"].exists)
    }

    func testScreenshotModeUsesDeterministicWorkspaceFixtures() {
        let app = launch("--screenshot-mode", "--screenshot-screen", "workspaces")

        XCTAssertTrue(app.staticTexts["Atlas"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Orbit API"].exists)
        XCTAssertTrue(app.staticTexts["Release Notes"].exists)
    }

    func testWorkspaceOpensTerminalThroughRealNavigation() {
        let app = launch("--screenshot-mode", "--screenshot-screen", "workspaces")
        let workspace = app.staticTexts["Atlas"].firstMatch
        XCTAssertTrue(workspace.waitForExistence(timeout: 8))
        workspace.tap()
        let terminal = app.staticTexts["tests"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        terminal.tap()
        XCTAssertTrue(app.navigationBars["tests"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
    }

    func testScreenshotDetailScreensIncludeBackButton() {
        for screen in ["files", "settings"] {
            let app = launch("--screenshot-mode", "--screenshot-screen", screen)
            XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 8), "Missing Back button on \(screen)")
            app.buttons["Back"].tap()
            XCTAssertTrue(app.staticTexts["Atlas"].waitForExistence(timeout: 8))
            app.terminate()
        }
    }

    func testTerminalFixtureAppliesSnapshotAndOpensKeyboard() {
        let app = launch("--screenshot-mode", "--screenshot-screen", "terminal")
        XCTAssertTrue(app.navigationBars["⋮  π - tax"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Loading terminal…"].exists)
    }

    func testLiveRelayListsWorkspacesAndOpensFiles() throws {
        let environment = ProcessInfo.processInfo.environment
        let required = ["TAX_UI_SERVER", "TAX_UI_API_KEY", "TAX_UI_E2EE_KEY"]
        guard required.allSatisfy({ environment[$0]?.isEmpty == false }) else {
            throw XCTSkip("Live relay smoke requires an explicit test server and credentials")
        }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--live-relay"]
        for key in required + ["TAX_UI_HOST_ID", "TAX_UI_DEVICE_ID"] {
            app.launchEnvironment[key] = environment[key]
        }
        app.launch()

        let workspace = app.staticTexts["main"].firstMatch
        XCTAssertTrue(workspace.waitForExistence(timeout: 20))
        workspace.tap()
        XCTAssertTrue(app.staticTexts["Browse workspace files"].waitForExistence(timeout: 10))
        app.staticTexts["Browse workspace files"].tap()
        XCTAssertTrue(app.navigationBars["Files"].waitForExistence(timeout: 10))
    }

    @discardableResult
    private func launch(_ arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"] + arguments
        app.launch()
        return app
    }
}
