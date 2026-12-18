import SwiftUI
import TaxDomain
import UIKit

public struct FileEditorView: View {
    @State private var model: FileEditorModel
    public init(model: FileEditorModel) { _model = State(initialValue: model) }
    private var fileName: String { URL(fileURLWithPath: model.path).lastPathComponent }

    public var body: some View {
        Group {
            if let document = model.document {
                if document.kind == "image" { RemoteImageView(document: document) }
                else { RemoteTextEditorView(model: model) }
            } else if !model.isLoading {
                Button("Retry") { Task { await model.load() } }
            } else {
                WorkspaceLoadingState(text: "Loading…", fillsScreen: true)
            }
        }
        .workspaceScreenTheme()
        .workspaceScreenBackground()
        .navigationTitle(fileName)
        .navigationBarTitleDisplayMode(.inline)
        .workspacePrincipalTitle(fileName)
        .task { if model.document == nil { await model.load() } }
        .alert("File", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.clearError() } })) {
            Button("OK") { model.clearError() }
        } message: { Text(model.error ?? "") }
    }
}

private struct RemoteImageView: View {
    let document: RemoteFileDocument

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            if let image = UIImage(data: document.data) {
                Image(uiImage: image).resizable().scaledToFit().padding()
            } else {
                WorkspaceEmptyState(title: "Unsupported image", icon: "photo.badge.exclamationmark")
            }
        }
        .workspaceScreenBackground()
    }
}

private struct RemoteTextEditorView: View {
    let model: FileEditorModel
    @Environment(\.dismiss) private var dismiss
    private var text: String { document?.text ?? "" }
    @State private var showMarkdown = false
    @State private var showDiscard = false

    private var document: RemoteFileDocument? { model.document }

    private var isMarkdown: Bool {
        guard let path = document?.path.lowercased() else { return false }
        return path.hasSuffix(".md") || path.hasSuffix(".markdown")
    }

    var body: some View {
        Group {
            if showMarkdown {
                ScrollView {
                    Text(markdown: text)
                        .font(.workspaceUI(.body))
                        .foregroundStyle(WorkspaceTheme.textHi)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(WorkspaceTheme.cardPadding)
                }
            } else {
                TextEditor(text: Binding(get: { text }, set: { model.edit(text: $0) }))
                    .workspaceEditorChrome()
                    .padding(.horizontal, 14)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
        }
        .navigationBarBackButtonHidden(document?.isModified == true)
        .toolbar {
            if document?.isModified == true {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showDiscard = true
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.workspaceUI(.body, weight: .medium))
                            .foregroundStyle(WorkspaceTheme.accentLight)
                    }
                    .accessibilityLabel("Back")
                }
            }
            if isMarkdown {
                ToolbarItem {
                    Button { showMarkdown.toggle() } label: {
                        Text(showMarkdown ? "Edit" : "Preview")
                            .font(.workspaceUI(.body, weight: .medium))
                            .foregroundStyle(WorkspaceTheme.accentLight)
                    }
                }
            }
            ToolbarItem {
                Button {
                    Swift.Task { await model.save() }
                } label: {
                    Text("Save")
                        .font(.workspaceUI(.body, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.accentLight)
                }
                .disabled(document?.isModified != true || model.isSaving || model.isLoading)
            }
        }
        .alert("File changed on the Mac", isPresented: Binding(get: { model.hasConflict }, set: { if !$0 { model.dismissConflict() } })) {
            Button("Reload", role: .destructive) {
                Swift.Task { await model.load() }
            }
            Button("Overwrite") { Swift.Task { await model.save(force: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Reload to keep the Mac version, or explicitly overwrite it with this edit.") }
        .confirmationDialog("Discard unsaved changes?", isPresented: $showDiscard) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
    }
}

private extension Text {
    /// Renders Markdown with native SwiftUI styled to the theme palette: body text
    /// inherits Space Grotesk and `text-hi`, links use the light accent, and monospace
    /// fragments (inline code and code blocks) use JetBrains Mono on the `surface-2` color.
    init(markdown source: String) {
        guard var attributed = try? AttributedString(markdown: source) else {
            self.init(verbatim: source)
            return
        }
        // Collect ranges first, then apply styles — mutation during iteration is invalid.
        var codeRanges: [Range<AttributedString.Index>] = []
        for (intent, range) in attributed.runs[\.inlinePresentationIntent] {
            guard let intent, intent.contains(.code) else { continue }
            codeRanges.append(range)
        }
        for (intent, range) in attributed.runs[\.presentationIntent] {
            guard let intent,
                  intent.components.contains(where: { if case .codeBlock = $0.kind { return true } else { return false } })
            else { continue }
            codeRanges.append(range)
        }
        var linkRanges: [Range<AttributedString.Index>] = []
        for (link, range) in attributed.runs[\.link] {
            guard link != nil else { continue }
            linkRanges.append(range)
        }
        for range in codeRanges {
            attributed[range].swiftUI.font = .workspaceMono(.body)
            attributed[range].swiftUI.foregroundColor = WorkspaceTheme.accentLight
            attributed[range].swiftUI.backgroundColor = WorkspaceTheme.surface2
        }
        for range in linkRanges {
            attributed[range].swiftUI.foregroundColor = WorkspaceTheme.accentLight
        }
        self.init(attributed)
    }
}
