import Foundation

/// Reports that a terminal's deferred push notifications have been read.
public protocol TaskReadReporting: Sendable {
    func reportRead(hostID: String, terminalID: String) async throws
}
