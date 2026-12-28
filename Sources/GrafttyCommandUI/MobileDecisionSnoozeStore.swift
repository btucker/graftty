import Foundation
import GrafttyProtocol
import Observation

/// Persists snoozed mobile Home decisions until their deadline or until a
/// newer question occurrence arrives for the same worktree (IOS-13.48).
@MainActor @Observable
public final class MobileDecisionSnoozeStore {
    public enum Duration: String, CaseIterable, Sendable {
        case oneHour
        case laterToday

        public var label: String {
            switch self {
            case .oneHour: return "Snooze 1 hour"
            case .laterToday: return "Later today"
            }
        }

        public var interval: TimeInterval {
            switch self {
            case .oneHour: return 3600
            case .laterToday: return 4 * 3600
            }
        }
    }

    private struct Entry: Codable, Equatable {
        let until: Date
        let occurrence: SidebarAttentionOccurrence?
    }

    public nonisolated static let defaultStorageKey = "graftty.mobile.home.snoozedDecisions"

    private let defaults: UserDefaults
    private let storageKey: String
    private var entries: [String: Entry] = [:]
    /// Monotonic counter so SwiftUI views observing the store refresh immediately.
    public private(set) var version = 0

    public init(defaults: UserDefaults = .standard, storageKey: String = defaultStorageKey, now: Date = .now) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.entries = Self.load(from: defaults, key: storageKey)
        pruneExpired(now: now)
    }

    public func snooze(_ context: SidebarWorktreeContext, duration: Duration, now: Date = .now) {
        let key = Self.key(for: context)
        entries[key] = Entry(until: now.addingTimeInterval(duration.interval), occurrence: context.questionOccurrence)
        pruneExpiredLocked(now: now)
        persist()
    }

    public func isSnoozed(_ context: SidebarWorktreeContext, now: Date = .now) -> Bool {
        let key = Self.key(for: context)
        guard let entry = entries[key] else { return false }
        guard now < entry.until else { return false }
        // A newer question occurrence immediately breaks an older snooze.
        guard let current = context.questionOccurrence else { return entry.occurrence == nil }
        return entry.occurrence?.matches(timestamp: current.timestamp, text: current.text, source: current.source) == true
    }

    public func pruneExpired(now: Date = .now) {
        let before = entries.count
        pruneExpiredLocked(now: now)
        if entries.count != before { persist() }
    }

    private func pruneExpiredLocked(now: Date) {
        entries = entries.filter { now < $0.value.until }
    }

    private func persist() {
        version &+= 1
        if entries.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private static func load(from defaults: UserDefaults, key: String) -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func key(for context: SidebarWorktreeContext) -> String {
        MergedWorktreeList.identity(context.worktree)
    }
}
