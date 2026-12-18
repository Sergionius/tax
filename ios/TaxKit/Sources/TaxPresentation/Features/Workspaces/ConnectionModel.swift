import Foundation
import Observation
import TaxDomain

@MainActor
@Observable
public final class ConnectionModel {
    public private(set) var state: RemoteConnectionState = .macOffline
    /// A fast reconnect can coalesce into one SwiftUI update. The new ID still
    /// restarts screen tasks even when both rendered states are online.
    public private(set) var onlineID: UUID?
    private let session: any RemoteSessionManaging

    public init(session: any RemoteSessionManaging) { self.session = session }

    public func observe() async {
        for await phase in await session.phases() {
            guard !Task.isCancelled else { return }
            onlineID = phase == .online ? UUID() : nil
            state = switch phase {
            case .online: .online
            case .connecting: .connecting
            case .reconnecting: .reconnecting
            case .incompatible: .incompatible
            case .offline, .suspended: .macOffline
            }
        }
    }
}
