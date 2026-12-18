import Foundation

/// User preference for which notifications reach the device.
public enum PushMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case all
    case taxOnly = "tax"
    case off

    public var id: Self { self }
    public var title: String {
        switch self {
        case .all: "All"
        case .taxOnly: "Tax only"
        case .off: "Off"
        }
    }
}
