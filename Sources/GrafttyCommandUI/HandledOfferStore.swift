import Foundation

/// Keeps the offers this device already dealt with across launches.
public struct HandledOfferStore {
    private static let key = "handledRemoteOpenOffers"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func load() -> Set<UUID> {
        Set((defaults.stringArray(forKey: Self.key) ?? []).compactMap(UUID.init(uuidString:)))
    }

    public func save(_ handled: Set<UUID>) {
        guard handled != load() else { return }
        defaults.set(handled.map(\.uuidString), forKey: Self.key)
    }
}
