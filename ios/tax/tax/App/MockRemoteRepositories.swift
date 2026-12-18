import Foundation
import TaxDomain

actor MockRemoteRepositories: WorkspaceRepository, QuickCommandRepository, FileRepository, TerminalRepository {
    private var workspaceValues: [RemoteWorkspace]
    private var terminalValues: [String: [RemoteTerminal]]
    private var fileValues: [String: [RemoteFileEntry]]
    private var documents: [String: RemoteFileDocument]

    init(workspaces: [RemoteWorkspace] = [], terminals: [String: [RemoteTerminal]] = [:], files: [String: [RemoteFileEntry]] = [:]) {
        workspaceValues = workspaces
        terminalValues = terminals
        fileValues = files
        documents = [:]
    }

    func workspaces() async throws -> [RemoteWorkspace] { workspaceValues }
    func terminals(workspaceID: String) async throws -> [RemoteTerminal] { terminalValues[workspaceID] ?? [] }
    func createTerminal(workspaceID: String, title: String?) async throws -> RemoteTerminal {
        let terminal = RemoteTerminal(id: UUID().uuidString, workspaceID: workspaceID, title: title ?? "Terminal", connected: false, writable: true, columns: 80, rows: 24)
        terminalValues[workspaceID, default: []].append(terminal)
        return terminal
    }
    func renameTerminal(terminalID: String, title: String) async throws {
        for key in terminalValues.keys {
            guard let index = terminalValues[key]?.firstIndex(where: { $0.id == terminalID }) else { continue }
            var values = terminalValues[key] ?? []
            let old = values[index]
            values[index] = RemoteTerminal(id: old.id, workspaceID: old.workspaceID, title: title, connected: old.connected, writable: old.writable, columns: old.columns, rows: old.rows)
            terminalValues[key] = values
            return
        }
    }
    func closeTerminal(terminalID: String) async throws {
        for key in Array(terminalValues.keys) { terminalValues[key]?.removeAll { $0.id == terminalID } }
    }
    func commands(workspaceID: String) async throws -> [RemoteQuickCommand] { [] }
    func run(commandID: String, workspaceID: String) async throws -> RemoteTerminal {
        try await createTerminal(workspaceID: workspaceID, title: commandID)
    }
    func list(workspaceID: String, path: String, limit: Int) async throws -> [RemoteFileEntry] {
        Array((fileValues[workspaceID] ?? []).filter { path.isEmpty ? !$0.path.contains("/") : $0.path.hasPrefix(path) }.prefix(limit))
    }
    func search(workspaceID: String, query: String, limit: Int) async throws -> [RemoteFileEntry] {
        Array((fileValues[workspaceID] ?? []).filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(limit))
    }
    func read(workspaceID: String, path: String) async throws -> RemoteFileDocument {
        documents["\(workspaceID):\(path)"] ?? RemoteFileDocument(workspaceID: workspaceID, path: path, kind: "text", data: Data(), revision: "mock", savedData: Data())
    }
    func write(workspaceID: String, path: String, data: Data, expectedRevision: String, force: Bool) async throws -> RemoteFileSaveConfirmation {
        let revision = UUID().uuidString
        documents["\(workspaceID):\(path)"] = RemoteFileDocument(workspaceID: workspaceID, path: path, kind: "text", data: data, revision: revision, savedData: data)
        return RemoteFileSaveConfirmation(revision: revision)
    }
    private var viewport: TerminalViewport?
    private var output: AsyncThrowingStream<TerminalEvent, any Error>.Continuation?

    func activate(terminalID: String, viewport: TerminalViewport) async throws { self.viewport = viewport }
    func events() async -> AsyncThrowingStream<TerminalEvent, any Error> {
        output?.finish()
        let (stream, continuation) = AsyncThrowingStream<TerminalEvent, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        output = continuation
        #if DEBUG
        if let viewport { continuation.yield(.snapshot(ScreenshotFixtures.terminalSnapshot(rows: viewport.rows))) }
        #endif
        return stream
    }
    func sendInput(terminalID: String, data: Data) async throws {}
    func resize(terminalID: String, viewport: TerminalViewport) async throws {}
    func resubscribe(terminalID: String, viewport: TerminalViewport) async throws { self.viewport = viewport }
    func stopObserving() async { output?.finish(); output = nil }
}

extension MockRemoteRepositories: RemoteSessionManaging {
    func phases() async -> AsyncStream<RemoteSessionPhase> {
        AsyncStream { $0.yield(.online); $0.finish() }
    }
    func connect(configuration: RemoteConfiguration) async {}
    func suspend() async {}
    func resume() async {}
    func disconnect() async {}
}
