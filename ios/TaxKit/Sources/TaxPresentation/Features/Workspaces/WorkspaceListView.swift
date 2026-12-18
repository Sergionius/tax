import SwiftUI
import TaxDomain

public struct WorkspaceListView: View {
    @Environment(\.featureFactory) private var factory
    @State private var model: WorkspaceListModel
    let navigation: NavigationModel
    let settings: SettingsModel
    let connection: ConnectionModel

    public init(model: WorkspaceListModel, navigation: NavigationModel, settings: SettingsModel, connection: ConnectionModel) {
        _model = State(initialValue: model)
        self.navigation = navigation
        self.settings = settings
        self.connection = connection
    }

    public var body: some View {
        NavigationStack(path: Binding(get: { navigation.path }, set: { navigation.set($0) })) {
            Group {
                if settings.remoteConfiguration == nil {
                    WorkspaceEmptyState(title: "Remote workspace not configured", icon: "desktopcomputer",
                                        description: "Add host, device, and encryption settings.")
                } else if connection.state == .incompatible {
                    WorkspaceEmptyState(title: "Orca incompatible", icon: "exclamationmark.triangle",
                                        description: "Update Orca to a supported version.")
                } else if model.workspaces.isEmpty && (model.isLoading || connection.state == .connecting || connection.state == .reconnecting) {
                    WorkspaceLoadingState(text: "Connecting to Mac…", fillsScreen: true)
                } else if model.workspaces.isEmpty {
                    WorkspaceEmptyState(title: connection.state == .online ? "No open Orca workspaces" : "Mac offline", icon: "rectangle.stack")
                } else {
                    List(model.workspaces) { workspace in
                        NavigationLink(value: RemoteNavigationRoute.workspace(workspace)) {
                            WorkspaceListCard(workspace: workspace)
                        }
                        .buttonStyle(WorkspaceCardButtonStyle())
                        .workspaceEmphasis(isActive: workspace.isVisuallyActive)
                        .workspaceCardListRow()
                        .accessibilityIdentifier("workspace.\(workspace.id)")
                    }.listStyle(.plain)
                }
            }
            .workspaceScreenTheme()
            .workspaceScreenBackground()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("tax").font(.workspaceUI(.title2, weight: .semibold)).foregroundStyle(WorkspaceTheme.textHi)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    WorkspaceConnectionIndicator(state: connection.state).padding(.leading, 8)
                    NavigationLink {
                        if let factory { SettingsView(requestPushAuthorization: factory.requestPushAuthorization).environment(settings) }
                    } label: {
                        Image(systemName: "gear").font(.workspaceUI(.body, weight: .medium)).foregroundStyle(WorkspaceTheme.textLo)
                    }.accessibilityIdentifier("settings.open")
                }
            }
            .navigationDestination(for: RemoteNavigationRoute.self) { route in
                if let factory {
                    switch route {
                    case .workspace(let workspace): WorkspaceView(workspace: workspace, model: factory.makeWorkspaceModel(workspace))
                    case .terminal(let terminal): TerminalView(terminal: terminal, model: factory.makeTerminalModel(terminal.id), isScreenshotMode: factory.isScreenshotMode)
                    }
                }
            }
            .onChange(of: settings.remoteConfiguration) { _, _ in model.reset() }
            .task(id: connection.onlineID) { await model.loadWhenOnline(connection.onlineID) }
            .refreshable { await model.loadWhenOnline(connection.onlineID) }
            .alert("Remote connection", isPresented: Binding(get: { model.error != nil || navigation.error != nil }, set: { if !$0 { clearError() } })) {
                Button("OK") { clearError() }
            } message: { Text(navigation.error ?? model.error ?? "") }
        }
    }

    private func clearError() {
        navigation.clearError()
        model.clearError()
    }
}
