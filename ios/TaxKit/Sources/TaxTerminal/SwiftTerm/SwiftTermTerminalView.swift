import SwiftUI
import SwiftTerm
import TaxDomain
import UIKit

/// SwiftTerm's default mouse pan sends a held left button. Pi interprets
/// that as select-and-copy. A finger drag should scroll the TUI instead.
final class ScrollFirstTerminalView: SwiftTerm.TerminalView {
    private var wheelPan: UIPanGestureRecognizer?

    override func mouseModeChanged(source: SwiftTerm.Terminal) {
        // Replace, rather than supplement, SwiftTerm's drag recognizer.
        if source.mouseMode == .off {
            wheelPan?.isEnabled = false
            return
        }
        if wheelPan == nil {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(scrollApplication(_:)))
            wheelPan = pan
            super.addGestureRecognizer(pan)
            panGestureRecognizer.require(toFail: pan)
        }
        wheelPan?.isEnabled = true
    }

    override func addGestureRecognizer(_ gestureRecognizer: UIGestureRecognizer) {
        super.addGestureRecognizer(gestureRecognizer)
        if let pan = gestureRecognizer as? UIPanGestureRecognizer,
           pan !== panGestureRecognizer, hasActiveSelection {
            pan.require(toFail: panGestureRecognizer)
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer,
           pan === panGestureRecognizer || pan === wheelPan {
            let location = pan.location(in: self)
            let delta = pan.translation(in: self)
            if touchesSelectionHandle(at: CGPoint(x: location.x - delta.x, y: location.y - delta.y)) {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func touchesSelectionHandle(at point: CGPoint) -> Bool {
        guard hasActiveSelection, let selection else { return false }
        let grid = getOptimalFrameSize().size
        let width = grid.width / CGFloat(getTerminal().cols)
        let height = grid.height / CGFloat(getTerminal().rows)
        func near(_ position: SwiftTerm.Position) -> Bool {
            let centerX = CGFloat(position.col) * width
            let centerY = (CGFloat(position.row) + 0.5) * height
            return abs(point.x - centerX) <= 3 * width && abs(point.y - centerY) <= 1.5 * height
        }
        return near(selection.start) || near(selection.end)
    }

    @objc private func scrollApplication(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .began || pan.state == .changed else { return }
        let location = pan.location(in: self)
        let point = CGPoint(x: location.x - bounds.minX, y: location.y - bounds.minY)
        let remainder = sendScroll(delta: pan.translation(in: self).y, at: point)
        pan.setTranslation(CGPoint(x: 0, y: remainder), in: self)
    }

    func sendScroll(delta: CGFloat, at point: CGPoint) -> CGFloat {
        let terminal = getTerminal()
        guard terminal.mouseMode != .off else { return 0 }
        let grid = getOptimalFrameSize().size
        let width = grid.width / CGFloat(terminal.cols)
        let height = grid.height / CGFloat(terminal.rows)
        guard width > 0, height > 0 else { return 0 }
        let lines = Int(delta / height)
        guard lines != 0 else { return delta }
        let flags = terminal.encodeButton(button: lines > 0 ? 4 : 5, release: false, shift: false, meta: false, control: false)
        let x = min(max(0, point.x), grid.width - 1)
        let y = min(max(0, point.y), grid.height - 1)
        for _ in 0..<min(abs(lines), terminal.rows) {
            terminal.sendEvent(buttonFlags: flags, x: Int(x / width), y: Int(y / height), pixelX: Int(x), pixelY: Int(y))
        }
        return delta.truncatingRemainder(dividingBy: height)
    }
}

struct SwiftTermTerminalView: UIViewRepresentable {
    let pipeline: TerminalRenderPipeline

    func makeCoordinator() -> Coordinator {
        Coordinator(pipeline: pipeline)
    }

    func makeUIView(context: Context) -> SwiftTerm.TerminalView {
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        var options = TerminalOptions.default
        options.scrollback = 5000
        let view = ScrollFirstTerminalView(frame: .zero, font: font, options: options)
        // Keep double tap, long press and copy local, even during TUI redraws.
        view.allowMouseReporting = false
        view.isOpaque = false
        view.backgroundColor = .clear
        view.nativeBackgroundColor = UIColor(red: 16 / 255, green: 17 / 255, blue: 20 / 255, alpha: 1)
        view.nativeForegroundColor = .white
        view.keyboardDismissMode = .interactive
        view.alwaysBounceVertical = true
        view.showsVerticalScrollIndicator = true
        view.isUserInteractionEnabled = true
        view.terminalDelegate = context.coordinator
        context.coordinator.terminalView = view
        pipeline.rendererDidMount()
        pipeline.surface = context.coordinator
        return view
    }

    func updateUIView(_ uiView: SwiftTerm.TerminalView, context: Context) {}

    static func dismantleUIView(_ uiView: SwiftTerm.TerminalView, coordinator: Coordinator) {
        uiView.terminalDelegate = nil
        coordinator.terminalView = nil
        coordinator.pipeline?.surface = nil
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate, TerminalRendererSurface {
        weak var pipeline: TerminalRenderPipeline?
        weak var terminalView: SwiftTerm.TerminalView?

        init(pipeline: TerminalRenderPipeline) {
            self.pipeline = pipeline
        }

        func apply(update: TerminalRenderUpdate, completion: (@MainActor () -> Void)?) {
            guard let terminalView = terminalView else {
                completion?()
                return
            }
            let terminal = terminalView.getTerminal()
            if update.resetsTerminal {
                terminalView.clearSelection()
                terminal.resetToInitialState()
                terminal.clearScrollback()
            }
            terminalView.feed(byteArray: Array(update.data)[...])
            completion?()
        }

        func requestFocus() {
            _ = terminalView?.becomeFirstResponder()
        }

        func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
            pipeline?.rendererDidReceiveInput(Data(data))
        }

        func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
            guard newCols > 0, newRows > 0 else { return }
            let viewport = TerminalViewport(columns: newCols, rows: newRows)
            pipeline?.rendererDidBecomeReady(viewport: viewport)
        }

        func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
        func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
        func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}
        func bell(source: SwiftTerm.TerminalView) {}
        func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {}
        func clipboardRead(source: SwiftTerm.TerminalView) -> Data? { nil }
        func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
    }
}
