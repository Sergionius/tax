import Foundation
import TaxDomain

// Deliberately ignore cancellation until the test releases each call. This models
// a transport that can deliver a late success or failure even after cancellation.
actor Responses<Value: Sendable> {
    typealias Reply = CheckedContinuation<Value, any Error>
    private var calls: [Reply] = []
    private var observers: [CheckedContinuation<Reply, Never>] = []

    func read() async throws -> Value {
        try await withCheckedThrowingContinuation { reply in
            if observers.isEmpty { calls.append(reply) }
            else { observers.removeFirst().resume(returning: reply) }
        }
    }

    func next() async -> Reply {
        if !calls.isEmpty { return calls.removeFirst() }
        return await withCheckedContinuation { observers.append($0) }
    }
}

let sampleWorkspace = RemoteWorkspace(id: "ws", projectID: "p", projectName: "Project", path: "/", branch: "main", displayName: "Project", terminalCount: 0, agentState: "idle")
let sampleTerminal = RemoteTerminal(id: "term", workspaceID: "ws", title: "Shell", connected: false, writable: true, columns: nil, rows: nil)
let sampleCommand = RemoteQuickCommand(id: "cmd", label: "Run", scope: "global", repoID: nil, action: "terminal-command", command: "echo", appendEnter: true, agent: nil, prompt: nil)

struct FeatureWorkspaceRepository: WorkspaceRepository {
    var lists: Responses<[RemoteWorkspace]>?
    var inventories: Responses<[RemoteTerminal]>?
    var workspaceValues = [sampleWorkspace]
    var terminalValues = [sampleTerminal]

    func workspaces() async throws -> [RemoteWorkspace] { try await lists?.read() ?? workspaceValues }
    func terminals(workspaceID: String) async throws -> [RemoteTerminal] { try await inventories?.read() ?? terminalValues }
    func createTerminal(workspaceID: String, title: String?) async throws -> RemoteTerminal { sampleTerminal }
    func renameTerminal(terminalID: String, title: String) async throws {}
    func closeTerminal(terminalID: String) async throws {}
}

struct FeatureQuickCommandRepository: QuickCommandRepository {
    var lists: Responses<[RemoteQuickCommand]>?
    var runs: Responses<RemoteTerminal>?
    func commands(workspaceID: String) async throws -> [RemoteQuickCommand] { try await lists?.read() ?? [sampleCommand] }
    func run(commandID: String, workspaceID: String) async throws -> RemoteTerminal { try await runs?.read() ?? sampleTerminal }
}

struct FeatureFileRepository: FileRepository {
    var lists: Responses<[RemoteFileEntry]>?
    var searches: Responses<[RemoteFileEntry]>?
    var reads: Responses<RemoteFileDocument>?
    var writes: Responses<RemoteFileSaveConfirmation>?

    func list(workspaceID: String, path: String, limit: Int) async throws -> [RemoteFileEntry] {
        try await lists?.read() ?? []
    }
    func search(workspaceID: String, query: String, limit: Int) async throws -> [RemoteFileEntry] {
        try await searches?.read() ?? []
    }
    func read(workspaceID: String, path: String) async throws -> RemoteFileDocument {
        if let reads { return try await reads.read() }
        let data = Data("initial".utf8)
        return RemoteFileDocument(workspaceID: workspaceID, path: path, kind: "text", data: data, revision: "r1", savedData: data)
    }
    func write(workspaceID: String, path: String, data: Data, expectedRevision: String, force: Bool) async throws -> RemoteFileSaveConfirmation {
        try await writes?.read() ?? RemoteFileSaveConfirmation(revision: "r2")
    }
}
