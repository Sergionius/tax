import SwiftUI

public struct ContentView: View {
    public init() {}
    public var body: some View { WorkspaceListEntryView().preferredColorScheme(.dark) }
}

@MainActor private struct WorkspaceListEntryView: View {
    @Environment(\.featureFactory) private var factory
    @Environment(SettingsModel.self) private var settings
    var body: some View {
        if let factory { WorkspaceListView(model: factory.makeWorkspaceListModel(), navigation: factory.makeNavigationModel(), settings: settings, connection: factory.connectionModel) }
        else { ContentUnavailableView("Application dependencies unavailable", systemImage: "exclamationmark.triangle") }
    }
}
