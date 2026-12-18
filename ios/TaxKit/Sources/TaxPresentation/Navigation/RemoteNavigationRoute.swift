import TaxDomain

public enum RemoteNavigationRoute: Hashable, Sendable {
    case workspace(RemoteWorkspace)
    case terminal(RemoteTerminal)
}
