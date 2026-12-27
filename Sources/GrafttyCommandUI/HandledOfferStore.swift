import Foundation

/// Keeps the offers this device already dealt with across launches.
public struct HandledOfferStore {
    private static let key = "handledRemoteOpenOffers"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func load() -> [UUID: Date] {
        let saved = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        return Dictionary(uniqueKeysWithValues: saved.compactMap { id, seen in
            UUID(uuidString: id).map { ($0, Date(timeIntervalSince1970: seen)) }
        })
    }

    public func save(_ handled: [UUID: Date]) {
        guard handled != load() else { return }
        defaults.set(Dictionary(uniqueKeysWithValues: handled.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) }), forKey: Self.key)
    }
}
