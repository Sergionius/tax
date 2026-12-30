import Foundation
import TaxDomain
import TaxInfrastructure
import TaxPresentation

/// Owns application-scoped dependencies. Screens receive models, never the container.
@MainActor
final class AppContainer {
    let settings: SettingsModel
    let session: RemoteSession
    let connectionModel: ConnectionModel
    let workspaceRepository: any WorkspaceRepository
    let quickCommandRepository: any QuickCommandRepository
    let fileRepository: any FileRepository
    let terminalRepository: any TerminalRepository
    let navigationModel: NavigationModel
    let appLifecycle: AppLifecycle
    private let requestPushAuthorization: @MainActor @Sendable () async throws -> Bool
    private let isScreenshotMode: Bool
    private let isMockMode: Bool
    var featureFactory: FeatureFactory {
        FeatureFactory(
            makeWorkspaceListModel: makeWorkspaceListModel,
            makeWorkspaceModel: makeWorkspaceModel,
            makeTerminalModel: { self.makeTerminalModel(terminalID: $0) },
            makeFileBrowserModel: { self.makeFileBrowserModel(workspaceID: $0, path: $1) },
            makeFileEditorModel: { self.makeFileEditorModel(workspaceID: $0, path: $1) },
            makeNavigationModel: { self.navigationModel },
            makeSettingsModel: makeSettingsModel,
            connectionModel: connectionModel,
            requestPushAuthorization: requestPushAuthorization,
            isScreenshotMode: isScreenshotMode
        )
    }

    init(
        settings: SettingsModel,
        session: RemoteSession = RemoteSession(),
        phaseSource: (any RemoteSessionManaging)? = nil,
        workspaceRepository: (any WorkspaceRepository)? = nil,
        quickCommandRepository: (any QuickCommandRepository)? = nil,
        fileRepository: (any FileRepository)? = nil,
        terminalRepository: (any TerminalRepository)? = nil,
        requestPushAuthorization: @escaping @MainActor @Sendable () async throws -> Bool = { false },
        isScreenshotMode: Bool = false,
        isMockMode: Bool = false
    ) {
        self.settings = settings
        self.session = session
        self.requestPushAuthorization = requestPushAuthorization
        self.isScreenshotMode = isScreenshotMode
        self.isMockMode = isMockMode
        let remoteWorkspaces = RemoteWorkspaceRepository(session: session)
        self.workspaceRepository = workspaceRepository ?? remoteWorkspaces
        self.quickCommandRepository = quickCommandRepository ?? RemoteQuickCommandRepository(session: session)
        self.fileRepository = fileRepository ?? RemoteFileRepository(session: session)
        self.terminalRepository = terminalRepository ?? RemoteTerminalRepository(session: session)
        connectionModel = ConnectionModel(session: phaseSource ?? session)
        navigationModel = NavigationModel(hostID: settings.hostID, repository: self.workspaceRepository)
        appLifecycle = AppLifecycle(session: session)
    }

    func makeWorkspaceListModel() -> WorkspaceListModel {
        WorkspaceListModel(repository: workspaceRepository)
    }

    func makeWorkspaceModel(_ workspace: RemoteWorkspace) -> WorkspaceModel {
        WorkspaceModel(workspace: workspace, workspaces: workspaceRepository, commands: quickCommandRepository)
    }

    func makeQuickCommandsModel(_ workspace: RemoteWorkspace) -> QuickCommandsModel {
        QuickCommandsModel(workspace: workspace, repository: quickCommandRepository)
    }

    func makeTerminalModel(terminalID: String) -> TerminalModel {
        let reporter: (any TaskReadReporting)? =
            !isMockMode && !isScreenshotMode
                ? settings.remoteConfiguration.map {
                    TaskReadService(baseURL: $0.serverURL, apiKey: $0.apiKey)
                }
                : nil
        return TerminalModel(
            terminalID: terminalID,
            repository: terminalRepository,
            hostID: settings.remoteConfiguration?.hostID ?? "",
            taskReadReporter: reporter
        )
    }

    func makeFileBrowserModel(workspaceID: String, path: String = "") -> FileBrowserModel {
        FileBrowserModel(workspaceID: workspaceID, path: path, repository: fileRepository)
    }

    func makeFileEditorModel(workspaceID: String, path: String) -> FileEditorModel {
        FileEditorModel(workspaceID: workspaceID, path: path, repository: fileRepository)
    }

    func makeSettingsModel() -> SettingsModel { settings }
}
