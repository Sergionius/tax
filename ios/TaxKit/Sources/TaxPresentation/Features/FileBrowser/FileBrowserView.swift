import SwiftUI
import TaxDomain

private struct RemoteFileRoute: Hashable {
    let workspaceID: String
    let path: String
    let isDirectory: Bool
}

public struct FileBrowserView: View {
    @State private var model: FileBrowserModel
    @Environment(\.featureFactory) private var factory
    @State private var search = ""

    public init(model: FileBrowserModel) { _model = State(initialValue: model) }

    private var entries: [RemoteFileEntry] {
        search.isEmpty ? model.entries : model.searchResults
    }

    private var screenTitle: String {
        model.path.isEmpty ? "Files" : URL(fileURLWithPath: model.path).lastPathComponent
    }

    public var body: some View {
        List(entries) { entry in
            NavigationLink(value: RemoteFileRoute(workspaceID: model.workspaceID, path: entry.path, isDirectory: entry.isDirectory)) {
                FileEntryCard(entry: entry, showsPath: !search.isEmpty)
            }
            .buttonStyle(WorkspaceCardButtonStyle())
            .workspaceCardListRow()
        }
        .listStyle(.plain)
        .overlay {
            if model.isLoading || model.isSearching {
                WorkspaceLoadingState(text: "Loading…")
            } else if entries.isEmpty {
                WorkspaceEmptyState(
                    title: search.isEmpty ? "Empty folder" : "No matching files",
                    icon: search.isEmpty ? "folder" : "magnifyingglass"
                )
            }
        }
        .workspaceScreenTheme()
        .workspaceScreenBackground()
        .navigationTitle(screenTitle)
        .navigationBarTitleDisplayMode(.inline)
        .workspacePrincipalTitle(screenTitle)
        .navigationDestination(for: RemoteFileRoute.self) { route in
            if route.isDirectory {
                factory.map { FileBrowserView(model: $0.makeFileBrowserModel(route.workspaceID, route.path)) }
            } else {
                factory.map { FileEditorView(model: $0.makeFileEditorModel(route.workspaceID, route.path)) }
            }
        }
        .searchable(text: $search, prompt: "Search filenames")
        .task(id: search) {
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            await model.search(search)
        }
        .task(id: factory?.connectionModel.onlineID) {
            if factory?.connectionModel.onlineID != nil { await model.load() }
        }
        .refreshable { await model.load() }
        .alert("Files", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.clearError() } })) {
            Button("OK") { model.clearError() }
        } message: { Text(model.error ?? "") }
    }
}

/// File or folder card: existing standard icons in the accent palette,
/// name and path in JetBrains Mono. Technical-directory icons are dimmed,
/// but the directories themselves stay visible, unspecial-cased and accessible.
private struct FileEntryCard: View {
    let entry: RemoteFileEntry
    let showsPath: Bool

    /// Technical directories: dot-prefixed and listed service folders.
    /// Affects only the icon styling — not visibility, ordering or accessibility.
    private var isTechnicalDirectory: Bool {
        guard entry.isDirectory else { return false }
        let technicalNames = ["__pycache__", "node_modules", "venv", "config", "configs"]
        return entry.name.hasPrefix(".") || technicalNames.contains(entry.name.lowercased())
    }

    private var iconColor: Color {
        if entry.isDirectory {
            return isTechnicalDirectory ? WorkspaceTheme.textDim : WorkspaceTheme.accent
        }
        return WorkspaceTheme.accentDim
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.isDirectory ? "folder.fill" : icon(for: entry.path))
                .font(.workspaceUI(.title3))
                .foregroundStyle(iconColor)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.workspaceMono(.body, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .lineLimit(1)
                if showsPath {
                    Text(entry.path)
                        .font(.workspaceMono(.caption2))
                        .foregroundStyle(WorkspaceTheme.textDim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func icon(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "md", "markdown": "doc.richtext"
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic": "photo"
        case "swift", "py", "js", "ts", "json", "yaml", "yml": "chevron.left.forwardslash.chevron.right"
        default: "doc"
        }
    }
}
