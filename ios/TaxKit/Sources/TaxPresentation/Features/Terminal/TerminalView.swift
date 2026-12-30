import SwiftUI
import TaxDomain
import TaxTerminal

public struct TerminalView: View {
    let terminal: RemoteTerminal
    @Environment(\.featureFactory) private var factory
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: TerminalModel
    @State private var retry = 0
    @State private var didRequestScreenshotKeyboard = false
    @State private var isVisible = false
    private let isScreenshotMode: Bool

    private struct Activation: Equatable {
        let onlineID: UUID?
        let measured: Bool
        let retry: Int
    }

    private struct ReadTrigger: Equatable {
        let visible: Bool
        let active: Bool
        let snapshotReady: Bool
    }

    public init(terminal: RemoteTerminal, model: TerminalModel, isScreenshotMode: Bool = false) {
        self.terminal = terminal
        self.isScreenshotMode = isScreenshotMode
        _model = State(initialValue: model)
    }

    public var body: some View {
        let connection = factory?.connectionModel
        let activation = Activation(onlineID: connection?.onlineID, measured: model.viewport != nil, retry: retry)
        let background = Color(red: 0.06, green: 0.067, blue: 0.08)
        TerminalRendererHost(pipeline: model.pipeline)
            .background(background)
            .overlay {
                if let message = model.error, activation.onlineID != nil {
                    VStack(spacing: 12) {
                        Text(message).multilineTextAlignment(.center)
                        Button("Retry") { retry += 1 }
                    }
                    .foregroundStyle(.white).padding(16)
                    .background(.black.opacity(0.85), in: .rect(cornerRadius: 12)).padding(20)
                } else if !model.snapshotReady {
                    ProgressView("Loading terminal…").tint(.white).foregroundStyle(.white).padding(14)
                        .background(.black.opacity(0.72), in: .rect(cornerRadius: 12))
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle(terminal.title).navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(background, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ConnectionStatus(state: connection?.state ?? .macOffline,
                                     terminalReconnectInProgress: connection?.state == .reconnecting)
                }
            }
            .task(id: activation) {
                await model.run(onlineID: activation.onlineID, retry: activation.retry > 0)
            }
            .onAppear { isVisible = true }
            .onDisappear {
                isVisible = false
                model.markNotVisible()
            }
            .task(id: ReadTrigger(
                visible: isVisible,
                active: scenePhase == .active,
                snapshotReady: model.snapshotReady
            )) {
                guard !isScreenshotMode else { return }
                await model.reportReadIfVisible(
                    isVisible: isVisible,
                    isActive: scenePhase == .active
                )
            }
            .task(id: model.snapshotReady) {
                guard model.snapshotReady, isScreenshotMode, !didRequestScreenshotKeyboard else { return }
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                didRequestScreenshotKeyboard = true
                model.pipeline.requestFocus()
            }
    }
}
