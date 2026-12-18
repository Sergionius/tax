import SwiftUI
import TaxDomain

/// Typed screen/model construction boundary supplied by the application composition root.
@MainActor
public struct FeatureFactory {
    public let makeWorkspaceListModel: () -> WorkspaceListModel
    public let makeWorkspaceModel: (RemoteWorkspace) -> WorkspaceModel
    public let makeTerminalModel: (String) -> TerminalModel
    public let makeFileBrowserModel: (String, String) -> FileBrowserModel
    public let makeFileEditorModel: (String, String) -> FileEditorModel
    public let makeNavigationModel: () -> NavigationModel
    public let makeSettingsModel: () -> SettingsModel
    public let connectionModel: ConnectionModel
    public let requestPushAuthorization: @MainActor @Sendable () async throws -> Bool
    public let isScreenshotMode: Bool

    public init(
        makeWorkspaceListModel: @escaping () -> WorkspaceListModel,
        makeWorkspaceModel: @escaping (RemoteWorkspace) -> WorkspaceModel,
        makeTerminalModel: @escaping (String) -> TerminalModel,
        makeFileBrowserModel: @escaping (String, String) -> FileBrowserModel,
        makeFileEditorModel: @escaping (String, String) -> FileEditorModel,
        makeNavigationModel: @escaping () -> NavigationModel,
        makeSettingsModel: @escaping () -> SettingsModel,
        connectionModel: ConnectionModel,
        requestPushAuthorization: @escaping @MainActor @Sendable () async throws -> Bool = { false },
        isScreenshotMode: Bool = false
    ) {
        self.makeWorkspaceListModel = makeWorkspaceListModel
        self.makeWorkspaceModel = makeWorkspaceModel
        self.makeTerminalModel = makeTerminalModel
        self.makeFileBrowserModel = makeFileBrowserModel
        self.makeFileEditorModel = makeFileEditorModel
        self.makeNavigationModel = makeNavigationModel
        self.makeSettingsModel = makeSettingsModel
        self.connectionModel = connectionModel
        self.requestPushAuthorization = requestPushAuthorization
        self.isScreenshotMode = isScreenshotMode
    }
}

private struct FeatureFactoryKey: EnvironmentKey {
    static let defaultValue: FeatureFactory? = nil
}

public extension EnvironmentValues {
    var featureFactory: FeatureFactory? {
        get { self[FeatureFactoryKey.self] }
        set { self[FeatureFactoryKey.self] = newValue }
    }
}
