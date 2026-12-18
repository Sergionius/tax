import SwiftUI
import TaxDomain

struct WorkspaceView: View {
    let workspace: RemoteWorkspace
    @Environment(\.featureFactory) private var factory
    @State var model: WorkspaceModel
    @State private var launchedTerminal: RemoteTerminal?
    @State private var showingCreate = false
    @State private var newTitle = ""
    @State private var renameTarget: RemoteTerminal?
    @State private var renameTitle = ""
    @State private var closeTarget: RemoteTerminal?

    private var terminals: [RemoteTerminal]? { model.terminals.isEmpty && model.isLoadingTerminals ? nil : model.terminals }

    /// The screen title is the project name; displayName is the fallback.
    private var screenTitle: String {
        workspace.projectName.isEmpty ? workspace.displayName : workspace.projectName
    }

    var body: some View {
        List {
            terminalsSection
            quickCommandsSection
            filesSection
        }
        .listStyle(.plain)
        .workspaceScreenTheme()
        .workspaceScreenBackground()
        .navigationTitle(screenTitle)
        .navigationBarTitleDisplayMode(.inline)
        .workspacePrincipalTitle(screenTitle)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingCreate = true
                } label: {
                    Image(systemName: "plus")
                        .font(.workspaceUI(.body, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.accentLight)
                }
                .accessibilityLabel("New terminal")
            }
        }
        .task(id: factory?.connectionModel.onlineID) {
            if factory?.connectionModel.onlineID != nil { await model.load() }
        }
        .navigationDestination(item: $launchedTerminal) { terminal in
            if let factory { TerminalView(terminal: terminal, model: factory.makeTerminalModel(terminal.id), isScreenshotMode: factory.isScreenshotMode) }
        }
        .alert("Workspace action", isPresented: Binding(get: { model.actionError != nil }, set: { if !$0 { model.clearActionError() } })) {
            Button("OK") { model.clearActionError() }
        } message: { Text(model.actionError ?? "") }
        .alert("Create terminal", isPresented: $showingCreate) {
            TextField("Title (optional)", text: $newTitle)
            Button("Create") { Swift.Task { await model.createTerminal(title: newTitle.isEmpty ? nil : newTitle); newTitle = "" } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename terminal", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Title", text: $renameTitle)
            Button("Rename") { if let target = renameTarget { Swift.Task { await model.renameTerminal(target, title: renameTitle) } }; renameTarget = nil }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog("Close running terminal?", isPresented: Binding(get: { closeTarget != nil }, set: { if !$0 { closeTarget = nil } })) {
            Button("Close Terminal", role: .destructive) { if let target = closeTarget { Swift.Task { await model.closeTerminal(target) } }; closeTarget = nil }
            Button("Cancel", role: .cancel) { closeTarget = nil }
        }
    }

    @ViewBuilder
    private var terminalsSection: some View {
        Section {
            switch terminals {
            case nil:
                WorkspaceLoadingState(text: "Loading terminals…")
            case _ where model.terminalError != nil:
                Text(model.terminalError ?? "").workspaceCardListRow()
            case let loaded? where loaded.isEmpty:
                emptyTerminalsRow
            case let loaded?:
                ForEach(loaded) { terminal in
                    terminalRow(terminal)
                }
            }
        } header: {
            WorkspaceSectionHeader(title: "Terminals")
        }
    }

    @ViewBuilder
    private var quickCommandsSection: some View {
        Section {
            QuickCommandsView(model: model.quickCommands) { launchedTerminal = $0 }
        } header: {
            WorkspaceSectionHeader(title: "Quick Commands")
        }
    }

    private var filesSection: some View {
        Section {
            NavigationLink {
                if let factory { FileBrowserView(model: factory.makeFileBrowserModel(workspace.id, "")) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder")
                        .font(.workspaceUI(.title3))
                        .foregroundStyle(WorkspaceTheme.accent)
                        .frame(width: 26)
                    Text("Browse workspace files")
                        .font(.workspaceUI(.body, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.textHi)
                        .lineLimit(1)
                }
            }
            .buttonStyle(WorkspaceCardButtonStyle())
            .workspaceCardListRow()
        } header: {
            WorkspaceSectionHeader(title: "Files")
        }
    }

    private func terminalRow(_ terminal: RemoteTerminal) -> some View {
        NavigationLink(value: RemoteNavigationRoute.terminal(terminal)) {
            TerminalSessionCard(terminal: terminal)
        }
        .buttonStyle(WorkspaceCardButtonStyle())
        .workspaceEmphasis(isActive: terminal.connected)
        .workspaceCardListRow()
        .swipeActions {
            Button("Close", role: .destructive) { closeTarget = terminal }
            Button("Rename") { renameTarget = terminal; renameTitle = terminal.title }.tint(WorkspaceTheme.accent)
        }
    }

    private var emptyTerminalsRow: some View {
        VStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.workspaceUI(.title2))
                .foregroundStyle(WorkspaceTheme.textDim)
            Text("No terminals yet")
                .font(.workspaceUI(.subheadline))
                .foregroundStyle(WorkspaceTheme.textLo)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .workspaceCardListRow()
        .accessibilityElement(children: .combine)
    }
}

/// Connected sessions use the bright accent bar.
private struct TerminalSessionCard: View {
    let terminal: RemoteTerminal

    var body: some View {
        HStack(spacing: 12) {
            WorkspaceActiveBar(isActive: terminal.connected)
            Image(systemName: terminal.connected ? "terminal.fill" : "terminal")
                .font(.workspaceUI(.title3))
                .foregroundStyle(terminal.connected ? WorkspaceTheme.accent : WorkspaceTheme.accentDim)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(terminal.title)
                    .font(.workspaceUI(.body, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .lineLimit(1)
                Text(terminal.connected ? "Connected" : "Disconnected")
                    .font(.workspaceUI(.caption, weight: .medium))
                    .foregroundStyle(terminal.connected ? WorkspaceTheme.accentLight : WorkspaceTheme.textLo)
            }
        }
    }
}
