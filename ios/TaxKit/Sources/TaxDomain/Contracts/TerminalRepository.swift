import Foundation

/// Terminal interaction over the shared remote session. A repository owns at
/// most one active observation; replacing it ends the previous stream.
public protocol TerminalRepository: Sendable {
  func activate(terminalID: String, viewport: TerminalViewport) async throws
  func events() async -> AsyncThrowingStream<TerminalEvent, any Error>
  func sendInput(terminalID: String, data: Data) async throws
  func resize(terminalID: String, viewport: TerminalViewport) async throws
  func resubscribe(terminalID: String, viewport: TerminalViewport) async throws
  func stopObserving() async
}
