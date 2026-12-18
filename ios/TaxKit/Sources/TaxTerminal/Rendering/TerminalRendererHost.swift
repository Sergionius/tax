import SwiftUI

/// Mounts the SwiftTerm-backed renderer for a pipeline.
package struct TerminalRendererHost: View {
    let pipeline: TerminalRenderPipeline

    package init(pipeline: TerminalRenderPipeline) {
        self.pipeline = pipeline
    }

    package var body: some View {
        SwiftTermTerminalView(pipeline: pipeline)
    }
}
