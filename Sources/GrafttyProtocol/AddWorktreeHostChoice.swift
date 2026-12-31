import Foundation

/// A destination offered by Add Worktree.
public struct AddWorktreeHostChoice: Identifiable, Sendable, Equatable {
    public let id: String
    public let host: String
    public let path: String?
    public let availability: HostAvailability
    private let checkoutID: String?
    /// The paired host to prepare when this choice has no checkout.
    public private(set) var setupHost: RemoteDeviceID?
    public var label: String

    public init(id: String, host: String, path: String?, availability: HostAvailability, owner: RemoteDeviceID? = nil) {
        self.id = id; self.host = host; self.path = path; self.availability = availability
        checkoutID = owner.flatMap { id in path.map { Self.checkoutID(id, $0) } }
        self.label = host
    }

    /// Identifies the checkout even before a sidebar snapshot supplies its project member ID.
    public static func checkoutID(_ host: RemoteDeviceID, _ path: String) -> String { "checkout:" + host.value + ":" + path }

    public static func setupID(_ id: RemoteDeviceID) -> String { "setup:" + id.value }

    public init(setupHost id: RemoteDeviceID, host: String, availability: HostAvailability) {
        self.init(id: Self.setupID(id), host: host, path: nil, availability: availability)
        setupHost = id
        label = "\(host) · Set Up Project…"
    }

    /// A setup choice explicitly connects to a paired host, even if it has no cached rows.
    public var isSelectable: Bool { setupHost != nil || availability != .offline }

    public static func missing<Route>(_ routes: [Route], choice: KeyPath<Route, Self>, existing: Set<RemoteDeviceID>) -> [Route] {
        var seen = existing
        return routes.filter { route in
            guard let host = route[keyPath: choice].setupHost else { return false }
            return seen.insert(host).inserted
        }
    }

    public static func showsRow(_ choices: [AddWorktreeHostChoice]) -> Bool {
        choices.count > 1 || choices.first?.setupHost != nil
    }

    public static func labeled(_ choices: [AddWorktreeHostChoice]) -> [AddWorktreeHostChoice] {
        let counts = Dictionary(choices.map { ($0.host, 1) }, uniquingKeysWith: +)
        return choices.map { choice in
            var result = choice
            if (counts[choice.host] ?? 0) > 1, let path = choice.path { result.label = "\(choice.host) · \(path)" }
            return result
        }
    }

    /// `wakesOnOpen` is true only when every selectable host needs reconnection, because
    /// opening the sheet needs a host to load branches from.
    public static func defaultChoice(_ choices: [AddWorktreeHostChoice], lastUsedID: String?)
        -> (choice: AddWorktreeHostChoice, wakesOnOpen: Bool)? {
        let selectable = choices.filter { $0.isSelectable && $0.setupHost == nil }
        let lastUsed = lastUsedID.flatMap { id in selectable.first { $0.id == id || $0.checkoutID == id } }
        guard let preferred = lastUsed ?? selectable.first else { return nil }
        if preferred.availability == .reachable { return (preferred, false) }
        if let awake = selectable.first(where: { $0.availability == .reachable }) { return (awake, false) }
        return (preferred, true)
    }

    /// The checkout whose configuration is copied when the user has not picked a source.
    /// Only runners report `supportsRunnerClaudeProfile`. A Mac also accepts configuration,
    /// but it has its own, and the copy can take minutes, so there the user must ask for it.
    public static func defaultConfigurationSource(_ sources: [AddWorktreeHostChoice],
                                                  for destination: RemoteRepositoryInfo) -> AddWorktreeHostChoice? {
        guard destination.supportsRunnerClaudeProfile == true, sources.count == 1, let source = sources.first, source.availability == .reachable else { return nil }
        return source
    }
}
