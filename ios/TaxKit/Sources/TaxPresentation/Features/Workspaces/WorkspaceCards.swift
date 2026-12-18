import SwiftUI
import TaxDomain

/// Workspace card in the list: project name on top, with the branch,
/// path, terminal count and current agent status below.
/// Active state differs only in styling.
struct WorkspaceListCard: View {
    let workspace: RemoteWorkspace

    /// The card title is the project name; displayName is the fallback.
    private var cardTitle: String {
        workspace.projectName.isEmpty ? workspace.displayName : workspace.projectName
    }

    private var branchName: String {
        workspace.branch.replacingOccurrences(of: "refs/heads/", with: "")
    }

    private var symbolColor: Color {
        workspace.isVisuallyActive ? WorkspaceTheme.accent : WorkspaceTheme.accentDim
    }

    var body: some View {
        HStack(spacing: 12) {
            WorkspaceActiveBar(isActive: workspace.isVisuallyActive)
            VStack(alignment: .leading, spacing: 7) {
                Text(cardTitle)
                    .font(.workspaceUI(.headline, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .lineLimit(1)
                if !branchName.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.workspaceUI(.caption2, weight: .medium))
                            .foregroundStyle(symbolColor)
                        Text(branchName)
                            .font(.workspaceMono(.caption))
                            .foregroundStyle(WorkspaceTheme.textLo)
                            .lineLimit(1)
                    }
                }
                Text(workspace.path)
                    .font(.workspaceMono(.caption2))
                    .foregroundStyle(WorkspaceTheme.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "terminal")
                            .font(.workspaceUI(.caption2, weight: .medium))
                            .foregroundStyle(symbolColor)
                        Text("\(workspace.terminalCount) terminals")
                            .font(.workspaceMono(.caption2, weight: .medium))
                            .foregroundStyle(WorkspaceTheme.textLo)
                    }
                    WorkspaceBadge(text: workspace.agentState, icon: "brain", isActive: workspace.isVisuallyActive)
                }
            }
        }
    }
}

/// Themed connection indicator for the workspace list.
/// The terminal keeps using `ConnectionStatus` — its appearance is unchanged.
struct WorkspaceConnectionIndicator: View {
    let state: RemoteConnectionState

    private var title: String {
        switch state {
        case .connecting: "Connecting to Mac"
        case .online: "Mac online"
        case .macOffline: "Mac offline"
        case .orcaOffline: "Orca offline"
        case .incompatible: "Orca incompatible"
        case .reconnecting: "Reconnecting to Mac"
        }
    }

    private var color: Color {
        switch state {
        case .online: .green
        case .connecting, .reconnecting: .orange
        case .macOffline, .orcaOffline, .incompatible: .red
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if state == .connecting || state == .reconnecting {
                ProgressView()
                    .controlSize(.mini)
                    .tint(color)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
            }
            Text(title)
                .font(.workspaceUI(.caption, weight: .medium))
                .foregroundStyle(WorkspaceTheme.textLo)
                .lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Mac connection: \(title)")
    }
}

extension RemoteWorkspace {
    /// Dimmed styling applies only to the "inactive" status.
    /// In any other case the card is regular, with a bright bar and badge.
    var isVisuallyActive: Bool {
        agentState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "inactive"
    }
}

struct ConnectionStatus: View {
    let state: RemoteConnectionState
    var terminalReconnectInProgress = false

    private var title: String {
        if terminalReconnectInProgress { return "Terminal reconnecting" }
        return switch state {
        case .connecting: "Connecting to Mac"
        case .online: "Mac online"
        case .macOffline: "Mac offline"
        case .orcaOffline: "Orca offline"
        case .incompatible: "Orca incompatible"
        case .reconnecting: "Reconnecting to Mac"
        }
    }

    private var color: Color {
        if terminalReconnectInProgress { return .orange }
        return switch state {
        case .online: .green
        case .connecting, .reconnecting: .orange
        case .macOffline, .orcaOffline, .incompatible: .red
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if terminalReconnectInProgress || state == .connecting || state == .reconnecting {
                ProgressView()
                    .controlSize(.mini)
                    .tint(color)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
            }
            Text(title)
                .font(.caption.weight(.medium))
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Mac connection: \(title)")
    }
}
