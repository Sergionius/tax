import Foundation
import Testing
import TaxDomain
@testable import TaxTerminal
@testable import TaxPresentation

@MainActor
struct TerminalModelTests {
    private let viewport = TerminalViewport(columns: 80, rows: 24)

    @Test func snapshotAndEveryOutputReachTheSurfaceWithoutSwiftUIUpdates() async {
        let repository = FeatureTerminalRepository()
        let model = TerminalModel(terminalID: "term", repository: repository)
        let surface = RecordingSurface()
        model.pipeline.surface = surface
        model.pipeline.rendererDidBecomeReady(viewport: viewport)
        await model.activate(viewport: viewport)
        #expect(model.error == "stream closed")
        await model.activate(viewport: viewport, retry: true)
        #expect(model.snapshotReady)
        #expect(model.error == nil)
        #expect(surface.updates.map(\.sequence) == [1, 2, 3])
        #expect(surface.updates.map(\.resetsTerminal) == [true, false, false])
        #expect(surface.updates.map(\.data) == [Data([1]), Data([2]), Data([3])])
        await model.stop()
        #expect(!model.snapshotReady)
        let stopped = await repository.stopped
        #expect(stopped)
    }

    @Test func screenWaitsForMeasurementAndUsesCurrentSizeOnRetryAndReconnect() async {
        let repository = FeatureTerminalRepository()
        let model = TerminalModel(terminalID: "term", repository: repository)
        let surface = RecordingSurface()
        model.pipeline.surface = surface
        await model.run(onlineID: UUID(), retry: false)
        #expect(await repository.sizes.isEmpty)
        let measured = TerminalViewport(columns: 48, rows: 34)
        model.pipeline.rendererDidBecomeReady(viewport: measured)
        await model.run(onlineID: UUID(), retry: false)
        await model.run(onlineID: UUID(), retry: true)
        #expect(model.snapshotReady)
        await model.run(onlineID: nil, retry: false)
        #expect(!model.snapshotReady)
        model.pipeline.onViewportChanged?(viewport)
        await model.run(onlineID: UUID(), retry: false)
        #expect(await repository.sizes == [measured, measured, viewport])
        #expect(model.snapshotReady)
    }

    @Test func readIsReportedOnlyForVisibleActiveReadyTerminal() async {
        let repository = FeatureTerminalRepository()
        let reporter = RecordingTaskReadReporter()
        let model = TerminalModel(
            terminalID: "term",
            repository: repository,
            hostID: "mac-main",
            taskReadReporter: reporter
        )
        model.pipeline.surface = RecordingSurface()
        model.pipeline.rendererDidBecomeReady(viewport: viewport)
        await model.activate(viewport: viewport, retry: true)

        await model.reportReadIfVisible(isVisible: false, isActive: true)
        await model.reportReadIfVisible(isVisible: true, isActive: false)
        #expect(await reporter.calls.isEmpty)

        await model.reportReadIfVisible(isVisible: true, isActive: true)
        #expect(await reporter.calls.count == 1)
        #expect(await reporter.calls.first?.0 == "mac-main")
        #expect(await reporter.calls.first?.1 == "term")
        await model.stop()
    }

    @Test func readReportingCancellationDoesNotSurviveVisibilityChange() async {
        let repository = FeatureTerminalRepository()
        let reporter = BlockingTaskReadReporter()
        let model = TerminalModel(
            terminalID: "term",
            repository: repository,
            hostID: "mac-main",
            taskReadReporter: reporter
        )
        model.pipeline.surface = RecordingSurface()
        model.pipeline.rendererDidBecomeReady(viewport: viewport)
        await model.activate(viewport: viewport, retry: true)

        let task = Task { await model.reportReadIfVisible(isVisible: true, isActive: true) }
        await reporter.started()
        model.markNotVisible()
        task.cancel()
        await task.value
        #expect(await reporter.completed == false)
        await model.stop()
    }

    @Test func inputAndResizePreserveCallbackOrder() async {
        let repository = FeatureTerminalRepository()
        let model = TerminalModel(terminalID: "term", repository: repository)
        await model.activate(viewport: viewport, retry: true)
        model.pipeline.onInput?(Data([4]))
        model.pipeline.onViewportChanged?(viewport)
        model.pipeline.onInput?(Data([5]))
        var values: [Int] = []
        for await value in repository.sent.prefix(3) { values.append(value) }
        #expect(values == [4, 80, 5])
        await model.stop()
    }
}

@MainActor
private final class RecordingSurface: TerminalRendererSurface {
    var updates: [TerminalRenderUpdate] = []
    func apply(update: TerminalRenderUpdate, completion: (@MainActor () -> Void)?) {
        updates.append(update)
        completion?()
    }
    func requestFocus() {}
}

private actor RecordingTaskReadReporter: TaskReadReporting {
    private(set) var calls: [(String, String)] = []

    func reportRead(hostID: String, terminalID: String) async throws {
        calls.append((hostID, terminalID))
    }
}

private actor BlockingTaskReadReporter: TaskReadReporting {
    private(set) var completed = false
    private(set) var didStart = false

    func reportRead(hostID: String, terminalID: String) async throws {
        didStart = true
        do {
            try await Task.sleep(for: .seconds(10))
            completed = true
        } catch {
            throw CancellationError()
        }
    }

    func started() async {
        while !didStart { await Task.yield() }
    }
}

private actor FeatureTerminalRepository: TerminalRepository {
    private var retried = false
    private(set) var stopped = false
    let sent: AsyncStream<Int>
    private let sender: AsyncStream<Int>.Continuation
    init() { (sent, sender) = AsyncStream<Int>.makeStream() }
    private(set) var sizes: [TerminalViewport] = []
    func activate(terminalID: String, viewport: TerminalViewport) async throws { sizes.append(viewport) }
    func events() async -> AsyncThrowingStream<TerminalEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<TerminalEvent, any Error>.makeStream()
        if retried {
            continuation.yield(.snapshot(Data([1])))
            continuation.yield(.output(Data([2])))
            continuation.yield(.output(Data([3])))
        } else {
            continuation.yield(.failed("stream closed"))
        }
        continuation.finish()
        return stream
    }
    func sendInput(terminalID: String, data: Data) async throws { sender.yield(Int(data[0])) }
    func resize(terminalID: String, viewport: TerminalViewport) async throws { sender.yield(viewport.columns) }
    func resubscribe(terminalID: String, viewport: TerminalViewport) async throws { retried = true; sizes.append(viewport) }
    func stopObserving() async { stopped = true; sender.finish() }
}
