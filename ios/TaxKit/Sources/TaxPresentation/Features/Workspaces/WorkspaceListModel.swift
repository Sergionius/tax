import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class WorkspaceListModel {
    public private(set) var workspaces: [RemoteWorkspace] = []
    public var isLoading: Bool { request.isLoading }
    public var error: String? { request.error }
    private let request = LatestLoad<[RemoteWorkspace]>()
    private let repository: any WorkspaceRepository

    public init(repository: any WorkspaceRepository) { self.repository = repository }

    func clearError() { request.clearError() }

    func reset() {
        request.cancel()
        workspaces = []
    }

    func loadWhenOnline(_ onlineID: UUID?) async {
        guard onlineID != nil else {
            request.cancel()
            return
        }
        await load()
    }

    public func load() async {
        await request.run { [repository] in
            try await repository.workspaces()
        } apply: { workspaces = $0 }
    }
}
