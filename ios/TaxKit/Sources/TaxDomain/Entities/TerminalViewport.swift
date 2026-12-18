import Foundation

/// Measured terminal dimensions. Shared between the renderer and the network
/// session, so it lives in Domain as a plain `Sendable` value type and carries
/// no UI or transport knowledge.
public struct TerminalViewport: Equatable, Sendable {
    public let columns: Int
    public let rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }
}
