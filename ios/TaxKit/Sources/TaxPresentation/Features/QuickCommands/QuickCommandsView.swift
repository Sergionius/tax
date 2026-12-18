import SwiftUI
import TaxDomain

struct QuickCommandsView: View {
    let model: QuickCommandsModel
    let onLaunch: (RemoteTerminal) -> Void

    var body: some View {
        let commands = model.commands
        if commands.isEmpty && model.isLoading {
            WorkspaceLoadingState(text: "Loading Quick Commands…")
        } else {
            if let message = model.error {
                quickCommandMessageRow(message) {
                    Swift.Task { await model.load() }
                }
            }
            if !commands.isEmpty {
                ForEach(commands) { command in
                    QuickCommandRow(
                        command: command,
                        isRunning: model.runningCommandID == command.id,
                        isBusy: model.isRunning
                    ) {
                        Swift.Task { if let terminal = await model.run(command) { onLaunch(terminal) } }
                    }
                }
            } else if model.error == nil {
                quickCommandEmptyRow
            }
            if let runError = model.runError {
                quickCommandMessageRow(runError, retry: nil)
            }
        }
    }

    private var quickCommandEmptyRow: some View {
        VStack(spacing: 8) {
            Image(systemName: "bolt")
                .font(.workspaceUI(.title2))
                .foregroundStyle(WorkspaceTheme.textDim)
            Text("No Quick Commands saved in Orca")
                .font(.workspaceUI(.subheadline))
                .foregroundStyle(WorkspaceTheme.textLo)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .workspaceCardListRow()
        .accessibilityElement(children: .combine)
    }

    /// Shows the host/Runtime message in full; it is never truncated and never
    /// falls back to typing into a terminal.
    private func quickCommandMessageRow(_ message: String, retry: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.workspaceUI(.subheadline))
                    .foregroundStyle(WorkspaceTheme.accentLight)
                Text(message)
                    .font(.workspaceUI(.footnote))
                    .foregroundStyle(WorkspaceTheme.textLo)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let retry {
                Button("Retry", action: retry)
                    .font(.workspaceUI(.subheadline, weight: .medium))
                    .foregroundStyle(WorkspaceTheme.accentLight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .workspaceCardListRow()
    }

}

private struct QuickCommandRow: View {
    let command: RemoteQuickCommand
    let isRunning: Bool
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: command.isAgentPrompt ? "sparkles" : "terminal")
                    .font(.workspaceUI(.title3))
                    .foregroundStyle(WorkspaceTheme.accent)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(command.label)
                        .font(.workspaceUI(.body, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.textHi)
                        .lineLimit(2)
                    Text(command.kindSummary)
                        .font(.workspaceUI(.caption, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.textLo)
                }
                Spacer()
                if isRunning { ProgressView().controlSize(.small) }
            }
        }
        .buttonStyle(WorkspaceCardButtonStyle())
        .workspaceCardListRow()
        .disabled(isBusy)
        .accessibilityLabel(command.label)
        .accessibilityHint(command.kindSummary)
    }
}
