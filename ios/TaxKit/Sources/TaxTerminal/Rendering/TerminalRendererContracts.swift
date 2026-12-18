import Foundation
import TaxDomain

/// A terminal surface the pipeline feeds render updates into. Implemented by
/// the SwiftTerm coordinator inside this module; no network types cross it.
@MainActor
protocol TerminalRendererSurface: AnyObject {
    func apply(update: TerminalRenderUpdate, completion: (@MainActor () -> Void)?)
    func requestFocus()
}

/// Renderer callbacks reported back to the pipeline on the main actor.
@MainActor
protocol TerminalRendererDelegate: AnyObject {
    func rendererDidBecomeReady(viewport: TerminalViewport)
    func rendererViewportDidChange(_ viewport: TerminalViewport)
    func rendererDidReceiveInput(_ data: Data)
    func rendererDidCompleteSnapshot()
}

/// One ordered terminal render update. Snapshot updates reset the terminal;
/// output updates append bytes after the applied snapshot.
package struct TerminalRenderUpdate: Equatable, Sendable {
    package let sequence: UInt64
    package let generation: UInt64?
    package let resetsTerminal: Bool
    package let data: Data

    package init(sequence: UInt64, generation: UInt64? = nil, resetsTerminal: Bool, data: Data) {
        self.sequence = sequence
        self.generation = generation
        self.resetsTerminal = resetsTerminal
        self.data = data
    }

    package static let empty = TerminalRenderUpdate(sequence: 0, resetsTerminal: true, data: Data())
}
