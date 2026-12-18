import Foundation
import TaxDomain
import Testing

@testable import TaxInfrastructure

@Suite("Remote terminal repository")
struct TerminalRepositoryTests {
  @Test func rejectsInvalidViewportBeforeSending() async {
    let session = RemoteSession()
    let repository = RemoteTerminalRepository(session: session)
    do {
      try await repository.activate(
        terminalID: "terminal", viewport: TerminalViewport(columns: 0, rows: 24))
      Issue.record("Expected invalid viewport to be rejected")
    } catch {
      #expect(
        error as? RemoteError
          == .invalidResponse("Terminal viewport is outside the supported range"))
    }
  }

  @Test func observationCanBeStoppedLocally() async throws {
    let repository = RemoteTerminalRepository(session: RemoteSession())
    let stream = await repository.events()
    await repository.stopObserving()
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == nil)
  }

  @Test func sendsRequireAnActiveSubscription() async {
    let repository = RemoteTerminalRepository(session: RemoteSession())
    do {
      try await repository.sendInput(terminalID: "terminal", data: Data("x".utf8))
      Issue.record("Expected input without a stream to fail")
    } catch { #expect(error as? RemoteError == .notConnected) }
  }
}
