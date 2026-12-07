import Foundation

/// @spec CONTEXT-113
/// When the user leaves a worktree after a counted visit and does not return within two minutes, the application shall record where the user left on that device.
public final class WorktreeDepartureStore {
    /// A visit shorter than this, with no action, is passing through.
    public static let countedVisit: TimeInterval = 10
    /// A return within this keeps the earlier departure.
    public static let pendingCommit: TimeInterval = 120
    private static let prefix = "graftty.worktreeDeparture."

    /// The store the app's views and selection share.
    @MainActor public static let shared = WorktreeDepartureStore(defaults: .standard, now: { Date() })

    private let defaults: UserDefaults
    private let now: () -> Date
    private var visits: [String: (start: Date, acted: Bool)] = [:]

    public init(defaults: UserDefaults, now: @escaping () -> Date) {
        self.defaults = defaults; self.now = now
    }

    /// Identifies a worktree by the host that owns it and its path on that host.
    public static func key(host: String, worktreePath: String) -> String { host + "\u{0}" + worktreePath }

    public func arrived(at key: String) {
        settle(key)
        var record = self.record(key)
        let resumesCountedVisit = record.pendingAt != nil
        if resumesCountedVisit {
            // Back within two minutes: the earlier departure stands, and the counted visit resumes.
            record.pendingAt = nil
            store(record, for: key)
        }
        if visits[key] == nil { visits[key] = (now(), resumesCountedVisit) }
    }

    /// An action counts the visit at once; outside a visit it begins a counted one.
    public func acted(in key: String) {
        if visits[key] == nil { arrived(at: key) }
        visits[key]?.acted = true
    }

    public func left(_ key: String) {
        settle(key)
        guard let visit = visits.removeValue(forKey: key) else { return }
        let at = now()
        guard visit.acted || at.timeIntervalSince(visit.start) >= Self.countedVisit else { return }
        var record = self.record(key)
        record.pendingAt = at.timeIntervalSinceReferenceDate
        store(record, for: key)
    }

    /// Where the user last left this worktree, once the departure has committed. A pure read, safe in a view body.
    public func leftAt(_ key: String) -> Date? {
        committed(record(key)).map(Date.init(timeIntervalSinceReferenceDate:))
    }

    private struct Record { var leftAt: Double?; var pendingAt: Double? }

    private func isAged(_ pendingAt: Double) -> Bool {
        now().timeIntervalSinceReferenceDate - pendingAt >= Self.pendingCommit
    }

    /// The committed departure, counting a pending one that has aged past two minutes.
    private func committed(_ record: Record) -> Double? {
        if let pendingAt = record.pendingAt, isAged(pendingAt) { return pendingAt }
        return record.leftAt
    }

    private func settle(_ key: String) {
        var record = self.record(key)
        guard let pendingAt = record.pendingAt, isAged(pendingAt) else { return }
        record.leftAt = pendingAt
        record.pendingAt = nil
        store(record, for: key)
    }

    /// Property lists cannot hold the key's NUL separator, so the defaults name encodes it.
    private func defaultsKey(_ key: String) -> String { Self.prefix + Data(key.utf8).base64EncodedString() }

    private func record(_ key: String) -> Record {
        let stored = defaults.dictionary(forKey: defaultsKey(key))
        return Record(leftAt: stored?["leftAt"] as? Double, pendingAt: stored?["pendingAt"] as? Double)
    }

    private func store(_ record: Record, for key: String) {
        var stored: [String: Double] = [:]
        stored["leftAt"] = record.leftAt
        stored["pendingAt"] = record.pendingAt
        if stored.isEmpty { defaults.removeObject(forKey: defaultsKey(key)) } else { defaults.set(stored, forKey: defaultsKey(key)) }
    }
}
