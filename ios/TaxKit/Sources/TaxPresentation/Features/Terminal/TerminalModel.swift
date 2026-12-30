import Foundation
import Observation
import TaxDomain
import TaxTerminal

@MainActor
@Observable
public final class TerminalModel {
    public let terminalID: String
    package let pipeline: TerminalRenderPipeline
    public private(set) var error: String?
    public private(set) var snapshotReady = false
    private(set) var viewport: TerminalViewport?
    private let repository: any TerminalRepository
    private let hostID: String
    private let taskReadReporter: (any TaskReadReporting)?
    private var subscription: UUID?
    @ObservationIgnored private var readGeneration: UInt64 = 0
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var sendTail: Task<Void, Never>?

    public convenience init(
        terminalID: String,
        repository: any TerminalRepository,
        hostID: String = "",
        taskReadReporter: (any TaskReadReporting)? = nil
    ) {
        self.init(
            terminalID: terminalID,
            repository: repository,
            hostID: hostID,
            taskReadReporter: taskReadReporter,
            pipeline: TerminalRenderPipeline()
        )
    }

    package init(
        terminalID: String,
        repository: any TerminalRepository,
        hostID: String = "",
        taskReadReporter: (any TaskReadReporting)? = nil,
        pipeline: TerminalRenderPipeline
    ) {
        self.terminalID = terminalID
        self.repository = repository
        self.hostID = hostID
        self.taskReadReporter = taskReadReporter
        self.pipeline = pipeline
        pipeline.onInput = { [weak self] data in self?.enqueue(.input(data)) }
        pipeline.onViewportReady = { [weak self] viewport in self?.viewport = viewport }
        pipeline.onViewportChanged = { [weak self] viewport in
            self?.viewport = viewport
            self?.enqueue(.resize(viewport))
        }
        pipeline.onSnapshotApplied = { [weak self] in
            guard let self, subscription != nil else { return }
            snapshotReady = true
        }
    }

    /// SwiftUI cancels this task when the screen, online epoch or retry changes.
    /// A superseded task must not stop the next subscription on the shared session.
    func run(onlineID: UUID?, retry: Bool) async {
        guard !Task.isCancelled else { return }
        guard onlineID != nil, let viewport else {
            invalidate()
            return
        }
        await activate(viewport: viewport, retry: retry)
    }

    /// Run in the screen's task. Each subscription, including retry, owns its stream.
    public func activate(viewport: TerminalViewport, retry: Bool = false) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        subscription = id
        defer {
            if Task.isCancelled, subscription == id { invalidate() }
        }
        error = nil
        snapshotReady = false
        do {
            if retry {
                try await repository.resubscribe(terminalID: terminalID, viewport: viewport)
            } else {
                try await repository.activate(terminalID: terminalID, viewport: viewport)
            }
            guard subscription == id, !Task.isCancelled else { return }
            let events = await repository.events()
            guard subscription == id, !Task.isCancelled else { return }
            for try await event in events {
                guard subscription == id, !Task.isCancelled else { return }
                switch event {
                case .snapshot(let data):
                    snapshotReady = false
                    error = nil
                    render(data, reset: true)
                case .output(let data): render(data, reset: false)
                case .failed(let message): error = message
                }
            }
        } catch {
            guard subscription == id, !Task.isCancelled, !(error is CancellationError) else { return }
            if self.error == nil { self.error = error.localizedDescription }
        }
    }

    public func stop() async {
        guard subscription != nil else { return }
        invalidate()
        await repository.stopObserving()
    }

    public func reportReadIfVisible(isVisible: Bool, isActive: Bool) async {
        readGeneration &+= 1
        let generation = readGeneration
        guard isVisible, isActive, snapshotReady, !Task.isCancelled,
              let taskReadReporter, !hostID.isEmpty else { return }
        do {
            try await taskReadReporter.reportRead(hostID: hostID, terminalID: terminalID)
        } catch is CancellationError {
            return
        } catch {
            // Read reporting is best effort and must not affect terminal viewing.
        }
        guard !Task.isCancelled, generation == readGeneration else { return }
    }

    public func markNotVisible() {
        readGeneration &+= 1
    }

    private func invalidate() {
        subscription = nil
        snapshotReady = false
        sendTail?.cancel()
        sendTail = nil
    }

    private func render(_ data: Data, reset: Bool) {
        sequence &+= 1
        pipeline.enqueue(.init(sequence: sequence, resetsTerminal: reset, data: data))
    }

    private enum Outgoing { case input(Data), resize(TerminalViewport) }

    // Both callbacks enter synchronously on MainActor, before any task can reorder them.
    private func enqueue(_ operation: Outgoing) {
        guard let id = subscription else { return }
        let previous = sendTail
        sendTail = Task { [weak self, repository, terminalID] in
            await previous?.value
            guard self?.subscription == id, !Task.isCancelled else { return }
            do {
                switch operation {
                case .input(let data): try await repository.sendInput(terminalID: terminalID, data: data)
                case .resize(let viewport): try await repository.resize(terminalID: terminalID, viewport: viewport)
                }
            } catch {
                guard self?.subscription == id, !Task.isCancelled, !(error is CancellationError) else { return }
                self?.error = error.localizedDescription
            }
        }
    }
}
