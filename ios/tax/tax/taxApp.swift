import SwiftUI
import TaxDomain
import TaxPresentation
import UserNotifications

@main
struct TaxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var container = AppEnvironment.makeContainer()
    @State private var pushRevision = 0
    private let pendingDestinations = AppEnvironment.makePendingDestinationStore()

    private struct LifecycleKey: Equatable {
        let phase: ScenePhase
        let configuration: RemoteConfiguration?
    }

    private struct RouteKey: Equatable {
        let onlineID: UUID?
        let revision: Int
        let active: Bool
    }

    var body: some Scene {
        WindowGroup {
            rootView
                .environment(\.featureFactory, container.featureFactory)
                .environment(container.settings)
                .onAppear {
                    appDelegate.installDeviceTokenHandler { token in
                        guard !AppEnvironment.isUITesting else { return }
                        await container.settings.load()
                        container.settings.saveDeviceToken(token)
                        await container.settings.registerDeviceToken()
                    }
                }
                .task { await container.settings.load() }
                .task { await container.connectionModel.observe() }
                .onChange(of: container.settings.remoteConfiguration) { _, configuration in
                    container.navigationModel.applyHost(configuration?.hostID ?? "")
                }
                .task(id: LifecycleKey(phase: scenePhase, configuration: container.settings.remoteConfiguration)) {
                    guard !AppEnvironment.usesMockTransport, !Task.isCancelled else { return }
                    switch scenePhase {
                    case .active: await container.appLifecycle.start(configuration: container.settings.remoteConfiguration)
                    case .background: await container.appLifecycle.suspend()
                    default: break
                    }
                }
                .task(id: scenePhase) {
                    if scenePhase == .active, !AppEnvironment.isUITesting {
                        try? await UNUserNotificationCenter.current().setBadgeCount(0)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .taxOpenRemoteDestination)) { _ in
                    // The delegate already persisted the latest destination. One consumer
                    // handles both a cold start and notifications received while offline.
                    pushRevision &+= 1
                }
                .task(id: RouteKey(onlineID: container.connectionModel.onlineID, revision: pushRevision, active: scenePhase == .active)) {
                    guard !AppEnvironment.isUITesting, scenePhase == .active,
                          container.connectionModel.onlineID != nil, !Task.isCancelled,
                          let destination = pendingDestinations.consume() else { return }
                    await container.navigationModel.open(destination)
                }
        }
    }

    @ViewBuilder private var rootView: some View {
        if !container.settings.isLoaded {
            ProgressView()
        } else {
            #if DEBUG
            if let screen = AppEnvironment.screenshotScreen, screen != .workspaces {
                ScreenshotRoot(screen: screen, container: container)
            } else {
                ContentView()
            }
            #else
            ContentView()
            #endif
        }
    }
}

#if DEBUG
private struct ScreenshotRoot: View {
    let container: AppContainer
    @State private var path: [ScreenshotScreen]

    init(screen: ScreenshotScreen, container: AppContainer) {
        self.container = container
        _path = State(initialValue: [screen])
    }

    var body: some View {
        if path.isEmpty {
            ContentView()
        } else {
            NavigationStack(path: $path) {
                Color.clear.navigationDestination(for: ScreenshotScreen.self) { screen in
                    switch screen {
                    case .files:
                        FileBrowserView(model: container.makeFileBrowserModel(workspaceID: ScreenshotFixtures.primaryWorkspace.id))
                    case .settings:
                        SettingsView(requestPushAuthorization: container.featureFactory.requestPushAuthorization)
                    case .terminal:
                        let terminal = ScreenshotFixtures.primaryTerminal
                        TerminalView(terminal: terminal, model: container.makeTerminalModel(terminalID: terminal.id), isScreenshotMode: true)
                    case .workspaces: EmptyView()
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}
#endif
