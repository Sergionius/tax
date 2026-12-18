import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class NavigationModel {
    public private(set) var path: [RemoteNavigationRoute] = []
    public private(set) var pendingDestination: RemoteDeepLink?
    public private(set) var error: String?
    private let repository: any WorkspaceRepository
    private var hostID: String
    private var destinationID = UUID()

    public init(hostID: String, repository: any WorkspaceRepository) {
        self.hostID = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.repository = repository
    }

    public func set(_ route: [RemoteNavigationRoute]) {
        destinationID = UUID()
        pendingDestination = nil
        error = nil
        path = route
    }

    public func applyHost(_ hostID: String) {
        self.hostID = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        returnToRoot()
    }

    public func returnToRoot() { set([]) }
    public func clearError() { error = nil }

    public func open(_ destination: RemoteDeepLink) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        destinationID = id
        pendingDestination = destination
        error = nil
        defer { if id == destinationID { pendingDestination = nil } }
        guard destination.hostID == hostID else {
            error = "This notification targets Mac \(destination.hostID), but \(hostID) is configured."
            return
        }
        guard let workspaceID = destination.workspaceID else {
            returnToRoot()
            return
        }
        do {
            let workspaces = try await repository.workspaces()
            guard id == destinationID, !Task.isCancelled else { return }
            guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else {
                error = "The linked workspace is no longer open on the Mac."
                return
            }
            path = [.workspace(workspace)]
            guard let terminalID = destination.terminalID else { return }
            let terminals = try await repository.terminals(workspaceID: workspaceID)
            guard id == destinationID, !Task.isCancelled else { return }
            guard let terminal = terminals.first(where: { $0.id == terminalID && $0.workspaceID == workspaceID }) else {
                error = "The linked terminal is no longer available."
                return
            }
            path.append(.terminal(terminal))
        } catch {
            guard id == destinationID, !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.localizedDescription
        }
    }
}
