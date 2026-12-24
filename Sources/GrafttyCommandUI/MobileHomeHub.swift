import Foundation
import GrafttyProtocol

/// Speed filter pills at the top of the mobile Home hub (IOS-13.47).
public enum MobileHomeSpeedFilter: String, CaseIterable, Hashable, Sendable {
    case all
    case quick
    case preview
    case terminal

    public var label: String {
        switch self {
        case .all: return "All"
        case .quick: return "Quick"
        case .preview: return "Preview"
        case .terminal: return "Terminal"
        }
    }
}

/// Two-speed decision tiers inside each Home project card (IOS-13.46).
public enum MobileHomeDecisionTier: Int, Comparable, Sendable {
    case readyToDecide = 0
    case needsTerminal = 1

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Lightweight preview indicator for a Home decision row. Uses zero-poll text
/// and file-path hints on Home, upgrading to a confirmed filename when cached
/// preview offers are available.
public struct MobileHomePreviewReference: Equatable, Sendable {
    public let filename: String?
    public let isConfirmed: Bool

    public init(filename: String?, isConfirmed: Bool) {
        self.filename = filename
        self.isConfirmed = isConfirmed
    }

    private static let previewExtensions: Set<String> = [
        "html", "htm", "md", "markdown", "pdf", "png", "jpg", "jpeg", "gif", "webp", "svg", "heic"
    ]

    private static let filenameRegex = try! NSRegularExpression(
        pattern: #"([A-Za-z0-9._-]+\.(?:html|htm|md|markdown|pdf|png|jpg|jpeg|gif|webp|svg|heic))\b"#,
        options: [.caseInsensitive]
    )

    private static let previewWordRegex = try! NSRegularExpression(
        pattern: #"\bpreviews?\b"#,
        options: [.caseInsensitive]
    )

    /// Detects a preview reference once and invokes `confirmedFilename` lazily
    /// only when a preview reference is present, avoiding redundant regex scans.
    public static func detect(
        in context: SidebarWorktreeContext,
        confirmedFilename: () -> String? = { nil }
    ) -> MobileHomePreviewReference? {
        guard context.questionIsStoppedTurn else { return nil }
        guard let hint = detectHint(in: context) else { return nil }
        if let confirmed = confirmedFilename(), !confirmed.isEmpty,
           hint.filename == nil || hint.filename == confirmed {
            return MobileHomePreviewReference(filename: confirmed, isConfirmed: true)
        }
        return hint
    }

    /// A named attachment may be a later member of an older collection.
    /// Relays alias the question's pane, so only use an unambiguous match there.
    public func offer(in offers: [RemoteOpenOffer], for context: SidebarWorktreeContext) -> RemoteOpenOffer? {
        let collections = RemoteOpenOffer.previewCollections(in: offers)
        if let id = context.questionPreviewID,
           let linked = collections.first(where: { $0.id == id })?.offers.first(where: { filename == nil || $0.filename == filename }) {
            return linked
        }
        let matches = collections.lazy.flatMap(\.offers)
            .filter { filename == nil || $0.filename == filename }
        if let pane = context.questionPaneID, (context.worktree.origin?.relayDepth ?? 0) == 0 {
            return matches.first { $0.paneSessionName == pane } ?? matches.first { $0.paneSessionName == nil }
        }
        guard let first = matches.first, matches.allSatisfy({ $0.paneSessionName == first.paneSessionName }) else {
            return nil
        }
        return first
    }

    private static func detectHint(in context: SidebarWorktreeContext) -> MobileHomePreviewReference? {
        for path in context.questionFiles {
            let url = URL(fileURLWithPath: path)
            if previewExtensions.contains(url.pathExtension.lowercased()) {
                return MobileHomePreviewReference(filename: url.lastPathComponent, isConfirmed: false)
            }
        }
        let haystack = [context.question, context.questionCatchUp].compactMap { $0 }.joined(separator: " ")
        let range = NSRange(haystack.startIndex..<haystack.endIndex, in: haystack)
        if let match = filenameRegex.firstMatch(in: haystack, options: [], range: range),
           let swiftRange = Range(match.range(at: 1), in: haystack) {
            return MobileHomePreviewReference(filename: String(haystack[swiftRange]), isConfirmed: false)
        }
        if previewWordRegex.firstMatch(in: haystack, options: [], range: range) != nil {
            return MobileHomePreviewReference(filename: nil, isConfirmed: false)
        }
        return nil
    }
}

/// One live decision row inside a project card on the mobile Home hub.
public struct MobileHomeDecisionItem: Identifiable, Equatable {
    public let row: MergedWorktreeRow
    public let context: SidebarWorktreeContext
    public let card: AttentionAskCard
    public let tier: MobileHomeDecisionTier
    public let isPinned: Bool
    public let ageDate: Date?
    public let previewReference: MobileHomePreviewReference?

    public var id: String { row.id }
    public var hasPreview: Bool { previewReference != nil }
    public var hasInlineChoices: Bool { tier == .readyToDecide && !hasPreview && !context.questionOptions.isEmpty }

    public init(
        row: MergedWorktreeRow,
        context: SidebarWorktreeContext,
        card: AttentionAskCard,
        tier: MobileHomeDecisionTier,
        isPinned: Bool,
        ageDate: Date?,
        previewReference: MobileHomePreviewReference?
    ) {
        self.row = row
        self.context = context
        self.card = card
        self.tier = tier
        self.isPinned = isPinned
        self.ageDate = ageDate
        self.previewReference = previewReference
    }
}

/// One project card in the C+D mobile Home hub, preserving pinned project order
/// while capping noisy projects and folding stale asks and notices.
public struct MobileHomeProjectGroup: Identifiable, Equatable {
    public let project: SidebarProject
    public let quickItems: [MobileHomeDecisionItem]
    public let terminalItems: [MobileHomeDecisionItem]
    /// Live decisions beyond the per-project cap in `.all` mode, rendered when the footer expands.
    public let overflowItems: [MobileHomeDecisionItem]
    public let staleRows: [MergedWorktreeRow]
    public let noticeRows: [MergedWorktreeRow]
    public let workingCount: Int
    /// Total live non-snoozed blocking decisions for this project (never notices or stale).
    public let liveDecisionCount: Int
    public let totalQuickCount: Int
    public let totalTerminalCount: Int

    public var id: String { project.id }
    public var overflowCount: Int { overflowItems.count }
    public var hasFoldedNoise: Bool { !overflowItems.isEmpty || !staleRows.isEmpty || !noticeRows.isEmpty }
    public var hasClearableNoise: Bool { !staleRows.isEmpty || !noticeRows.isEmpty }
}

/// Pure projection for the iPhone C+D Home screen (IOS-13.46, IOS-13.47).
public struct MobileHomeHub: Equatable {
    /// Asks older than six hours fold into Older so yesterday's leftovers don't
    /// bury fresh decisions.
    public static let staleAgeInterval: TimeInterval = 6 * 3600
    /// Maximum visible live decisions per project in `.all` mode.
    public static let perProjectAllModeLimit = 3

    public let projects: [MobileHomeProjectGroup]
    /// Unfiltered live decision counts keyed by merged project ID for the Top Project Dock.
    public let liveCountsByProject: [String: Int]
    /// All uncapped live decisions keyed by `MobileHomeDecisionItem.id` so open sheets stay valid across overflow/filter changes.
    public let allLiveItemsByID: [String: MobileHomeDecisionItem]
    public let allLiveCount: Int
    public let quickCount: Int
    public let previewCount: Int
    public let terminalCount: Int

    @MainActor
    public static func build(
        projection: SidebarListProjection,
        needingYou: [MergedWorktreeRow],
        workingCounts: [String: Int],
        snoozeStore: MobileDecisionSnoozeStore? = nil,
        confirmedPreviewFilename: (SidebarWorktreeContext) -> String? = { _ in nil },
        filter: MobileHomeSpeedFilter = .all,
        now: Date = .now
    ) -> MobileHomeHub {
        let merged = projection.merged

        var liveByProject: [String: [MobileHomeDecisionItem]] = [:]
        var allLiveItemsByID: [String: MobileHomeDecisionItem] = [:]
        var staleByProject: [String: [MergedWorktreeRow]] = [:]
        var noticesByProject: [String: [MergedWorktreeRow]] = [:]

        var allLiveCount = 0
        var quickCount = 0
        var previewCount = 0
        var terminalCount = 0

        for row in needingYou {
            guard row.availability != .wakeable else { continue }
            let wt = row.row
            let mergedProjectID = merged.mergedID(forMember: SidebarProjection.projectID(wt))
            let context = projection.context(for: wt)

            guard let card = AttentionAskCard(context: context) else {
                noticesByProject[mergedProjectID, default: []].append(row)
                continue
            }

            if snoozeStore?.isSnoozed(context, now: now) == true {
                continue
            }

            let ageDate = WorktreeActivitySections.rowDate(wt, context: context)
            if let ageDate, now.timeIntervalSince(ageDate) >= staleAgeInterval {
                staleByProject[mergedProjectID, default: []].append(row)
                continue
            }

            let preview = MobileHomePreviewReference.detect(in: context) {
                confirmedPreviewFilename(context)
            }
            let canAnswerInline = context.questionIsStoppedTurn
                && context.questionPaneID != nil
                && context.questionOccurrence != nil
            let isReady = canAnswerInline && (!context.questionOptions.isEmpty || preview != nil)
            let tier: MobileHomeDecisionTier = isReady ? .readyToDecide : .needsTerminal

            let item = MobileHomeDecisionItem(
                row: row,
                context: context,
                card: card,
                tier: tier,
                isPinned: wt.hasPinnedTile,
                ageDate: ageDate,
                previewReference: preview
            )
            liveByProject[mergedProjectID, default: []].append(item)
            allLiveItemsByID[item.id] = item

            allLiveCount += 1
            if tier == .readyToDecide { quickCount += 1 }
            if preview != nil { previewCount += 1 }
            if tier == .needsTerminal { terminalCount += 1 }
        }

        let liveCountsByProject = liveByProject.mapValues(\.count)
        var groups: [MobileHomeProjectGroup] = []
        for mergedProject in merged.projects {
            let project = mergedProject.representative
            let rawLive = liveByProject[project.id] ?? []
            let ranked = rank(rawLive)
            let matching = ranked.filter { matches($0, filter: filter) }

            if filter != .all && matching.isEmpty {
                continue
            }

            let visible: [MobileHomeDecisionItem]
            let overflowItems: [MobileHomeDecisionItem]
            if filter == .all {
                visible = Array(matching.prefix(perProjectAllModeLimit))
                overflowItems = Array(matching.dropFirst(perProjectAllModeLimit))
            } else {
                visible = matching
                overflowItems = []
            }

            let quickItems = visible.filter { $0.tier == .readyToDecide }
            let terminalItems = visible.filter { $0.tier == .needsTerminal }
            let totalQuick = rawLive.filter { $0.tier == .readyToDecide }.count
            let totalTerminal = rawLive.filter { $0.tier == .needsTerminal }.count

            groups.append(MobileHomeProjectGroup(
                project: project,
                quickItems: quickItems,
                terminalItems: terminalItems,
                overflowItems: overflowItems,
                staleRows: staleByProject[project.id] ?? [],
                noticeRows: noticesByProject[project.id] ?? [],
                workingCount: workingCounts[project.id, default: 0],
                liveDecisionCount: rawLive.count,
                totalQuickCount: totalQuick,
                totalTerminalCount: totalTerminal
            ))
        }

        return MobileHomeHub(
            projects: groups,
            liveCountsByProject: liveCountsByProject,
            allLiveItemsByID: allLiveItemsByID,
            allLiveCount: allLiveCount,
            quickCount: quickCount,
            previewCount: previewCount,
            terminalCount: terminalCount
        )
    }

    private static func matches(_ item: MobileHomeDecisionItem, filter: MobileHomeSpeedFilter) -> Bool {
        switch filter {
        case .all: return true
        case .quick: return item.tier == .readyToDecide
        case .preview: return item.hasPreview
        case .terminal: return item.tier == .needsTerminal
        }
    }

    /// Ready-to-decide first, then pinned worktrees, then freshest timestamp.
    private static func rank(_ items: [MobileHomeDecisionItem]) -> [MobileHomeDecisionItem] {
        items.enumerated().sorted { lhs, rhs in
            if lhs.element.tier != rhs.element.tier {
                return lhs.element.tier < rhs.element.tier
            }
            if lhs.element.isPinned != rhs.element.isPinned {
                return lhs.element.isPinned
            }
            let leftDate = lhs.element.ageDate ?? .distantPast
            let rightDate = rhs.element.ageDate ?? .distantPast
            if leftDate != rightDate {
                return leftDate > rightDate
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}

public extension AttentionAnswer {
    /// Public constructor for standalone mobile Home quick answers.
    static func make(
        worktree: WorktreePanes,
        paneID: String,
        occurrence: SidebarAttentionOccurrence,
        text: String
    ) -> AttentionAnswer {
        AttentionAnswer(worktree: worktree, paneID: paneID, occurrence: occurrence, text: text)
    }
}
