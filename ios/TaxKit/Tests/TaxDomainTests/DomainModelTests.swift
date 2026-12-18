import Foundation
import Testing
import TaxDomain

/// Independent checks of the moved domain entities, transferred from the
/// app test targets when the entities moved into TaxDomain.
struct DomainModelTests {
    @Test func pushModeDecodesEveryCaseRoundTrip() throws {
        for mode in PushMode.allCases {
            let data = try JSONEncoder().encode(mode)
            #expect(try JSONDecoder().decode(PushMode.self, from: data) == mode)
        }
    }

    @Test func pushModeTitlesAreEnglish() {
        #expect(PushMode.all.title == "All")
        #expect(PushMode.taxOnly.title == "Tax only")
        #expect(PushMode.off.title == "Off")
    }

    @Test func quickCommandTypesKeepDomainSemantics() {
        let executed = RemoteQuickCommand(id: "qc-run", label: "Status", scope: "global", repoID: nil, action: "terminal-command", command: "git status", appendEnter: true, agent: nil, prompt: nil)
        #expect(executed.id == "qc-run")
        #expect(!executed.isAgentPrompt)
        #expect(executed.appendsEnter)
        #expect(executed.kindSummary == "Terminal command")

        // appendEnter=false keeps the multi-line text verbatim for pasting.
        let pasted = RemoteQuickCommand(id: "qc-paste", label: "Paste", scope: "repo", repoID: "repo", action: "terminal-command", command: "echo one\necho two", appendEnter: false, agent: nil, prompt: nil)
        #expect(pasted.command == "echo one\necho two")
        #expect(!pasted.appendsEnter)
        #expect(pasted.kindSummary == "Terminal command · pasted without run")

        let agent = RemoteQuickCommand(id: "qc-agent", label: "Review", scope: "repo", repoID: "repo", action: "agent-prompt", command: nil, appendEnter: true, agent: "pi", prompt: "Review the diff")
        #expect(agent.isAgentPrompt)
        #expect(agent.prompt == "Review the diff")
        #expect(agent.kindSummary == "Agent prompt · pi")
    }

    @Test func quickCommandVisibilityFiltersByRepositoryKeepingOrcaOrder() {
        let workspace = RemoteWorkspace(
            id: "ws", projectID: "repo", projectName: "tax", path: "/workspace", branch: "main",
            displayName: "tax", terminalCount: 1, agentState: "active"
        )
        let commands = [
            RemoteQuickCommand(id: "a", label: "Global", scope: "global", repoID: nil, action: "terminal-command", command: "git status", appendEnter: nil, agent: nil, prompt: nil),
            RemoteQuickCommand(id: "b", label: "Other repo", scope: "repo", repoID: "other-repo", action: "terminal-command", command: "echo no", appendEnter: nil, agent: nil, prompt: nil),
            RemoteQuickCommand(id: "c", label: "This repo", scope: "repo", repoID: "repo", action: "agent-prompt", command: nil, appendEnter: nil, agent: "pi", prompt: "Review"),
        ]

        #expect(commands.visible(in: workspace).map(\.id) == ["a", "c"])
        #expect(commands[0].applies(to: workspace))
        #expect(!commands[1].applies(to: workspace))
        #expect(commands[2].applies(to: workspace))
    }

    @Test func fileEntryAndDocumentTrackRemoteRevisionAndLocalChanges() throws {
        let entry = RemoteFileEntry(name: "README.md", path: "docs/README.md", isDirectory: false, size: 12)
        #expect(entry.id == "docs/README.md")
        #expect(!entry.isDirectory)
        #expect(entry.size == 12)

        let original = Data("first".utf8)
        let document = RemoteFileDocument(
            workspaceID: "workspace", path: entry.path, kind: "text", data: original, revision: "abc", savedData: original
        )
        #expect(!document.isModified)
        #expect(document.id == "workspace:docs/README.md")

        var edited = document
        edited.data = Data("second".utf8)
        #expect(edited.isModified)
        #expect(edited.text == "second")
        #expect(!document.isModified, "value semantics keep the stored document unchanged")
    }

    @Test func workspaceAndTerminalValuesKeepDomainFields() throws {
        let workspace = RemoteWorkspace(id: "ws", projectID: "repo", projectName: "tax", path: "/workspace", branch: "main", displayName: "tax", terminalCount: 2, agentState: "active")
        #expect(workspace.id == "ws")
        #expect(workspace.projectID == "repo")
        #expect(workspace.terminalCount == 2)

        let terminal = RemoteTerminal(id: "term-1", workspaceID: "ws", title: "build", connected: true, writable: false, columns: 80, rows: 25)
        #expect(terminal.id == "term-1")
        #expect(terminal.workspaceID == "ws")
        #expect(terminal.columns == 80)

        let link = try JSONDecoder().decode(
            RemoteDeepLink.self,
            from: Data(#"{"hostID":"mac-main","workspaceID":"ws","terminalID":"term-1"}"#.utf8)
        )
        #expect(link == RemoteDeepLink(hostID: "mac-main", workspaceID: "ws", terminalID: "term-1"))
    }

    @Test func connectionStateKeepsWireCompatibleRawValues() {
        #expect(RemoteConnectionState.macOffline.rawValue == "mac_offline")
        #expect(RemoteConnectionState.orcaOffline.rawValue == "orca_offline")
    }
}
