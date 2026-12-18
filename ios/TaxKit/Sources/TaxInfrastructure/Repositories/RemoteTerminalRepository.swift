import Foundation
import TaxDomain

/// Terminal operations share the session's single stream subscription and
/// ordered binary-send lane; this adapter never opens another connection.
public struct RemoteTerminalRepository: TerminalRepository {
  private let session: RemoteSession

  public init(session: RemoteSession) { self.session = session }

  public func activate(terminalID: String, viewport: TerminalViewport) async throws {
    try await session.activateTerminal(terminalID: terminalID, viewport: viewport)
  }

  public func events() async -> AsyncThrowingStream<TerminalEvent, any Error> {
    await session.terminalEvents()
  }

  public func sendInput(terminalID: String, data: Data) async throws {
    try await session.sendTerminalInput(terminalID: terminalID, data: data)
  }

  public func resize(terminalID: String, viewport: TerminalViewport) async throws {
    try await session.resizeTerminal(terminalID: terminalID, viewport: viewport)
  }

  public func resubscribe(terminalID: String, viewport: TerminalViewport) async throws {
    try await session.resubscribeTerminal(terminalID: terminalID, viewport: viewport)
  }

  public func stopObserving() async {
    await session.stopTerminalObservation()
  }
}
