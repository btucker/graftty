import Foundation

/// Set of recipient classes for a single matrix row, encoded as bit flags so
/// each row's value is one of 0–7 (any combination of root / worktree / others).
public struct RecipientSet: OptionSet, Codable, Equatable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// The repo's main worktree.
    public static let root           = RecipientSet(rawValue: 1 << 0)
    /// The worktree the event is *about*.
    public static let worktree       = RecipientSet(rawValue: 1 << 1)
    /// All other worktrees in the same repo.
    public static let otherWorktrees = RecipientSet(rawValue: 1 << 2)
}

/// @spec TEAM-1.14
/// When TeamEventRoutingPreferences initializes with defaults or decodes legacy JSON missing newer keys, the application shall default autoTrackFailed, worktreeAskPending, worktreeBlockerChanged, and agentLifecycle to empty recipients with quiet delivery mode, default PR routing rows to wake delivery mode, and treat explicit default delivery-mode entries as equal to omitted entries.
///
/// User-configurable team event routing matrix for the routable team
/// events (TEAM-1.8, TEAM-1.14). Each field is a `RecipientSet` controlling
/// which recipient classes the corresponding event type fans out to, paired
/// with an additive `deliveryModes` map for Wake vs. Quiet delivery.
///
/// **Codable / RawRepresentable interaction:** this type adopts both protocols
/// (Codable for JSON, RawRepresentable<String> for `@AppStorage`). When the
/// same type adopts both, Swift's *synthesized* Codable encodes via
/// `rawValue` — and `rawValue` itself calls `JSONEncoder().encode(self)`, so
/// the synthesized form recurses infinitely until the stack overflows
/// (manifests as SIGBUS in `swift test`'s helper). To break the cycle, this
/// type provides **explicit** field-by-field Codable conformance via
/// `CodingKeys` + `init(from:)` + `encode(to:)`. JSON encoding never
/// round-trips through `rawValue`.
public struct TeamEventRoutingPreferences: Sendable {
    public var prStateChanged: RecipientSet
    public var prMerged: RecipientSet
    public var ciConclusionChanged: RecipientSet
    public var mergabilityChanged: RecipientSet
    public var autoTrackFailed: RecipientSet
    public var worktreeAskPending: RecipientSet
    public var worktreeBlockerChanged: RecipientSet
    public var agentLifecycle: RecipientSet
    /// Explicit per-event delivery overrides keyed by `RoutableEvent.rawValue`.
    /// Omitted keys resolve to `RoutableEvent.defaultDeliveryMode`.
    public var deliveryModes: [String: TeamInboxDeliveryMode]

    public init(
        prStateChanged: RecipientSet = .worktree,
        prMerged: RecipientSet = .root,
        ciConclusionChanged: RecipientSet = .worktree,
        mergabilityChanged: RecipientSet = .worktree,
        autoTrackFailed: RecipientSet = [],
        worktreeAskPending: RecipientSet = [],
        worktreeBlockerChanged: RecipientSet = [],
        agentLifecycle: RecipientSet = [],
        deliveryModes: [String: TeamInboxDeliveryMode] = [:]
    ) {
        self.prStateChanged = prStateChanged
        self.prMerged = prMerged
        self.ciConclusionChanged = ciConclusionChanged
        self.mergabilityChanged = mergabilityChanged
        self.autoTrackFailed = autoTrackFailed
        self.worktreeAskPending = worktreeAskPending
        self.worktreeBlockerChanged = worktreeBlockerChanged
        self.agentLifecycle = agentLifecycle
        self.deliveryModes = deliveryModes
    }

    public func deliveryMode(for event: RoutableEvent) -> TeamInboxDeliveryMode {
        deliveryModes[event.rawValue] ?? event.defaultDeliveryMode
    }

    public mutating func setDeliveryMode(_ mode: TeamInboxDeliveryMode, for event: RoutableEvent) {
        if mode == event.defaultDeliveryMode {
            deliveryModes.removeValue(forKey: event.rawValue)
        } else {
            deliveryModes[event.rawValue] = mode
        }
    }

    private func normalizedDeliveryModes() -> [String: TeamInboxDeliveryMode] {
        var normalized = deliveryModes
        for event in RoutableEvent.allCases {
            if normalized[event.rawValue] == event.defaultDeliveryMode {
                normalized.removeValue(forKey: event.rawValue)
            }
        }
        return normalized
    }
}

extension TeamEventRoutingPreferences: Equatable {
    public static func == (lhs: TeamEventRoutingPreferences, rhs: TeamEventRoutingPreferences) -> Bool {
        lhs.prStateChanged == rhs.prStateChanged
            && lhs.prMerged == rhs.prMerged
            && lhs.ciConclusionChanged == rhs.ciConclusionChanged
            && lhs.mergabilityChanged == rhs.mergabilityChanged
            && lhs.autoTrackFailed == rhs.autoTrackFailed
            && lhs.worktreeAskPending == rhs.worktreeAskPending
            && lhs.worktreeBlockerChanged == rhs.worktreeBlockerChanged
            && lhs.agentLifecycle == rhs.agentLifecycle
            && lhs.normalizedDeliveryModes() == rhs.normalizedDeliveryModes()
    }
}

// MARK: - Codable (explicit, to avoid RawRepresentable recursion — see type doc)

extension TeamEventRoutingPreferences: Codable {
    private enum CodingKeys: String, CodingKey {
        case prStateChanged
        case prMerged
        case ciConclusionChanged
        case mergabilityChanged
        case autoTrackFailed
        case worktreeAskPending
        case worktreeBlockerChanged
        case agentLifecycle
        case deliveryModes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawDeliveryModes = try c.decodeIfPresent([String: String].self, forKey: .deliveryModes) ?? [:]
        self.init(
            prStateChanged:         try c.decodeIfPresent(RecipientSet.self, forKey: .prStateChanged)         ?? .worktree,
            prMerged:               try c.decodeIfPresent(RecipientSet.self, forKey: .prMerged)               ?? .root,
            ciConclusionChanged:    try c.decodeIfPresent(RecipientSet.self, forKey: .ciConclusionChanged)    ?? .worktree,
            mergabilityChanged:     try c.decodeIfPresent(RecipientSet.self, forKey: .mergabilityChanged)     ?? .worktree,
            autoTrackFailed:        try c.decodeIfPresent(RecipientSet.self, forKey: .autoTrackFailed)        ?? [],
            worktreeAskPending:     try c.decodeIfPresent(RecipientSet.self, forKey: .worktreeAskPending)     ?? [],
            worktreeBlockerChanged: try c.decodeIfPresent(RecipientSet.self, forKey: .worktreeBlockerChanged) ?? [],
            agentLifecycle:         try c.decodeIfPresent(RecipientSet.self, forKey: .agentLifecycle)         ?? [],
            deliveryModes:          rawDeliveryModes.compactMapValues(TeamInboxDeliveryMode.init(rawValue:))
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(prStateChanged,         forKey: .prStateChanged)
        try c.encode(prMerged,               forKey: .prMerged)
        try c.encode(ciConclusionChanged,    forKey: .ciConclusionChanged)
        try c.encode(mergabilityChanged,     forKey: .mergabilityChanged)
        try c.encode(autoTrackFailed,        forKey: .autoTrackFailed)
        try c.encode(worktreeAskPending,     forKey: .worktreeAskPending)
        try c.encode(worktreeBlockerChanged, forKey: .worktreeBlockerChanged)
        try c.encode(agentLifecycle,         forKey: .agentLifecycle)
        let normalized = normalizedDeliveryModes()
        if !normalized.isEmpty {
            try c.encode(normalized, forKey: .deliveryModes)
        }
    }
}

// MARK: - @AppStorage adapter

/// `@AppStorage` accepts `RawRepresentable` whose raw type is `String`, `Int`,
/// etc. This adapter wraps the JSON encoding so the struct can be persisted
/// directly: `@AppStorage("teamEventRoutingPreferences") var prefs = TeamEventRoutingPreferences()`.
extension TeamEventRoutingPreferences: RawRepresentable {
    public init?(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(TeamEventRoutingPreferences.self, from: data)
        else { return nil }
        self = decoded
    }

    public var rawValue: String {
        guard let data = try? JSONEncoder().encode(self),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}
