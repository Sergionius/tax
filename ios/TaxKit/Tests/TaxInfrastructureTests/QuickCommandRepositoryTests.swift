import Foundation
import Testing
import TaxDomain
@testable import TaxInfrastructure

/// Deterministic Quick Command repository scenarios over the managed
/// `RemoteSession`: identifier-only launches, host-order preservation,
/// workspace correspondence and typed failures. A launch is never repeated
/// automatically, even when the connection drops mid-flight.
struct QuickCommandRepositoryTests {
    private static let key = Data(0..<32).base64EncodedString()
    private static let sessionID = Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!
    private static let salt = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!
    private static let configuration = RemoteConfiguration(
        serverURL: URL(string: "https://relay.example")!, apiKey: "key", hostID: "mac", deviceID: "phone", e2eeKey: key
    )

    private static let workspace = RemoteWorkspace(
        id: "ws-1", projectID: "repo-1", projectName: "Tax", path: "/workspace/Tax",
        branch: "main", displayName: "Tax", terminalCount: 0, agentState: "idle"
    )

    // MARK: - Fixtures

    /// The order in this array is the Orca order the host reports.
    private static let commandJSON: [[String: JSONValue]] = [
        [
            "id": .string("qc-global"), "label": .string("Run tests"), "scope": .string("global"),
            "action": .string("terminal-command"), "command": .string("npm test"), "append_enter": .bool(true)
        ],
        [
            "id": .string("qc-repo"), "label": .string("Lint"), "scope": .string("repo"),
            "repo_id": .string("repo-1"), "action": .string("terminal-command"), "command": .string("npm run lint")
        ],
        [
            "id": .string("qc-other-repo"), "label": .string("Other repo"), "scope": .string("repo"),
            "repo_id": .string("repo-9"), "action": .string("agent-prompt"), "agent": .string("planner"), "prompt": .string("Summarize")
        ]
    ]

    private static func terminalJSON(id: String, workspaceID: String) -> [String: JSONValue] {
        [
            "id": .string(id), "workspace_id": .string(workspaceID), "title": .string("Quick Command"),
            "connected": .bool(true), "writable": .bool(true), "columns": .int(80), "rows": .int(24)
        ]
    }

    // MARK: - List

    @Test func commandsDecodeInOrcaOrderAndStayUnfiltered() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.commands(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "quick_command.list")
        #expect(request.operationID != nil)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")

        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-1"), "commands": .array(Self.commandJSON.map(JSONValue.object))]
        )
        let commands = try await task.value
        // The repository keeps the host order and does not filter; the
        // workspace applicability stays the domain rule.
        #expect(commands.map(\.id) == ["qc-global", "qc-repo", "qc-other-repo"])
        // The existing filtering by repository survives: only the global and
        // the matching-repo command are visible in this workspace, in order.
        #expect(commands.visible(in: Self.workspace).map(\.id) == ["qc-global", "qc-repo"])
    }

    @Test func commandsForAnotherWorkspaceAreRejected() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.commands(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["workspace_id": .string("ws-other"), "commands": .array([])]
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("quick_command.list answered for workspace ws-other instead of ws-1"))
    }

    @Test func emptyCommandListReturnsAnEmptyArray() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.commands(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(to: request, on: bundle, payload: ["workspace_id": .string("ws-1"), "commands": .array([])])
        let commands = try await task.value
        #expect(commands.isEmpty)
        #expect(commands.visible(in: Self.workspace).isEmpty)
    }

    @Test func malformedCommandListSurfacesAsInvalidResponse() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.commands(workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        // The commands key is missing entirely.
        try await Self.respond(to: request, on: bundle, payload: ["workspace_id": .string("ws-1")])
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .invalidResponse("quick_command.list returned an unexpected result shape"))
    }

    // MARK: - Run

    @Test func runSendsOnlyIdentifiersAndReturnsTheLaunchedTerminal() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.run(commandID: "qc-global", workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        let request = try await Self.lastSentControlEnvelope(bundle)
        #expect(request.type == "quick_command.run")
        #expect(request.operationID != nil)
        // Only the identifiers travel: the host re-reads the command content.
        #expect(request.payload.value.count == 2)
        #expect(request.payload.value["workspace_id"]?.string == "ws-1")
        #expect(request.payload.value["command_id"]?.string == "qc-global")

        try await Self.respond(
            to: request, on: bundle,
            payload: ["terminal": .object(Self.terminalJSON(id: "t-launched", workspaceID: "ws-1"))]
        )
        let terminal = try await task.value
        #expect(terminal.id == "t-launched")
        #expect(terminal.workspaceID == "ws-1")
    }

    @Test func runRejectsATerminalFromAnotherWorkspace() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.run(commandID: "qc-global", workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.respond(
            to: request, on: bundle,
            payload: ["terminal": .object(Self.terminalJSON(id: "t-launched", workspaceID: "ws-other"))]
        )
        let error = try await Self.finishedRemoteError(task)
        guard case .invalidResponse = error else {
            Issue.record("expected invalidResponse, got \(error)")
            return
        }
    }

    @Test func serverRefusalSurfacesAsTypedServerError() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.run(commandID: "qc-gone", workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }
        let request = try await Self.lastSentControlEnvelope(bundle)
        try await Self.feed(
            RemoteControlEnvelope(
                version: 1, type: "protocol.error", requestID: request.requestID, operationID: nil,
                payload: DataValue([
                    "ok": .bool(false), "code": .string("unknown_command"),
                    "message": .string("quick command is not available")
                ])
            ),
            on: bundle
        )
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .server(code: "unknown_command", message: "quick command is not available"))
    }

    // MARK: - No automatic repetition

    @Test func droppedConnectionNeverRepeatsALaunch() async throws {
        let bundle = try await Self.makeOnlineBundle()
        let repository = bundle.repository
        let task = Task { try await repository.run(commandID: "qc-global", workspaceID: "ws-1") }
        try await Self.waitUpTo(.seconds(2)) { await bundle.transport.sent.count == 2 }

        // The launch becomes ambiguous: the connection drops before an answer.
        await bundle.transport.close()
        let error = try await Self.finishedRemoteError(task)
        #expect(error == .connectionLost)
        // Exactly one quick_command.run was ever sent — no automatic repeat.
        let request = try await Self.sentControlEnvelope(at: 1, bundle: bundle)
        #expect(request.type == "quick_command.run")
        #expect(await bundle.transport.sent.count == 2)
    }

    // MARK: - Fixtures and helpers

    private struct Bundle {
        let transport: WebSocketTransportFake
        let peer: HostCryptoPeer
        let reader: DeviceFrameReader
        let time: ManualSessionTime
        let session: RemoteSession
        let repository: RemoteQuickCommandRepository
    }

    private static func makeBundle() throws -> Bundle {
        let transport = WebSocketTransportFake()
        let peer = try HostCryptoPeer(key: key, hostID: "mac", deviceID: "phone", sessionID: sessionID, salt: salt)
        let reader = try DeviceFrameReader(key: key, hostID: "mac", deviceID: "phone", sessionID: sessionID, salt: salt)
        let time = ManualSessionTime()
        let session = RemoteSession(time: time, reconnectDelay: .seconds(1), requestTimeout: .seconds(30)) { _ in
            try RemoteClient(transport: transport, key: key, hostID: "mac", deviceID: "phone", sessionID: sessionID, salt: salt)
        }
        return Bundle(
            transport: transport, peer: peer, reader: reader, time: time, session: session,
            repository: RemoteQuickCommandRepository(session: session)
        )
    }

    private static func makeOnlineBundle() async throws -> Bundle {
        let bundle = try makeBundle()
        await bundle.session.connect(configuration: configuration)
        try await waitUpTo(.seconds(2)) { await bundle.transport.isReceivePending }
        try await feed(
            RemoteControlEnvelope(
                version: 1, type: "host.hello", requestID: "hello", operationID: nil,
                payload: DataValue(["diagnostic": .object(["state": .string("ok")])])
            ),
            on: bundle
        )
        try await waitUpTo(.seconds(2)) { await bundle.session.phase == RemoteSessionPhase.online }
        return bundle
    }

    /// Decrypts and decodes one recorded device-to-host control frame.
    private static func sentControlEnvelope(at index: Int, bundle: Bundle) async throws -> RemoteControlEnvelope {
        let sent = await bundle.transport.sent
        guard case let .data(frame) = sent[index] else {
            Issue.record("expected a binary control frame at \(index)")
            throw WebSocketTransportFakeError.injected("no control frame")
        }
        let plaintext = try bundle.reader.decrypt(frame)
        return try JSONDecoder().decode(RemoteControlEnvelope.self, from: plaintext)
    }

    private static func lastSentControlEnvelope(_ bundle: Bundle) async throws -> RemoteControlEnvelope {
        let count = await bundle.transport.sent.count
        return try await sentControlEnvelope(at: count - 1, bundle: bundle)
    }

    /// Answers a request with `operation.result` carrying the same request id.
    private static func respond(
        to request: RemoteControlEnvelope, on bundle: Bundle, payload: [String: JSONValue]
    ) async throws {
        try await feed(
            RemoteControlEnvelope(
                version: 1, type: "operation.result", requestID: request.requestID,
                operationID: request.operationID, payload: DataValue(payload)
            ),
            on: bundle
        )
    }

    private static func feed(_ envelope: RemoteControlEnvelope, on bundle: Bundle) async throws {
        let plaintext = try JSONEncoder().encode(envelope)
        let frame = try bundle.peer.encrypt(channel: 1, plaintext: plaintext)
        await bundle.transport.feed(.data(frame))
    }

    /// Awaits the task and returns its typed `RemoteError`; records an issue
    /// when the call unexpectedly succeeded or failed with another error.
    private static func finishedRemoteError<T: Sendable>(_ task: Task<T, any Error>) async throws -> RemoteError {
        do {
            _ = try await task.value
        } catch {
            guard let remote = error as? RemoteError else {
                Issue.record("expected RemoteError, got \(error)")
                throw WebSocketTransportFakeError.injected("not a RemoteError")
            }
            return remote
        }
        Issue.record("expected the call to fail")
        throw WebSocketTransportFakeError.injected("expected the call to fail")
    }

    private static func waitUpTo(_ duration: Duration, until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + duration
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                Issue.record("condition not met within \(duration)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
