import Foundation

/// Transport-independent terminal updates delivered in stream order.
public enum TerminalEvent: Sendable, Equatable {
  case snapshot(Data)
  case output(Data)
  case failed(String)
}
