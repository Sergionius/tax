import UIKit
import XCTest
import SwiftTerm
import TaxDomain
@testable import TaxTerminal

final class TerminalTouchTests: XCTestCase {
    @MainActor
    func testScrollAndSelectionInMouseTrackingMode() {
        let pipeline = TerminalRenderPipeline()
        let coordinator = SwiftTermTerminalView.Coordinator(pipeline: pipeline)
        let view = ScrollFirstTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600),
                                           font: .monospacedSystemFont(ofSize: 13, weight: .regular), options: .default)
        view.terminalDelegate = coordinator
        view.allowMouseReporting = false
        defer { view.updateUiClosed() }
        var input = Data()
        pipeline.onInput = { input.append($0) }
        let row = view.getOptimalFrameSize().height / CGFloat(view.getTerminal().rows)
        view.feed(text: "\u{1b}[?1002h\u{1b}[?1006h")
        XCTAssertEqual(view.sendScroll(delta: row / 2, at: .zero), row / 2)
        XCTAssertTrue(input.isEmpty)
        _ = view.sendScroll(delta: row, at: .zero)
        _ = view.sendScroll(delta: -row, at: .zero)
        XCTAssertEqual(input, Data("\u{1b}[<64;1;1M\u{1b}[<65;1;1M".utf8))
        view.feed(text: "\u{1b}[?1002l")
        input.removeAll()
        _ = view.sendScroll(delta: row, at: .zero)
        XCTAssertTrue(input.isEmpty)
        view.setSelectionRange(start: .init(col: 1, row: 1), end: .init(col: 5, row: 1))
        XCTAssertTrue(view.touchesSelectionHandle(at: CGPoint(x: 10, y: row)))
        XCTAssertFalse(view.touchesSelectionHandle(at: CGPoint(x: 200, y: row)))
    }
}
