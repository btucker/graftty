#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyProtocol

/// Stable 16-hex-char identifier derived deterministically from a
/// `SidebarAttentionOccurrence` so CLI callers (`graftty attention answer`,
/// `graftty attention dismiss`) can address an exact live ask or notice
/// without passing nested JSON on the command line.
public enum AttentionOccurrenceToken {
    public static func id(for occurrence: SidebarAttentionOccurrence) -> String {
        let timestampBits = occurrence.timestamp?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        let source = occurrence.source?.rawValue ?? ""
        let payload = "\(timestampBits)|\(source)|\(occurrence.text)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Availability of one queried host in `graftty worktree list`.
/// Explicit statuses let callers tell the difference between an empty host
/// and an asleep, unreachable, or older-version paired host.
public struct WorktreeListHostStatus: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case connected
        case awaitingSnapshot = "awaiting_snapshot"
        case asleep
        case unreachable
        case unsupported
    }

    public let id: String
    public let label: String
    public let isLocal: Bool
    public let status: Status
    /// When `--git` is requested, explains why Git summaries are omitted for
    /// this host (for example, remote paired peers do not expose local Git
    /// status over the panes snapshot). Nil when Git was not requested or was
    /// collected for this host.
    public let gitStatusOmittedReason: String?

    public init(
        id: String,
        label: String,
        isLocal: Bool,
        status: Status,
        gitStatusOmittedReason: String? = nil
    ) {
        self.id = id
        self.label = label
        self.isLocal = isLocal
        self.status = status
        self.gitStatusOmittedReason = gitStatusOmittedReason
    }
}

/// Bounded Git working-tree and divergence summary computed only when
/// `--git` is passed to `graftty worktree list`.
public struct WorktreeGitStatus: Codable, Sendable, Equatable {
    public static let maxChangedFiles = 200
    /// Explicit porcelain v1 + NUL + normal untracked policy so user Git config
    /// (`status.branch=true`, `status.showUntrackedFiles=no`) cannot alter output.
    public static let porcelainStatusArgs = ["status", "--porcelain=v1", "-z", "--untracked-files=normal"]

    public let isDirty: Bool
    public let stagedCount: Int
    public let unstagedCount: Int
    public let untrackedCount: Int
    public let aheadOfDefault: Int?
    public let behindDefault: Int?
    public let changedFiles: [String]
    public let changedFilesTruncated: Bool

    public init(
        isDirty: Bool,
        stagedCount: Int,
        unstagedCount: Int,
        untrackedCount: Int,
        aheadOfDefault: Int?,
        behindDefault: Int?,
        changedFiles: [String],
        changedFilesTruncated: Bool
    ) {
        self.isDirty = isDirty
        self.stagedCount = stagedCount
        self.unstagedCount = unstagedCount
        self.untrackedCount = untrackedCount
        self.aheadOfDefault = aheadOfDefault
        self.behindDefault = behindDefault
        self.changedFiles = changedFiles
        self.changedFilesTruncated = changedFilesTruncated
    }

    /// Parses `git status --porcelain=v1 -z` output, capping `changedFiles`
    /// at `maxFiles` and setting `changedFilesTruncated` when more exist.
    public static func parsePorcelainZ(
        _ output: String,
        aheadOfDefault: Int? = nil,
        behindDefault: Int? = nil,
        maxFiles: Int = maxChangedFiles
    ) -> WorktreeGitStatus {
        let records = output.split(separator: "\0", omittingEmptySubsequences: false)
        var stagedCount = 0
        var unstagedCount = 0
        var untrackedCount = 0
        var changedFiles: [String] = []
        var seen = Set<String>()
        var truncated = false

        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard record.count >= 4 else { continue }
            let chars = Array(record.prefix(3))
            let x = chars[0]
            let y = chars[1]
            guard chars[2] == " " else { continue }
            let path = String(record.dropFirst(3))
            // Renames and copies carry the original path in the next NUL record.
            if x == "R" || x == "C" || y == "R" || y == "C" {
                index += 1
            }
            if (x == "!" && y == "!") || (x == "#" && y == "#") { continue }
            if x == "?" && y == "?" {
                untrackedCount += 1
            } else {
                if x != " " && x != "?" { stagedCount += 1 }
                if y != " " && y != "?" { unstagedCount += 1 }
            }
            if !path.isEmpty, seen.insert(path).inserted {
                if changedFiles.count < maxFiles {
                    changedFiles.append(path)
                } else {
                    truncated = true
                }
            }
        }
        return WorktreeGitStatus(
            isDirty: stagedCount > 0 || unstagedCount > 0 || untrackedCount > 0,
            stagedCount: stagedCount,
            unstagedCount: unstagedCount,
            untrackedCount: untrackedCount,
            aheadOfDefault: aheadOfDefault,
            behindDefault: behindDefault,
            changedFiles: changedFiles,
            changedFilesTruncated: truncated
        )
    }

    /// Formats raw `git status --porcelain=v1 -z --untracked-files=normal`
    /// output as compact human-readable short-status lines (`" M path"`,
    /// `"?? path"`, `"R  old -> new"`), ignoring branch and ignored headers.
    public static func formatShortStatusFromPorcelainZ(_ output: String) -> String {
        let records = output.split(separator: "\0", omittingEmptySubsequences: false)
        var lines: [String] = []
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard record.count >= 4 else { continue }
            let prefix = record.prefix(3)
            let chars = Array(prefix)
            let x = chars[0]
            let y = chars[1]
            guard chars[2] == " " else { continue }
            let path = String(record.dropFirst(3))
            if (x == "!" && y == "!") || (x == "#" && y == "#") { continue }
            if x == "R" || x == "C" || y == "R" || y == "C" {
                let originalPath = index < records.count ? String(records[index]) : ""
                index += 1
                if !originalPath.isEmpty {
                    lines.append("\(prefix)\(originalPath) -> \(path)")
                } else {
                    lines.append("\(prefix)\(path)")
                }
            } else {
                lines.append("\(prefix)\(path)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Runs `git status --porcelain=v1 -z --untracked-files=normal` at `path`
    /// and returns raw NUL-delimited stdout, or `nil` if Git fails or times out.
    public static func capturePorcelainZ(
        at path: String,
        timeout: Duration = .seconds(3)
    ) async -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let deadline = GitCommandDeadline(timeout: timeout)
        do {
            let statusResult = try await GitRunner.capture(
                args: porcelainStatusArgs,
                at: path,
                timeout: timeout
            )
            guard statusResult.exitCode == 0 else { return nil }
            let listed = Set(statusResult.stdout.split(separator: "\0").map { $0.dropFirst(3) })
            let edited = try await editedSubmodules(at: path, deadline: deadline).filter { !listed.contains($0[...]) }
            return statusResult.stdout + edited.map { " M \($0)\0" }.joined()
        } catch {
            return nil
        }
    }

    /// In a Dev Container project, `git status` does not look for edits inside submodules, because it would run their filters.
    private static func editedSubmodules(at path: String, deadline: GitCommandDeadline) async throws -> [String] {
        func usesCleanSettings(_ directory: String) -> Bool { GitIsolation.containerCheckout(for: porcelainStatusArgs, at: directory) != nil }
        guard usesCleanSettings(path) else { return [] }
        let index = try await GitRunner.run(args: ["ls-files", "--stage", "-z"], at: path, timeout: try deadline.remaining())
        var edited: [String] = []
        for entry in index.split(separator: "\0") where entry.hasPrefix("160000 ") {
            guard let name = entry.split(separator: "\t", maxSplits: 1).last.map(String.init) else { continue }
            let submodule = path + "/" + name
            guard FileManager.default.fileExists(atPath: submodule + "/.git") else { continue }
            // A container can write the index, so this path can lead anywhere.
            let isUnchanged = usesCleanSettings(submodule)
                ? await capturePorcelainZ(at: submodule, timeout: try deadline.remaining())?.isEmpty == true : false
            if !isUnchanged { edited.append(name) }
        }
        return edited
    }

    /// Runs bounded `git status` and optional `git rev-list` off the main actor.
    public static func capture(
        at path: String,
        defaultRef: String? = nil,
        timeout: Duration = .seconds(3),
        maxFiles: Int = maxChangedFiles
    ) async -> WorktreeGitStatus? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let deadline = GitCommandDeadline(timeout: timeout)
        do {
            let statusResult = try await GitRunner.capture(
                args: porcelainStatusArgs,
                at: path,
                timeout: try deadline.remaining()
            )
            guard statusResult.exitCode == 0 else { return nil }
            var ahead: Int?
            var behind: Int?
            if let defaultRef, !defaultRef.isEmpty,
               let remaining = try? deadline.remaining(),
               let revResult = try? await GitRunner.capture(
                   args: ["rev-list", "--left-right", "--count", "\(defaultRef)...HEAD"],
                   at: path,
                   timeout: remaining
               ),
               revResult.exitCode == 0 {
                let parts = revResult.stdout
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: \.isWhitespace)
                if parts.count == 2, let b = Int(parts[0]), let a = Int(parts[1]) {
                    behind = b
                    ahead = a
                }
            }
            return parsePorcelainZ(
                statusResult.stdout,
                aheadOfDefault: ahead,
                behindDefault: behind,
                maxFiles: maxFiles
            )
        } catch {
            return nil
        }
    }
}

public struct WorktreeBriefSummary: Codable, Sendable, Equatable {
    public let title: String
    public let context: String?
    public let completed: String
    public let next: String
    public let decisions: [String]
    public let updatedAt: Date

    public init(
        title: String,
        context: String?,
        completed: String,
        next: String,
        decisions: [String],
        updatedAt: Date
    ) {
        self.title = title
        self.context = context
        self.completed = completed
        self.next = next
        self.decisions = decisions
        self.updatedAt = updatedAt
    }

    public init(from brief: WorktreeBrief) {
        self.init(
            title: brief.title,
            context: brief.context,
            completed: brief.completed,
            next: brief.next,
            decisions: brief.decisions,
            updatedAt: Date(timeIntervalSinceReferenceDate: brief.updatedAt)
        )
    }
}

public struct WorktreeAttentionSummary: Codable, Sendable, Equatable {
    public struct PendingAsk: Codable, Sendable, Equatable {
        public let occurrenceID: String
        public let occurrence: SidebarAttentionOccurrence
        public let question: String
        public let background: String?
        public let options: [AttentionRecap.Option]?
        public let files: [String]?
        public let agentName: String
        public let agentID: String?
        public let paneID: String?
        public let createdAt: Date

        public init(
            occurrenceID: String,
            occurrence: SidebarAttentionOccurrence,
            question: String,
            background: String? = nil,
            options: [AttentionRecap.Option]? = nil,
            files: [String]? = nil,
            agentName: String,
            agentID: String? = nil,
            paneID: String? = nil,
            createdAt: Date
        ) {
            self.occurrenceID = occurrenceID
            self.occurrence = occurrence
            self.question = question
            self.background = background
            self.options = options
            self.files = files
            self.agentName = agentName
            self.agentID = agentID
            self.paneID = paneID
            self.createdAt = createdAt
        }
    }

    public struct UnreadNotice: Codable, Sendable, Equatable {
        public let occurrenceID: String
        public let occurrence: SidebarAttentionOccurrence
        public let message: String
        public let agentName: String
        public let agentID: String?
        public let paneID: String?
        public let createdAt: Date

        public init(
            occurrenceID: String,
            occurrence: SidebarAttentionOccurrence,
            message: String,
            agentName: String,
            agentID: String? = nil,
            paneID: String? = nil,
            createdAt: Date
        ) {
            self.occurrenceID = occurrenceID
            self.occurrence = occurrence
            self.message = message
            self.agentName = agentName
            self.agentID = agentID
            self.paneID = paneID
            self.createdAt = createdAt
        }
    }

    public struct UserNotify: Codable, Sendable, Equatable {
        public let occurrenceID: String
        public let occurrence: SidebarAttentionOccurrence
        public let text: String
        public let timestamp: Date

        public init(
            occurrenceID: String,
            occurrence: SidebarAttentionOccurrence,
            text: String,
            timestamp: Date
        ) {
            self.occurrenceID = occurrenceID
            self.occurrence = occurrence
            self.text = text
            self.timestamp = timestamp
        }
    }

    public struct PaneNotification: Codable, Sendable, Equatable {
        public let occurrenceID: String
        public let occurrence: SidebarAttentionOccurrence
        public let paneID: String
        public let text: String
        public let timestamp: Date?

        public init(
            occurrenceID: String,
            occurrence: SidebarAttentionOccurrence,
            paneID: String,
            text: String,
            timestamp: Date?
        ) {
            self.occurrenceID = occurrenceID
            self.occurrence = occurrence
            self.paneID = paneID
            self.text = text
            self.timestamp = timestamp
        }
    }

    public let pendingAsk: PendingAsk?
    public let unreadNotices: [UnreadNotice]
    public let userNotify: UserNotify?
    public let paneNotifications: [PaneNotification]
    public let lastStopAt: Date?

    public init(
        pendingAsk: PendingAsk? = nil,
        unreadNotices: [UnreadNotice] = [],
        userNotify: UserNotify? = nil,
        paneNotifications: [PaneNotification] = [],
        lastStopAt: Date? = nil
    ) {
        self.pendingAsk = pendingAsk
        self.unreadNotices = unreadNotices
        self.userNotify = userNotify
        self.paneNotifications = paneNotifications
        self.lastStopAt = lastStopAt
    }

    private enum CodingKeys: String, CodingKey {
        case pendingAsk, unreadNotices, userNotify, paneNotifications, lastStopAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pendingAsk = try c.decodeIfPresent(PendingAsk.self, forKey: .pendingAsk)
        unreadNotices = try c.decodeIfPresent([UnreadNotice].self, forKey: .unreadNotices) ?? []
        userNotify = try c.decodeIfPresent(UserNotify.self, forKey: .userNotify)
        paneNotifications = try c.decodeIfPresent([PaneNotification].self, forKey: .paneNotifications) ?? []
        lastStopAt = try c.decodeIfPresent(Date.self, forKey: .lastStopAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(pendingAsk, forKey: .pendingAsk)
        try c.encode(unreadNotices, forKey: .unreadNotices)
        try c.encodeIfPresent(userNotify, forKey: .userNotify)
        if !paneNotifications.isEmpty {
            try c.encode(paneNotifications, forKey: .paneNotifications)
        }
        try c.encodeIfPresent(lastStopAt, forKey: .lastStopAt)
    }
}

public struct WorktreeBlockerSummary: Codable, Sendable, Equatable {
    public let id: UUID
    public let reason: String?
    public let intervalSeconds: Int?
    public let nextCheck: Date?
    public let lastChecked: Date?
    public let result: String?
    public let failure: String?

    public init(
        id: UUID,
        reason: String?,
        intervalSeconds: Int?,
        nextCheck: Date?,
        lastChecked: Date? = nil,
        result: String? = nil,
        failure: String? = nil
    ) {
        self.id = id
        self.reason = reason
        self.intervalSeconds = intervalSeconds
        self.nextCheck = nextCheck
        self.lastChecked = lastChecked
        self.result = result
        self.failure = failure
    }

    public init(from blocker: WorktreeBlocker) {
        self.init(
            id: blocker.id,
            reason: blocker.reason,
            intervalSeconds: blocker.interval,
            nextCheck: blocker.nextCheck,
            lastChecked: blocker.lastChecked,
            result: blocker.result,
            failure: blocker.failure
        )
    }
}

public struct WorktreePRSummary: Codable, Sendable, Equatable {
    public let number: Int
    public let state: PRInfo.State
    public let checks: PRInfo.Checks
    public let mergeable: PRInfo.Mergeable
    public let headSHA: String?
    public let url: URL

    public init(
        number: Int,
        state: PRInfo.State,
        checks: PRInfo.Checks,
        mergeable: PRInfo.Mergeable,
        headSHA: String?,
        url: URL
    ) {
        self.number = number
        self.state = state
        self.checks = checks
        self.mergeable = mergeable
        self.headSHA = headSHA
        self.url = url
    }

    public init(from info: PRInfo) {
        self.init(
            number: info.number,
            state: info.state,
            checks: info.checks,
            mergeable: info.mergeable,
            headSHA: info.headSHA,
            url: info.url
        )
    }

    public init(from badge: PRBadge) {
        self.init(
            number: badge.number,
            state: badge.state,
            checks: badge.checks,
            mergeable: badge.mergeable,
            headSHA: nil,
            url: badge.url
        )
    }
}

public struct WorktreeAgentSummary: Codable, Sendable, Equatable {
    public let id: String
    public let nativeAgentID: String?
    public let address: String
    public let runtime: String
    public let status: String
    public let role: String?
    public let parentManagedAgentID: String?
    public let isReachable: Bool
    public let pendingCompletionID: String?

    public init(
        id: String,
        nativeAgentID: String?,
        address: String,
        runtime: String,
        status: String,
        role: String?,
        parentManagedAgentID: String?,
        isReachable: Bool,
        pendingCompletionID: String?
    ) {
        self.id = id
        self.nativeAgentID = nativeAgentID
        self.address = address
        self.runtime = runtime
        self.status = status
        self.role = role
        self.parentManagedAgentID = parentManagedAgentID
        self.isReachable = isReachable
        self.pendingCompletionID = pendingCompletionID
    }
}

public struct WorktreeListItem: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    /// The sidebar's name for the worktree when it differs from `name`.
    /// Both work as an address.
    public let sidebarName: String?
    public let customName: String?
    public let path: String
    public let projectName: String
    public let projectPath: String?
    public let hostID: String
    public let hostLabel: String
    public let isLocal: Bool
    public let branch: String
    public let isMain: Bool
    public let isPinned: Bool
    public let state: WorktreeWireState
    public let createdAt: Date?
    public let staleSince: Date?
    public let brief: WorktreeBriefSummary?
    public let attention: WorktreeAttentionSummary
    public let blocker: WorktreeBlockerSummary?
    public let isArchived: Bool
    public let pr: WorktreePRSummary?
    public let agents: [WorktreeAgentSummary]
    public let git: WorktreeGitStatus?

    public init(
        id: String,
        name: String,
        sidebarName: String? = nil,
        customName: String?,
        path: String,
        projectName: String,
        projectPath: String?,
        hostID: String,
        hostLabel: String,
        isLocal: Bool,
        branch: String,
        isMain: Bool,
        isPinned: Bool,
        state: WorktreeWireState,
        createdAt: Date?,
        staleSince: Date?,
        brief: WorktreeBriefSummary?,
        attention: WorktreeAttentionSummary,
        blocker: WorktreeBlockerSummary?,
        isArchived: Bool = false,
        pr: WorktreePRSummary?,
        agents: [WorktreeAgentSummary],
        git: WorktreeGitStatus? = nil
    ) {
        self.id = id
        self.name = name
        self.sidebarName = sidebarName
        self.customName = customName
        self.path = path
        self.projectName = projectName
        self.projectPath = projectPath
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.isLocal = isLocal
        self.branch = branch
        self.isMain = isMain
        self.isPinned = isPinned
        self.state = state
        self.createdAt = createdAt
        self.staleSince = staleSince
        self.brief = brief
        self.attention = attention
        self.blocker = blocker
        self.isArchived = isArchived
        self.pr = pr
        self.agents = agents
        self.git = git
    }
}

public struct WorktreeListResult: Codable, Sendable, Equatable {
    public let hosts: [WorktreeListHostStatus]
    public let worktrees: [WorktreeListItem]

    public init(hosts: [WorktreeListHostStatus], worktrees: [WorktreeListItem]) {
        self.hosts = hosts
        self.worktrees = worktrees
    }
}

public struct AttentionListItem: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case ask
        case notice
        case userNotify = "user_notify"
    }

    public let kind: Kind
    public let worktreePath: String
    public let worktreeName: String
    public let projectName: String
    public let hostID: String
    public let hostLabel: String
    public let isLocal: Bool
    public let occurrenceID: String
    public let occurrence: SidebarAttentionOccurrence
    public let paneID: String?
    public let agentName: String?
    public let agentID: String?
    public let text: String
    public let background: String?
    public let options: [AttentionRecap.Option]?
    public let files: [String]?
    public let createdAt: Date?

    public init(
        kind: Kind,
        worktreePath: String,
        worktreeName: String,
        projectName: String,
        hostID: String,
        hostLabel: String,
        isLocal: Bool,
        occurrenceID: String,
        occurrence: SidebarAttentionOccurrence,
        paneID: String? = nil,
        agentName: String? = nil,
        agentID: String? = nil,
        text: String,
        background: String? = nil,
        options: [AttentionRecap.Option]? = nil,
        files: [String]? = nil,
        createdAt: Date? = nil
    ) {
        self.kind = kind
        self.worktreePath = worktreePath
        self.worktreeName = worktreeName
        self.projectName = projectName
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.isLocal = isLocal
        self.occurrenceID = occurrenceID
        self.occurrence = occurrence
        self.paneID = paneID
        self.agentName = agentName
        self.agentID = agentID
        self.text = text
        self.background = background
        self.options = options
        self.files = files
        self.createdAt = createdAt
    }
}

public struct WorktreeContextShowResult: Codable, Sendable, Equatable {
    public let worktreePath: String
    public let worktreeName: String
    public let projectName: String
    public let hostID: String
    public let hostLabel: String
    public let isLocal: Bool
    public let branch: String
    public let brief: WorktreeBrief?
    public let revisions: [ReportedRevision]
    public let attention: WorktreeAttentionSummary
    public let history: WorktreeHistory?
    public let emoji: String?
    public let iconDescription: String?

    public init(
        worktreePath: String,
        worktreeName: String,
        projectName: String,
        hostID: String,
        hostLabel: String,
        isLocal: Bool,
        branch: String,
        brief: WorktreeBrief?,
        revisions: [ReportedRevision] = [],
        attention: WorktreeAttentionSummary,
        history: WorktreeHistory? = nil,
        emoji: String? = nil,
        iconDescription: String? = nil
    ) {
        self.worktreePath = worktreePath
        self.worktreeName = worktreeName
        self.projectName = projectName
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.isLocal = isLocal
        self.branch = branch
        self.brief = brief
        self.revisions = revisions
        self.attention = attention
        self.history = history
        self.emoji = emoji
        self.iconDescription = iconDescription
    }
}

/// Shared projection builders used by both the Mac router and the Linux
/// headless runtime so local and mirrored remote worktrees expose identical
/// `WorktreeListItem`, `AttentionListItem`, and `WorktreeContextShowResult` shapes.
public enum WorktreeSummaryBuilder {
    public static func attentionSummary(
        for worktree: WorktreeEntry
    ) -> WorktreeAttentionSummary {
        let paneSessionBySlotID = Dictionary(
            worktree.paneSessions.map { ($0.key.id.uuidString, ZmxLauncher.sessionName(for: $0.value)) },
            uniquingKeysWith: { first, _ in first }
        )
        let pendingAsk: WorktreeAttentionSummary.PendingAsk? = worktree.unseenAgentStop.flatMap { stop in
            guard let question = stop.question else { return nil }
            let occurrence = stop.occurrence
            let paneID = stop.paneSlotID.flatMap { paneSessionBySlotID[$0] }
            return WorktreeAttentionSummary.PendingAsk(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                question: question,
                background: stop.recap?.catchUp,
                options: stop.recap?.options,
                files: stop.recap?.files,
                agentName: stop.agentName,
                agentID: stop.providerSessionKey,
                paneID: paneID,
                createdAt: stop.stoppedAt
            )
        }
        let notices: [WorktreeAttentionSummary.UnreadNotice] = worktree.unreadAgentNotices.compactMap { stop in
            guard let message = stop.notice else { return nil }
            let occurrence = stop.occurrence
            let paneID = stop.paneSlotID.flatMap { paneSessionBySlotID[$0] }
            return WorktreeAttentionSummary.UnreadNotice(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                message: message,
                agentName: stop.agentName,
                agentID: stop.providerSessionKey,
                paneID: paneID,
                createdAt: stop.stoppedAt
            )
        }
        let userNotify: WorktreeAttentionSummary.UserNotify? = worktree.attention.map { att in
            let occurrence = SidebarAttentionOccurrence(timestamp: att.timestamp, text: att.text, source: att.source)
            return WorktreeAttentionSummary.UserNotify(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                text: att.text,
                timestamp: att.timestamp
            )
        }
        var seenPaneSlots = Set<PaneSlotID>()
        var paneNotifications: [WorktreeAttentionSummary.PaneNotification] = []
        let orderedSlots = worktree.splitTree.allLeaves + worktree.paneAttention.keys
            .filter { !worktree.splitTree.allLeaves.contains($0) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        for slot in orderedSlots where seenPaneSlots.insert(slot).inserted {
            guard let att = worktree.paneAttention[slot],
                  let session = worktree.paneSessions[slot] else { continue }
            let paneID = ZmxLauncher.sessionName(for: session)
            let occurrence = SidebarAttentionOccurrence(timestamp: att.timestamp, text: att.text, source: att.source)
            paneNotifications.append(WorktreeAttentionSummary.PaneNotification(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                paneID: paneID,
                text: att.text,
                timestamp: att.timestamp
            ))
        }
        let lastStopAt = (worktree.lastAgentStop ?? worktree.unseenAgentStop)?.stoppedAt
        return WorktreeAttentionSummary(
            pendingAsk: pendingAsk,
            unreadNotices: notices,
            userNotify: userNotify,
            paneNotifications: paneNotifications,
            lastStopAt: lastStopAt
        )
    }

    public static func attentionSummary(
        forRemote row: WorktreePanes
    ) -> WorktreeAttentionSummary {
        let paneSessionBySlotID = Dictionary(
            (row.sidebar?.paneIDs ?? [:]).map { ($0.value, $0.key) },
            uniquingKeysWith: { first, _ in first }
        )
        let pendingAsk: WorktreeAttentionSummary.PendingAsk? = row.sidebar?.unseenAgentStop.flatMap { stop in
            guard let question = stop.question else { return nil }
            let occurrence = stop.occurrence
            let paneID = stop.paneSlotID.flatMap { paneSessionBySlotID[$0] }
            return WorktreeAttentionSummary.PendingAsk(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                question: question,
                background: stop.recap?.catchUp,
                options: stop.recap?.options,
                files: stop.recap?.files,
                agentName: stop.agentName,
                agentID: stop.providerSessionKey,
                paneID: paneID,
                createdAt: stop.stoppedAt
            )
        }
        let notices: [WorktreeAttentionSummary.UnreadNotice] = (row.sidebar?.unreadAgentNotices ?? []).compactMap { stop in
            guard let message = stop.notice else { return nil }
            let occurrence = stop.occurrence
            let paneID = stop.paneSlotID.flatMap { paneSessionBySlotID[$0] }
            return WorktreeAttentionSummary.UnreadNotice(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                message: message,
                agentName: stop.agentName,
                agentID: stop.providerSessionKey,
                paneID: paneID,
                createdAt: stop.stoppedAt
            )
        }
        let userNotify: WorktreeAttentionSummary.UserNotify? = row.attention.map { occurrence in
            WorktreeAttentionSummary.UserNotify(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                text: occurrence.text,
                timestamp: occurrence.timestamp ?? Date(timeIntervalSinceReferenceDate: 0)
            )
        }
        let paneNotifications: [WorktreeAttentionSummary.PaneNotification] = (row.layout?.leaves ?? []).compactMap { leaf in
            guard let text = leaf.attentionText else { return nil }
            let occurrence = SidebarAttentionOccurrence(
                timestamp: leaf.attentionTimestamp,
                text: text,
                source: leaf.attentionSource
            )
            return WorktreeAttentionSummary.PaneNotification(
                occurrenceID: AttentionOccurrenceToken.id(for: occurrence),
                occurrence: occurrence,
                paneID: leaf.sessionName,
                text: text,
                timestamp: leaf.attentionTimestamp
            )
        }
        let lastStopAt = (row.sidebar?.lastAgentStop ?? row.sidebar?.unseenAgentStop)?.stoppedAt
        return WorktreeAttentionSummary(
            pendingAsk: pendingAsk,
            unreadNotices: notices,
            userNotify: userNotify,
            paneNotifications: paneNotifications,
            lastStopAt: lastStopAt
        )
    }

    public static func listItem(
        for worktree: WorktreeEntry,
        in repo: RepoEntry,
        hostID: String,
        hostLabel: String,
        isLocal: Bool,
        prInfo: PRInfo?,
        presenceRecords: [TeamPresenceRecord],
        isReachable: (TeamPresenceRecord) -> Bool = { TeamAgentReachability.isReachable($0) },
        gitStatus: WorktreeGitStatus? = nil
    ) -> WorktreeListItem {
        let sanitized = WorktreeNameSanitizer.sanitize(worktree.branch)
        let teamID = TeamLookup.id(forRepoPath: repo.path)
        let worktreePresence = presenceRecords.filter {
            $0.teamID == teamID && $0.worktree == worktree.path
        }
        let reachableByAgentID = Dictionary(
            worktreePresence.map { (TeamAgentDirectory.identity(for: $0).rawValue, isReachable($0)) },
            uniquingKeysWith: { a, b in a || b }
        )
        let agents = worktree.agents.map { agent -> WorktreeAgentSummary in
            let suffix = agent.nativeAgentID ?? agent.provider.rawValue
            let reachable = agent.nativeAgentID.flatMap { reachableByAgentID[$0] }
                ?? (agent.status == .running || agent.status == .waiting)
            return WorktreeAgentSummary(
                id: agent.id,
                nativeAgentID: agent.nativeAgentID,
                address: "\(worktree.path)#\(suffix)",
                runtime: agent.provider.rawValue,
                status: agent.status.rawValue,
                role: agent.role,
                parentManagedAgentID: agent.parentManagedAgentID,
                isReachable: reachable,
                pendingCompletionID: agent.completion?.id.uuidString
            )
        }
        let blocker = worktree.queue?.blocker.map(WorktreeBlockerSummary.init(from:))
        let isArchived = worktree.queue == .archived
        return WorktreeListItem(
            id: worktree.id.uuidString,
            name: worktree.customName ?? sanitized,
            sidebarName: SidebarWorktreeLabel.alternateName(for: worktree, in: repo, besides: worktree.customName ?? sanitized),
            customName: worktree.customName,
            path: worktree.path,
            projectName: repo.displayName,
            projectPath: repo.path,
            hostID: hostID,
            hostLabel: hostLabel,
            isLocal: isLocal,
            branch: worktree.branch,
            isMain: worktree.path == repo.path,
            isPinned: SidebarHostNavigation.isPinned(worktree, in: repo),
            state: worktree.state.wireState,
            createdAt: worktree.createdAt,
            staleSince: worktree.staleSince,
            brief: worktree.brief.map(WorktreeBriefSummary.init(from:)),
            attention: attentionSummary(for: worktree),
            blocker: blocker,
            isArchived: isArchived,
            pr: prInfo.map(WorktreePRSummary.init(from:)),
            agents: agents,
            git: gitStatus
        )
    }

    public static func listItem(
        fromRemote row: WorktreePanes,
        hostID: RemoteDeviceID,
        hostLabel: String,
        rosterAgents: [TeamListAgent] = []
    ) -> WorktreeListItem {
        let canonicalPath = WorktreeReference.qualifiedAddress(host: hostID, path: row.path)
        let customName = row.sidebar?.originalDisplayName != nil ? row.displayName : nil
        let rawAgents = row.agents ?? []
        let countByProvider = Dictionary(grouping: rawAgents, by: \.provider).mapValues(\.count)
        let rosterByID = Dictionary(rosterAgents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rosterByPane = Dictionary(
            rosterAgents.compactMap { agent in agent.paneSessionName.map { ($0, agent) } },
            uniquingKeysWith: { first, _ in first }
        )
        let rosterByRuntime = Dictionary(grouping: rosterAgents, by: { $0.runtime.rawValue })
        var matchedRosterIDs = Set<String>()

        var agents: [WorktreeAgentSummary] = rawAgents.map { agent in
            var matchedRoster: TeamListAgent?
            if let nativeID = agent.nativeAgentID, let found = rosterByID[nativeID] {
                matchedRoster = found
            } else if let sessionName = agent.sessionName ?? agent.retainedSessionName,
                      let found = rosterByPane[sessionName],
                      found.runtime.rawValue == agent.provider {
                matchedRoster = found
            } else if countByProvider[agent.provider] == 1,
                      let sameRuntimeRoster = rosterByRuntime[agent.provider],
                      sameRuntimeRoster.count == 1 {
                matchedRoster = sameRuntimeRoster[0]
            }
            if let matchedRoster {
                matchedRosterIDs.insert(matchedRoster.id)
            }
            let exactNativeID = agent.nativeAgentID ?? matchedRoster?.id
            let address: String
            if let matchedRoster {
                address = matchedRoster.address
            } else if let exactNativeID {
                address = "\(canonicalPath)#\(exactNativeID)"
            } else if countByProvider[agent.provider] == 1 {
                address = "\(canonicalPath)#\(agent.provider)"
            } else {
                address = "\(canonicalPath)#\(agent.id)"
            }
            let reachable = matchedRoster?.isReachable
                ?? (agent.status == "running" || agent.status == "waiting" || agent.status == "starting")
            return WorktreeAgentSummary(
                id: agent.id,
                nativeAgentID: exactNativeID,
                address: address,
                runtime: agent.provider,
                status: agent.status,
                role: agent.role,
                parentManagedAgentID: agent.parentAgentID,
                isReachable: reachable,
                pendingCompletionID: agent.completionID
            )
        }
        // Include any live roster agents on the remote host not already represented in `row.agents`.
        for rosterAgent in rosterAgents where !matchedRosterIDs.contains(rosterAgent.id) {
            agents.append(WorktreeAgentSummary(
                id: rosterAgent.id,
                nativeAgentID: rosterAgent.id,
                address: rosterAgent.address,
                runtime: rosterAgent.runtime.rawValue,
                status: rosterAgent.isReachable ? "running" : "closed",
                role: nil,
                parentManagedAgentID: nil,
                isReachable: rosterAgent.isReachable,
                pendingCompletionID: nil
            ))
        }
        let blocker = row.sidebar?.queue?.blocker.map(WorktreeBlockerSummary.init(from:))
        let isArchived = row.sidebar?.queue == .archived
        return WorktreeListItem(
            id: row.sidebar?.id ?? canonicalPath,
            name: row.displayName,
            customName: customName,
            path: canonicalPath,
            projectName: row.repoDisplayName,
            projectPath: row.repositoryID,
            hostID: hostID.value,
            hostLabel: hostLabel,
            isLocal: false,
            branch: row.displayBranch,
            isMain: row.isMainCheckout,
            isPinned: row.isMainCheckout || (row.sidebar?.isPinned == true),
            state: row.state,
            createdAt: nil,
            staleSince: nil,
            brief: row.sidebar?.brief.map(WorktreeBriefSummary.init(from:)),
            attention: attentionSummary(forRemote: row),
            blocker: blocker,
            isArchived: isArchived,
            pr: row.prBadge.map(WorktreePRSummary.init(from:)),
            agents: agents,
            git: nil
        )
    }

    public static func attentionItems(
        from summary: WorktreeAttentionSummary,
        worktreePath: String,
        worktreeName: String,
        projectName: String,
        hostID: String,
        hostLabel: String,
        isLocal: Bool
    ) -> [AttentionListItem] {
        var items: [AttentionListItem] = []
        if let ask = summary.pendingAsk {
            items.append(AttentionListItem(
                kind: .ask,
                worktreePath: worktreePath,
                worktreeName: worktreeName,
                projectName: projectName,
                hostID: hostID,
                hostLabel: hostLabel,
                isLocal: isLocal,
                occurrenceID: ask.occurrenceID,
                occurrence: ask.occurrence,
                paneID: ask.paneID,
                agentName: ask.agentName,
                agentID: ask.agentID,
                text: ask.question,
                background: ask.background,
                options: ask.options,
                files: ask.files,
                createdAt: ask.createdAt
            ))
        }
        for notice in summary.unreadNotices {
            items.append(AttentionListItem(
                kind: .notice,
                worktreePath: worktreePath,
                worktreeName: worktreeName,
                projectName: projectName,
                hostID: hostID,
                hostLabel: hostLabel,
                isLocal: isLocal,
                occurrenceID: notice.occurrenceID,
                occurrence: notice.occurrence,
                paneID: notice.paneID,
                agentName: notice.agentName,
                agentID: notice.agentID,
                text: notice.message,
                createdAt: notice.createdAt
            ))
        }
        if let notify = summary.userNotify {
            items.append(AttentionListItem(
                kind: .userNotify,
                worktreePath: worktreePath,
                worktreeName: worktreeName,
                projectName: projectName,
                hostID: hostID,
                hostLabel: hostLabel,
                isLocal: isLocal,
                occurrenceID: notify.occurrenceID,
                occurrence: notify.occurrence,
                text: notify.text,
                createdAt: notify.timestamp
            ))
        }
        for paneNotify in summary.paneNotifications {
            items.append(AttentionListItem(
                kind: .userNotify,
                worktreePath: worktreePath,
                worktreeName: worktreeName,
                projectName: projectName,
                hostID: hostID,
                hostLabel: hostLabel,
                isLocal: isLocal,
                occurrenceID: paneNotify.occurrenceID,
                occurrence: paneNotify.occurrence,
                paneID: paneNotify.paneID,
                text: paneNotify.text,
                createdAt: paneNotify.timestamp
            ))
        }
        return items
    }

    public static func contextResult(
        for worktree: WorktreeEntry,
        in repo: RepoEntry,
        hostID: String,
        hostLabel: String,
        isLocal: Bool
    ) -> WorktreeContextShowResult {
        let revisions = worktree.agents
            .flatMap { $0.revisions ?? [] }
            .sorted { $0.timestamp < $1.timestamp }
        let cleanHistory = worktree.history?.strippingHostInternalState()
        return WorktreeContextShowResult(
            worktreePath: worktree.path,
            worktreeName: worktree.customName ?? WorktreeNameSanitizer.sanitize(worktree.branch),
            projectName: repo.displayName,
            hostID: hostID,
            hostLabel: hostLabel,
            isLocal: isLocal,
            branch: worktree.branch,
            brief: worktree.brief?.strippingHostInternalState(),
            revisions: revisions,
            attention: attentionSummary(for: worktree),
            history: cleanHistory?.hasVisibleContent == true ? cleanHistory : nil,
            emoji: worktree.path == repo.path ? nil : worktree.emoji,
            iconDescription: worktree.drawing?.description
        )
    }

    public static func contextResult(
        fromRemote row: WorktreePanes,
        hostID: RemoteDeviceID,
        hostLabel: String
    ) -> WorktreeContextShowResult {
        let canonicalPath = WorktreeReference.qualifiedAddress(host: hostID, path: row.path)
        let revisions = (row.agents ?? [])
            .flatMap { $0.revisions ?? [] }
            .sorted { $0.timestamp < $1.timestamp }
        let cleanHistory = row.sidebar?.history?.strippingHostInternalState()
        return WorktreeContextShowResult(
            worktreePath: canonicalPath,
            worktreeName: row.displayName,
            projectName: row.repoDisplayName,
            hostID: hostID.value,
            hostLabel: hostLabel,
            isLocal: false,
            branch: row.displayBranch,
            brief: row.sidebar?.brief?.strippingHostInternalState(),
            revisions: revisions,
            attention: attentionSummary(forRemote: row),
            history: cleanHistory?.hasVisibleContent == true ? cleanHistory : nil,
            emoji: row.isMainCheckout ? nil : row.sidebar?.emoji,
            iconDescription: nil
        )
    }

    public enum LocalWorktreeResolution {
        case found(repo: RepoEntry, worktree: WorktreeEntry)
        case notFound(String)
        case ambiguous(String, [String])
    }

    public static func resolveLocalWorktree(target: String, in repos: [RepoEntry]) -> LocalWorktreeResolution {
        switch WorktreeNameLookup.resolve(name: target, in: repos) {
        case .found(let path):
            for repo in repos {
                if let worktree = repo.worktrees.first(where: { $0.path == path }) {
                    return .found(repo: repo, worktree: worktree)
                }
            }
            return .notFound("Unknown worktree '\(target)'.")
        case .notFound:
            return .notFound("Unknown worktree '\(target)'. Run 'graftty worktree list' to see tracked worktrees.")
        case .ambiguous(let paths):
            return .ambiguous(
                "Ambiguous worktree '\(target)'. Use an absolute path: " + paths.joined(separator: ", "),
                paths
            )
        }
    }

    public static func resolveLocalRepos(project: String?, in repos: [RepoEntry]) -> Result<[RepoEntry], ControlRemoteReadError> {
        guard let project else { return .success(repos) }
        if let repo = repos.first(where: { r in r.worktrees.contains(where: { $0.path == project }) }) {
            return .success([repo])
        }
        do {
            let repo = try TrackedProjectLookup.resolve(project, in: repos)
            return .success([repo])
        } catch {
            return .failure(.init(String(describing: error)))
        }
    }
}
