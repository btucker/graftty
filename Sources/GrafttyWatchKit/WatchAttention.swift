import Foundation

/// A small wire model shared by the iPhone relay and the watch. It deliberately
/// has no dependency on Ghostty, WebRTC, SSH, or host pairing credentials.
public struct WatchAttentionCard: Codable, Sendable, Equatable, Identifiable {
    /// Optional for older senders. Colors are packed sRGB, independent of the Watch theme.
    public struct Artwork: Codable, Sendable, Equatable {
        public var glyph: String?
        public var primary: UInt32?
        public var accent: UInt32?
        public var png: Data?
        public var projectColor: UInt32?
        public var projectInitials: String?

        public init(glyph: String?, primary: UInt32?, accent: UInt32?, png: Data? = nil,
                    projectColor: UInt32? = nil, projectInitials: String? = nil) {
            self.glyph = glyph
            self.primary = primary
            self.accent = accent
            self.png = png
            self.projectColor = projectColor
            self.projectInitials = projectInitials
        }
    }

    public var artwork: Artwork?

    public struct Option: Codable, Sendable, Equatable {
        public var label: String
        public var cost: String?
        public var suggested: Bool
        public init(label: String, cost: String? = nil, suggested: Bool = false) {
            self.label = label; self.cost = cost; self.suggested = suggested
        }
    }

    public struct Target: Codable, Sendable, Equatable {
        public var paneID: String
        /// The host's exact occurrence, encoded by the phone, never rebuilt by the watch.
        public var occurrence: Data
        public init(paneID: String, occurrence: Data) {
            self.paneID = paneID; self.occurrence = occurrence
        }
    }

    public var hostID: UUID
    public var worktreeID: String
    public var project: String
    /// Absent on older companions that sent only the project display name.
    public var projectID: String?
    public var worktree: String
    public var host: String
    public var title: String
    public var question: String
    public var context: String?
    public var options: [Option]
    public var target: Target?
    public var timestamp: Date?
    public var resourceID: String?
    public var terminal: WatchTerminalTarget?
    public var isNotice: Bool?
    public var id: String { resourceID ?? hostID.uuidString + ":" + worktreeID }
    public var questionID: String {
        let pane = target?.paneID ?? ""
        return "\(id.utf8.count):\(id)\(pane.utf8.count):\(pane):" + (target?.occurrence.base64EncodedString() ?? "") + ":" + question
    }

    public init(hostID: UUID, worktreeID: String, project: String, worktree: String, host: String,
                title: String, question: String, context: String?, options: [Option], target: Target?, timestamp: Date?, resourceID: String? = nil) {
        self.hostID = hostID; self.worktreeID = worktreeID; self.project = project
        self.worktree = worktree; self.host = host; self.title = title; self.question = question
        self.context = context; self.options = options; self.target = target; self.timestamp = timestamp
        self.resourceID = resourceID
    }
}

public struct WatchAttentionSnapshot: Codable, Sendable, Equatable {
    public var cards: [WatchAttentionCard]
    public var updatedAt: Date
    public var isEnabled: Bool
    public var unavailableHosts: [String]
    public var omittedCount: Int
    /// Optional for snapshots saved by an earlier phone companion.
    public var terminals: [WatchTerminalTarget]?
    public var omittedTerminalCount: Int?
    /// Non-secret IDs allow the phone to withdraw a grant even if the Mac is offline.
    public var directGrants: [String: UUID]?

    public init(cards: [WatchAttentionCard] = [], updatedAt: Date = .distantPast, isEnabled: Bool = true,
                unavailableHosts: [String] = [], omittedCount: Int = 0, terminals: [WatchTerminalTarget] = [], omittedTerminalCount: Int = 0) {
        self.cards = cards; self.updatedAt = updatedAt; self.isEnabled = isEnabled
        self.unavailableHosts = unavailableHosts; self.omittedCount = omittedCount
        self.terminals = terminals; self.omittedTerminalCount = omittedTerminalCount
    }

    /// A policy withdrawal can arrive after a newer direct read. Keep the
    /// fresh rows from other Macs without retaining the forgotten host.
    public func applyingPolicy(after previous: Self?, to inbox: Self) -> Self {
        guard updatedAt < inbox.updatedAt else { return self }
        if !isEnabled {
            var disabled = self
            disabled.updatedAt = inbox.updatedAt
            return disabled
        }
        let removed = Set((previous?.directGrants ?? [:]).keys).subtracting((directGrants ?? [:]).keys)
        guard !removed.isEmpty else { return self }
        var filtered = inbox
        filtered.cards.removeAll { removed.contains($0.hostID.uuidString) }
        filtered.terminals?.removeAll { removed.contains($0.hostID.uuidString) }
        filtered.directGrants = directGrants
        return filtered
    }

    /// @spec WATCH-1.10
    /// When only pane titles or the update time change, the iPhone shall not push a new watch snapshot, so animated agent titles cannot repeatedly wake Apple Watch.
    public func needsPush(after previous: WatchAttentionSnapshot) -> Bool {
        pushIdentity != previous.pushIdentity
    }

    /// WCSession retains the last context across launches. A missing context
    /// (including on a newly paired watch) still needs its initial snapshot.
    public func needsPush(over context: Data?) -> Bool {
        guard let context, let previous = try? JSONDecoder().decode(Self.self, from: context) else { return true }
        // The phone keeps the full feed. Compare what actually fits when the
        // previous transfer dropped items to stay within the byte budget.
        if previous.omittedCount > omittedCount || (previous.omittedTerminalCount ?? 0) > (omittedTerminalCount ?? 0)
            || cards.contains(where: { $0.artwork != nil }),
           let bytes = try? encodedForTransfer(),
           let bounded = try? JSONDecoder().decode(Self.self, from: bytes) {
            return bounded.needsPush(after: previous)
        }
        return needsPush(after: previous)
    }

    private var pushIdentity: Self {
        func untitled(_ target: WatchTerminalTarget) -> WatchTerminalTarget {
            var target = target
            target.title = ""
            return target
        }
        var copy = self
        copy.updatedAt = .distantPast
        copy.terminals = terminals?.map(untitled)
        for index in copy.cards.indices { copy.cards[index].terminal = copy.cards[index].terminal.map(untitled) }
        return copy
    }

    /// Leave headroom beneath WatchConnectivity's message/context limit.
    /// Keep the newest cards and explicitly report anything left on the phone.
    public func encodedForTransfer(maximumBytes: Int = 48_000) throws -> Data {
        let encoder = JSONEncoder()
        let full = try encoder.encode(self)
        if full.count <= maximumBytes { return full }

        // Reserve space for every request and terminal before adding decoration.
        // Leave the existing omission algorithm in charge when even bare cards overflow.
        var copy = self
        if cards.contains(where: { $0.artwork != nil }) {
            for index in cards.indices { copy.cards[index].artwork = nil }
            let bare = try copy.encodedForTransfer(maximumBytes: maximumBytes)
            copy = try JSONDecoder().decode(Self.self, from: bare)
            var remaining = maximumBytes - bare.count
            let artwork = Dictionary(cards.compactMap { card in card.artwork.map { (card.id, $0) } },
                                     uniquingKeysWith: { first, _ in first })
            // JSON object field cost includes the comma, quoted key and colon.
            for i in copy.cards.indices {
                guard var art = artwork[copy.cards[i].id] else { continue }
                art.png = nil
                let cost = try encoder.encode(art).count + #","artwork":"#.utf8.count
                if cost <= remaining {
                    copy.cards[i].artwork = art
                    remaining -= cost
                }
            }
            for i in copy.cards.indices where copy.cards[i].artwork != nil {
                guard let png = artwork[copy.cards[i].id]?.png else { continue }
                let cost = try encoder.encode(png).count + #","png":"#.utf8.count
                if cost <= remaining {
                    copy.cards[i].artwork?.png = png
                    remaining -= cost
                }
            }
            return try encoder.encode(copy)
        }
        copy.cards = []
        copy.omittedCount += cards.count
        if let terminals {
            copy.terminals = []
            copy.omittedTerminalCount = (omittedTerminalCount ?? 0) + terminals.count
        }
        // Start with all omissions counted so their final decimal widths fit.
        // Encoding each item once avoids repeatedly serializing a large inbox.
        let overhead = try encoder.encode(copy).count
        guard overhead <= maximumBytes else { throw CocoaError(.coderInvalidValue) }
        var remaining = maximumBytes - overhead
        func fitting<T: Encodable>(_ items: [T]) throws -> [T] {
            var kept: [T] = []
            for item in items {
                let size = try encoder.encode(item).count + (kept.isEmpty ? 0 : 1)
                if size <= remaining {
                    kept.append(item)
                    remaining -= size
                }
            }
            return kept
        }
        copy.cards = try fitting(cards)
        copy.omittedCount -= copy.cards.count
        if let terminals {
            let kept = try fitting(terminals)
            copy.terminals = kept
            copy.omittedTerminalCount = (omittedTerminalCount ?? 0) + terminals.count - kept.count
        }
        return try encoder.encode(copy)
    }
}

public enum WatchRequest: Codable, Sendable, Equatable {
    public enum TransferError: LocalizedError {
        case tooLarge
        public var errorDescription: String? { "This reply is too long for Apple Watch. Shorten it and try again." }
    }
    public static let maximumBytes = 60_000

    /// Match AttentionAnswerDelivery.maxLength before the Mac can truncate.
    public static func validateAnswer(_ text: String) throws {
        guard text.utf8.count <= 8_000, text.count <= 2_000 else { throw TransferError.tooLarge }
    }

    public func encodedForTransfer() throws -> Data {
        if case .answer(_, _, let text) = self { try Self.validateAnswer(text) }
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maximumBytes else { throw TransferError.tooLarge }
        return data
    }
    case refresh
    case terminal(WatchTerminalTarget)
    case answer(id: UUID, card: WatchAttentionCard, text: String)
}

public enum WatchResponse: Codable, Sendable, Equatable {
    case snapshot(WatchAttentionSnapshot)
    case terminal(WatchTerminalFrame)
    case answered
    case failure(String)
}

public enum WatchCompanionSettings {
    public static let enabledKey = "watchCompanionEnabled"
    public static let snapshotKey = "watchAttentionSnapshot"
}
