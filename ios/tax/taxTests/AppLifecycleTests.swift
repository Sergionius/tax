import TaxDomain
import XCTest
@testable import tax

@MainActor
final class AppLifecycleTests: XCTestCase {
    func testOneConnectionPerAppliedConfigurationAndIdempotentResume() async throws {
        let session = LifecycleRecorder()
        let lifecycle = AppLifecycle(session: session)
        let url = try XCTUnwrap(URL(string: "https://relay.example"))
        func config(_ host: String) -> RemoteConfiguration {
            .init(serverURL: url, apiKey: "fixture", hostID: host, deviceID: "phone", e2eeKey: "fixture")
        }
        await lifecycle.start(configuration: nil)
        await lifecycle.start(configuration: config("first"))
        await lifecycle.start(configuration: config("first"))
        await lifecycle.suspend()
        await lifecycle.suspend()
        await lifecycle.start(configuration: config("first"))
        await lifecycle.start(configuration: config("other"))
        await lifecycle.start(configuration: nil)
        let actions = await session.actions
        XCTAssertEqual(actions, ["first", "suspend", "resume", "other", "disconnect"])
    }
}

private actor LifecycleRecorder: RemoteSessionManaging {
    private(set) var actions: [String] = []
    func connect(configuration: RemoteConfiguration) async { actions.append(configuration.hostID) }
    func suspend() async { actions.append("suspend") }
    func resume() async { actions.append("resume") }
    func disconnect() async { actions.append("disconnect") }
    func phases() async -> AsyncStream<RemoteSessionPhase> { AsyncStream { $0.finish() } }
}
