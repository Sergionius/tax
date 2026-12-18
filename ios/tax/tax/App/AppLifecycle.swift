import TaxDomain

/// The session synchronously books transitions before suspending; no follow-up
/// start after an awaited disconnect can race a newer background transition.
@MainActor
final class AppLifecycle {
    private let session: any RemoteSessionManaging
    private var activeConfiguration: RemoteConfiguration?
    private var suspended = false

    init(session: any RemoteSessionManaging) { self.session = session }

    func start(configuration: RemoteConfiguration?) async {
        guard !Task.isCancelled else { return }
        guard let configuration else {
            if activeConfiguration != nil { await stop() }
            return
        }
        if configuration == activeConfiguration {
            guard suspended else { return }
            suspended = false
            await session.resume()
        } else {
            activeConfiguration = configuration
            suspended = false
            await session.connect(configuration: configuration)
        }
    }

    func suspend() async {
        guard activeConfiguration != nil, !suspended else { return }
        suspended = true
        await session.suspend()
    }

    func stop() async {
        activeConfiguration = nil
        suspended = false
        await session.disconnect()
    }
}
