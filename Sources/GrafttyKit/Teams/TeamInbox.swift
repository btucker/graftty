import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum TeamInboxPriority: String, Codable, Sendable, Equatable {
    case normal
    case urgent
}

public enum TeamInboxDeliveryMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Wake the target agent via TeamDeliveryPipeline (existing behavior).
    case wake
    /// Append to TeamInbox without waking an idle agent; rides along on the
    /// next wake, next user turn, or explicit `graftty team inbox` read.
    case quiet
}

public struct TeamInboxEndpoint: Codable, Sendable, Equatable, Hashable {
    public let member: String
    public let worktree: String
    public let runtime: String?
    public let agentID: String?

    public init(
        member: String,
        worktree: String,
        runtime: String?,
        agentID: String? = nil
    ) {
        self.member = member
        self.worktree = worktree
        self.runtime = runtime
        self.agentID = agentID
    }
}

extension TeamInboxEndpoint {
    public var canonicalAddress: String {
        guard let agentID else { return worktree }
        return "\(worktree)#\(agentID)"
    }

    /// @spec TEAM-5.4
    /// Synthetic sender used by automated team events (PR/CI/membership)
    /// where there is no human author. The activity window and hook
    /// renderers detect `member == "system"` and present these rows
    /// differently from chat messages.
    public static func system(repoPath: String) -> TeamInboxEndpoint {
        TeamInboxEndpoint(member: "system", worktree: repoPath, runtime: nil)
    }

    /// True for rows authored by Graftty itself via `system(repoPath:)`.
    public var isSystem: Bool { member == "system" }
}

public struct TeamInboxMessage: Codable, Sendable, Equatable {
    public let id: String
    public let batchID: String?
    public let createdAt: Date
    public let team: String
    public let repoPath: String
    public let from: TeamInboxEndpoint
    public internal(set) var to: TeamInboxEndpoint
    public let priority: TeamInboxPriority
    public let kind: String
    public let body: String
    /// Rendered `teamPrompt` template output for an automated event, or nil
    /// for authored `team_message` rows, when the template was empty / failed
    /// to render, or for a pre-split row from disk. Hook delivery
    /// (`TeamHookRenderer.format`) emits this for automated events when present
    /// and falls through to `body` otherwise; activity log / watcher /
    /// `team inbox` CLI ignore it. See @spec TEAM-1.6.
    public let agentPrompt: String?
    /// @spec AGENT-6.20
    /// When the dispatcher writes a routable-event system row that carries a
    /// provider attribute, the application shall persist that provider on the
    /// inbox row as its source.
    ///
    /// `"github"` / `"gitlab"` for forge-originated system rows; nil for
    /// authored messages and non-forge system rows. Optional and additive:
    /// rows written before this field decode with nil.
    public let source: String?
    /// Delivery behavior for native wakeups. Omitted (`nil`) on disk for `.wake`
    /// so existing JSONL readers and fixtures stay byte-compatible; encoded as
    /// `"quiet"` when `.quiet`.
    public let deliveryMode: TeamInboxDeliveryMode?

    public var effectiveDeliveryMode: TeamInboxDeliveryMode {
        deliveryMode ?? .wake
    }

    public var isQuiet: Bool {
        effectiveDeliveryMode == .quiet
    }

    enum CodingKeys: String, CodingKey {
        case id
        case batchID = "batch_id"
        case createdAt = "created_at"
        case team
        case repoPath = "repo_path"
        case from, to, priority, kind, body
        case agentPrompt = "agent_prompt"
        case source
        case deliveryMode = "delivery_mode"
    }

    public init(
        id: String,
        batchID: String?,
        createdAt: Date,
        team: String,
        repoPath: String,
        from: TeamInboxEndpoint,
        to: TeamInboxEndpoint,
        priority: TeamInboxPriority,
        kind: String = "team_message",
        body: String,
        agentPrompt: String? = nil,
        source: String? = nil,
        deliveryMode: TeamInboxDeliveryMode? = nil
    ) {
        self.id = id
        self.batchID = batchID
        self.createdAt = createdAt
        self.team = team
        self.repoPath = repoPath
        self.from = from
        self.to = to
        self.priority = priority
        self.kind = kind
        self.body = body
        self.agentPrompt = agentPrompt
        self.source = source
        self.deliveryMode = deliveryMode == .wake ? nil : deliveryMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedDeliveryMode = try c.decodeIfPresent(String.self, forKey: .deliveryMode)
            .flatMap(TeamInboxDeliveryMode.init(rawValue:))
        self.init(
            id: try c.decode(String.self, forKey: .id),
            batchID: try c.decodeIfPresent(String.self, forKey: .batchID),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            team: try c.decode(String.self, forKey: .team),
            repoPath: try c.decode(String.self, forKey: .repoPath),
            from: try c.decode(TeamInboxEndpoint.self, forKey: .from),
            to: try c.decode(TeamInboxEndpoint.self, forKey: .to),
            priority: try c.decode(TeamInboxPriority.self, forKey: .priority),
            kind: try c.decodeIfPresent(String.self, forKey: .kind) ?? "team_message",
            body: try c.decode(String.self, forKey: .body),
            agentPrompt: try c.decodeIfPresent(String.self, forKey: .agentPrompt),
            source: try c.decodeIfPresent(String.self, forKey: .source),
            deliveryMode: decodedDeliveryMode
        )
    }
}

public struct TeamInboxCursor: Codable, Sendable, Equatable {
    public let sessionID: String
    public let worktree: String
    public let runtime: String
    public let lastSeenID: String?

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case worktree
        case runtime
        case lastSeenID = "last_seen_id"
    }

    public init(sessionID: String, worktree: String, runtime: String, lastSeenID: String?) {
        self.sessionID = sessionID
        self.worktree = worktree
        self.runtime = runtime
        self.lastSeenID = lastSeenID
    }
}

public struct TeamInboxWorktreeWatermark: Codable, Sendable, Equatable {
    public let worktree: String
    public let lastDeliveredToAnySessionID: String?
    /// Still-pending message IDs that precede the latest row delivered to any
    /// session. This lets one runtime advance past rows reserved for another
    /// provider without losing them, while storage grows only with unresolved
    /// gaps rather than every later delivered row.
    public let pendingBeforeWatermarkIDs: [String]?

    enum CodingKeys: String, CodingKey {
        case worktree
        case lastDeliveredToAnySessionID = "last_delivered_to_any_session_id"
        case pendingBeforeWatermarkIDs = "pending_before_watermark_ids"
    }

    public init(
        worktree: String,
        lastDeliveredToAnySessionID: String?,
        pendingBeforeWatermarkIDs: [String]? = nil
    ) {
        self.worktree = worktree
        self.lastDeliveredToAnySessionID = lastDeliveredToAnySessionID
        self.pendingBeforeWatermarkIDs = pendingBeforeWatermarkIDs
    }
}

/// @spec TEAM-11.6
/// If the worktree watermark lock cannot be acquired within the configured
/// timeout, the application shall throw a lock-timeout error instead of
/// blocking the calling thread indefinitely.
public enum TeamInboxError: Error, Equatable, CustomStringConvertible {
    case watermarkLockTimeout
    case advanceTargetNotFound(String)
    case advanceTargetNotAddressed(messageID: String, worktree: String)
    case advanceTargetNotDeliverable(messageID: String, agentID: String?)

    public var description: String {
        switch self {
        case .watermarkLockTimeout:
            return "timed out waiting for the team inbox delivery lock"
        case .advanceTargetNotFound(let messageID):
            return "team inbox message not found: \(messageID)"
        case .advanceTargetNotAddressed(let messageID, let worktree):
            return "team inbox message \(messageID) is not addressed to \(worktree)"
        case .advanceTargetNotDeliverable(let messageID, let agentID):
            return "team inbox message \(messageID) is not deliverable to \(agentID ?? "this unbound caller")"
        }
    }
}

public final class TeamInbox {
    private static let worktreeWatermarkProcessLocksGuard = NSLock()
    private static var worktreeWatermarkProcessLocks: [String: NSLock] = [:]
    private static let deliveryReservationsGuard = NSLock()
    private static var deliveryReservations: [String: [UUID: Set<String>]] = [:]

    public let rootDirectory: URL
    private let idGenerator: () -> String
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// TEAM-11.6: upper bound on how long a watermark operation may wait
    /// for the inter-process lock. Callers that hit the bound fail with
    /// `TeamInboxError.watermarkLockTimeout` and retry on their own
    /// cadence (watchers poll; hooks redeliver) instead of blocking their
    /// thread behind a stuck or convoying lock holder indefinitely.
    private let watermarkLockTimeout: TimeInterval

    /// TEAM-11.11: decoded `messages.jsonl` rows keyed by log path and
    /// validated against the file's (inode, size, mtime) on every read.
    /// Every read re-stats, so a caller never acts on rows older than the
    /// file as it stood when its read began. The log is append-only, so
    /// after a write only the new lines are decoded (TEAM-11.17).
    private let messageLogCacheLock = NSLock()
    private var messageLogCache: [String: CachedMessageLog] = [:]
    private var messageLogParseCount = 0
    /// Test-only: number of times `messages.jsonl` was read and decoded.
    var messageLogParseCountForTesting: Int {
        messageLogCacheLock.withLock { messageLogParseCount }
    }

    private var messageLogDecodedRowCount = 0
    /// Test-only: number of log lines decoded across all reads.
    var messageLogDecodedRowCountForTesting: Int {
        messageLogCacheLock.withLock { messageLogDecodedRowCount }
    }

    private var pendingScanCount = 0
    /// Test-only: number of passes over a whole log to find pending rows.
    var pendingScanCountForTesting: Int {
        messageLogCacheLock.withLock { pendingScanCount }
    }

    private struct CachedMessageLog {
        let signature: TeamFileSignature
        let messages: [TeamInboxMessage]
        /// Rows and bytes up to the last newline. A final line without one
        /// may still be mid-append, so the next read decodes it again.
        let completeRowCount: Int
        let completeByteCount: Int
        /// The bytes just before `completeByteCount`. A log rewritten in
        /// place no longer matches them and is decoded from the start.
        let checkpoint: Data

        static let checkpointByteCount = 4096
    }

    public init(
        rootDirectory: URL,
        idGenerator: @escaping () -> String = TeamInbox.defaultID,
        now: @escaping () -> Date = { Date() },
        watermarkLockTimeout: TimeInterval = 2.0
    ) {
        self.rootDirectory = rootDirectory
        self.idGenerator = idGenerator
        self.now = now
        self.watermarkLockTimeout = watermarkLockTimeout
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    @discardableResult
    public func appendMessage(
        teamID: String,
        teamName: String,
        repoPath: String,
        from: TeamInboxEndpoint,
        to: TeamInboxEndpoint,
        priority: TeamInboxPriority,
        kind: String = "team_message",
        body: String,
        agentPrompt: String? = nil,
        source: String? = nil,
        deliveryMode: TeamInboxDeliveryMode? = nil
    ) throws -> TeamInboxMessage {
        let message = TeamInboxMessage(
            id: idGenerator(),
            batchID: nil,
            createdAt: now(),
            team: teamName,
            repoPath: repoPath,
            from: from,
            to: to,
            priority: priority,
            kind: kind,
            body: body,
            agentPrompt: agentPrompt,
            source: source,
            deliveryMode: deliveryMode
        )
        try append(message, teamID: teamID)
        return message
    }

    /// A recurring check can be sent again once read. A manual resume is
    /// one-shot even if the host exits between appending and saving its state.
    func appendWorktreeCheck(teamID: String, teamName: String, repoPath: String,
                             to: TeamInboxEndpoint, blocker: UUID, resume: Bool, body: String) throws {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: to.worktree) {
            let kind = resume ? "worktree_resume" : "worktree_check"
            let key = blocker.uuidString
            let candidates = try resume ? messages(teamID: teamID)
                : worktreePendingMessages(teamID: teamID, recipientWorktree: to.worktree)
            guard !candidates.contains(where: { $0.kind == kind && $0.batchID == key && $0.to.agentID == to.agentID }) else { return }
            try append(TeamInboxMessage(id: idGenerator(), batchID: key, createdAt: now(),
                team: teamName, repoPath: repoPath, from: .system(repoPath: repoPath), to: to,
                priority: .normal, kind: kind, body: body), teamID: teamID)
        }
    }

    @discardableResult
    public func appendAgentCompletion(teamID: String, teamName: String, to: TeamInboxEndpoint,
                                      completionID: UUID, body: String) throws -> TeamInboxMessage {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: to.worktree) {
            let key = completionID.uuidString
            if let existing = try messages(teamID: teamID).first(where: {
                $0.kind == "agent_completion" && $0.batchID == key && $0.to == to
            }) { return existing }
            let message = TeamInboxMessage(id: idGenerator(), batchID: key, createdAt: now(),
                team: teamName, repoPath: teamID, from: .system(repoPath: teamID), to: to,
                priority: .normal, kind: "agent_completion", body: body)
            try append(message, teamID: teamID)
            return message
        }
    }

    static let returnedKind = "message_returned"

    /// Takes an unread message out of its queue and tells its sender. Both
    /// happen under the queue's lock, so a recipient that resumes now either
    /// reads the message or has it returned. The return is logged first, under
    /// the original's ID, so an interruption can neither lose nor repeat it.
    /// `body` runs under the lock and returns nil to leave the message queued.
    func returnToSender(
        _ original: TeamInboxMessage,
        teamID: String,
        senderTeamID: String,
        senderTeamName: String,
        to sender: TeamInboxEndpoint,
        body: () -> String?
    ) throws {
        let kind = Self.returnedKind
        var failure: Error?
        _ = try claimPendingMessages(teamID: teamID, worktree: original.to.worktree) { available in
            guard let row = available.first(where: { $0.id == original.id }), let body = body() else { return [] }
            do {
                if try !messages(teamID: senderTeamID).contains(where: { $0.kind == kind && $0.batchID == row.id }) {
                    try append(TeamInboxMessage(
                        id: idGenerator(), batchID: row.id, createdAt: now(),
                        team: senderTeamName, repoPath: senderTeamID,
                        from: .system(repoPath: senderTeamID), to: sender,
                        priority: .normal, kind: kind, body: body
                    ), teamID: senderTeamID)
                }
                return [row]
            } catch {
                failure = error
                return []
            }
        }
        if let failure { throw failure }
    }

    @discardableResult
    public func appendBroadcast(
        teamID: String,
        teamName: String,
        repoPath: String,
        from: TeamInboxEndpoint,
        recipients: [TeamInboxEndpoint],
        priority: TeamInboxPriority,
        body: String
    ) throws -> [TeamInboxMessage] {
        let batchID = idGenerator()
        let messages = recipients.map { recipient in
            TeamInboxMessage(
                id: idGenerator(),
                batchID: batchID,
                createdAt: now(),
                team: teamName,
                repoPath: repoPath,
                from: from,
                to: recipient,
                priority: priority,
                body: body
            )
        }
        for message in messages {
            try append(message, teamID: teamID)
        }
        return messages
    }

    public func messages(teamID: String) throws -> [TeamInboxMessage] {
        try messagesIfFileExists(teamID: teamID) ?? []
    }

    /// Keeps absence distinct from an existing empty inbox for file observers.
    func messagesIfFileExists(teamID: String) throws -> [TeamInboxMessage]? {
        let url = messagesURL(teamID: teamID)
        let path = url.path
        // Stat before reading: an append that lands between the two then
        // only costs a redundant decode on the next call, never a stale hit.
        let signature = TeamFileSignature(path: path)
        let cached = messageLogCacheLock.withLock { messageLogCache[path] }
        if let cached, cached.signature == signature { return cached.messages }
        let appended = cached.flatMap { appendedData(at: url, signature: signature, after: $0) }
        guard let data = try appended ?? dataIfFileExists(at: url) else {
            messageLogCacheLock.withLock { _ = messageLogCache.removeValue(forKey: path) }
            return nil
        }
        let base = appended == nil ? nil : cached
        let completeEnd = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
        let complete = decodeRows(data[..<completeEnd])
        let partial = decodeRows(data[completeEnd...])
        let completeRows = (base.map { Array($0.messages.prefix($0.completeRowCount)) } ?? []) + complete
        let messages = completeRows + partial
        messageLogCacheLock.withLock {
            messageLogParseCount += 1
            messageLogDecodedRowCount += complete.count + partial.count
            // A size mismatch means the file grew after the stat; leave the
            // cache untouched (any entry is re-validated on the next read)
            // so a concurrent reader's newer entry is not evicted.
            let baseByteCount = base?.completeByteCount ?? 0
            if let signature, signature.size == Int64(baseByteCount + data.count) {
                let limit = CachedMessageLog.checkpointByteCount
                let checkpoint = (base?.checkpoint ?? Data()) + data[..<completeEnd].suffix(limit)
                messageLogCache[path] = CachedMessageLog(
                    signature: signature,
                    messages: messages,
                    completeRowCount: completeRows.count,
                    completeByteCount: baseByteCount + (completeEnd - data.startIndex),
                    checkpoint: Data(checkpoint.suffix(limit))
                )
            }
        }
        return messages
    }

    private func decodeRows(_ data: Data) -> [TeamInboxMessage] {
        String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
            try? decoder.decode(TeamInboxMessage.self, from: Data($0.utf8))
        }
    }

    /// The bytes written since `cached` was decoded, or nil when the log must
    /// be read in full because it was replaced, truncated or rewritten.
    private func appendedData(
        at url: URL,
        signature: TeamFileSignature?,
        after cached: CachedMessageLog
    ) -> Data? {
        guard let signature,
              signature.device == cached.signature.device,
              signature.fileNumber == cached.signature.fileNumber,
              signature.size > Int64(cached.completeByteCount),
              cached.completeByteCount > 0,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let checkpoint = cached.checkpoint
        guard (try? handle.seek(toOffset: UInt64(cached.completeByteCount - checkpoint.count))) != nil,
              let data = try? handle.readToEnd(),
              data.starts(with: checkpoint) else { return nil }
        return Data(data.dropFirst(checkpoint.count))
    }

    public func unreadMessages(
        teamID: String,
        recipientWorktree: String,
        after lastSeenID: String?,
        priorities: Set<TeamInboxPriority>? = nil
    ) throws -> [TeamInboxMessage] {
        let allMessages = try messages(teamID: teamID)
        return unreadMessages(
            from: allMessages,
            recipientWorktree: recipientWorktree,
            after: lastSeenID,
            priorities: priorities
        )
    }

    func unreadMessages(
        from allMessages: [TeamInboxMessage],
        recipientWorktree: String,
        after lastSeenID: String?,
        priorities: Set<TeamInboxPriority>? = nil
    ) -> [TeamInboxMessage] {
        unreadMessages(
            from: allMessages,
            recipientWorktree: recipientWorktree,
            afterIndex: messageIndex(lastSeenID, in: allMessages),
            priorities: priorities
        )
    }

    private func unreadMessages(
        from allMessages: [TeamInboxMessage],
        recipientWorktree: String,
        afterIndex: Int?,
        priorities: Set<TeamInboxPriority>? = nil
    ) -> [TeamInboxMessage] {
        let candidates: ArraySlice<TeamInboxMessage>
        if let index = afterIndex {
            candidates = allMessages[allMessages.index(after: index)...]
        } else {
            candidates = allMessages[...]
        }
        return candidates.filter { message in
            guard message.to.worktree == recipientWorktree else { return false }
            if let priorities, !priorities.contains(message.priority) { return false }
            return true
        }
    }

    /// Returns every row this runtime agent may consume, preserving its
    /// relative inbox order while skipping rows reserved for other targets.
    /// Durable pending-gap IDs keep those skipped rows available.
    static func runtimeDeliverableMessages(
        _ messages: [TeamInboxMessage],
        runtime: String,
        agentID: String? = nil,
        acceptsUntargeted: Bool = true
    ) -> [TeamInboxMessage] {
        messages.filter {
            isDeliverable(
                $0,
                toRuntime: runtime,
                agentID: agentID,
                acceptsUntargeted: acceptsUntargeted
            )
        }
    }

    static func isDeliverable(
        _ message: TeamInboxMessage,
        toRuntime runtime: String,
        agentID: String? = nil,
        acceptsUntargeted: Bool = true
    ) -> Bool {
        if message.to.runtime == nil, message.to.agentID == nil {
            return acceptsUntargeted
        }
        guard message.to.runtime == nil || message.to.runtime == runtime else {
            return false
        }
        guard let targetedAgentID = message.to.agentID else { return true }
        return targetedAgentID == agentID
    }

    public func writeCursor(_ cursor: TeamInboxCursor, teamID: String) throws {
        let url = cursorURL(teamID: teamID, sessionID: cursor.sessionID)
        try ensureParentDirectory(for: url)
        let data = try encoder.encode(cursor)
        try PrivateFile.write(data, to: url, createsDirectory: false)
    }

    public func cursor(teamID: String, sessionID: String) throws -> TeamInboxCursor? {
        let url = cursorURL(teamID: teamID, sessionID: sessionID)
        guard let data = try dataIfFileExists(at: url) else { return nil }
        return try decoder.decode(TeamInboxCursor.self, from: data)
    }

    public func writeWorktreeWatermark(
        _ watermark: TeamInboxWorktreeWatermark,
        teamID: String
    ) throws {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: watermark.worktree) {
            let allMessages = try messages(teamID: teamID)
            if watermark.pendingBeforeWatermarkIDs == nil,
               let targetIndex = messageIndex(
                   watermark.lastDeliveredToAnySessionID,
                   in: allMessages
               ) {
                _ = try acknowledgeMessagesUnlocked(
                    teamID: teamID,
                    worktree: watermark.worktree,
                    messageIDs: allMessages[...targetIndex]
                        .filter { $0.to.worktree == watermark.worktree }
                        .map(\.id),
                    allMessages: allMessages
                )
                return
            }
            if try shouldWriteWorktreeWatermarkUnlocked(
                teamID: teamID,
                worktree: watermark.worktree,
                proposedID: watermark.lastDeliveredToAnySessionID,
                allowUnknownProposedID: true
            ) {
                try writeWorktreeWatermarkUnlocked(watermark, teamID: teamID)
            }
        }
    }

    public func worktreeWatermark(
        teamID: String,
        worktree: String
    ) throws -> TeamInboxWorktreeWatermark? {
        let url = watermarkURL(teamID: teamID, worktree: worktree)
        guard let data = try dataIfFileExists(at: url) else { return nil }
        return try decoder.decode(TeamInboxWorktreeWatermark.self, from: data)
    }

    /// Selects an unread snapshot while holding the same lock used by all
    /// shared-watermark writers. A committed watermark can therefore never
    /// refer to a row newer than the log snapshot used for this read.
    func worktreeUnreadSnapshot(
        teamID: String,
        recipientWorktree: String
    ) throws -> (messages: [TeamInboxMessage], throughID: String?) {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: recipientWorktree) {
            let watermark = try worktreeWatermark(
                teamID: teamID,
                worktree: recipientWorktree
            )
            let allMessages = try messages(teamID: teamID)
            let unread = pendingMessages(
                from: allMessages,
                recipientWorktree: recipientWorktree,
                watermark: watermark
            )
            return (unread, unread.last?.id)
        }
    }

    public func worktreePendingMessages(
        teamID: String,
        recipientWorktree: String
    ) throws -> [TeamInboxMessage] {
        let watermark = try worktreeWatermark(
            teamID: teamID,
            worktree: recipientWorktree
        )
        return pendingMessages(
            from: try messages(teamID: teamID),
            recipientWorktree: recipientWorktree,
            watermark: watermark
        )
    }

    /// Unread rows that match, for every worktree, in one pass over the log
    /// (TEAM-11.18). Leaves out a worktree whose watermark cannot be read.
    func pendingMessages(
        teamID: String,
        where matches: (TeamInboxMessage) -> Bool
    ) throws -> [TeamInboxMessage] {
        let recipients = Set(try messages(teamID: teamID).filter(matches).map(\.to.worktree))
        var watermarks: [String: TeamInboxWorktreeWatermark?] = [:]
        for worktree in recipients {
            do {
                watermarks.updateValue(try worktreeWatermark(teamID: teamID, worktree: worktree), forKey: worktree)
            } catch { continue }
        }
        // Read the log again after the watermarks. One that names a row newer
        // than the log in hand would make rows already read look unread.
        let allMessages = try messages(teamID: teamID)
        messageLogCacheLock.withLock { pendingScanCount += 1 }
        let watermarkIDs = Set(watermarks.values.compactMap { $0?.lastDeliveredToAnySessionID })
        var watermarkIndices: [String: Int] = [:]
        var candidates: [(index: Int, message: TeamInboxMessage)] = []
        for (index, message) in allMessages.enumerated() {
            if watermarkIDs.contains(message.id) { watermarkIndices[message.id] = index }
            if watermarks.keys.contains(message.to.worktree), matches(message) {
                candidates.append((index, message))
            }
        }
        let retainedIDs = watermarks.mapValues { Set($0?.pendingBeforeWatermarkIDs ?? []) }
        return candidates.compactMap { index, message in
            let watermarkID = watermarks[message.to.worktree]??.lastDeliveredToAnySessionID
            let floor = watermarkID.flatMap { watermarkIndices[$0] } ?? -1
            return index > floor || retainedIDs[message.to.worktree]?.contains(message.id) == true ? message : nil
        }
    }

    public func advanceRead(
        teamID: String,
        recipientWorktree: String,
        throughID: String
    ) throws {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: recipientWorktree) {
            let allMessages = try messages(teamID: teamID)
            guard let targetIndex = allMessages.lastIndex(where: { $0.id == throughID }) else {
                throw TeamInboxError.advanceTargetNotFound(throughID)
            }
            let target = allMessages[targetIndex]
            guard target.to.worktree == recipientWorktree else {
                throw TeamInboxError.advanceTargetNotAddressed(
                    messageID: throughID,
                    worktree: recipientWorktree
                )
            }

            _ = try acknowledgeMessagesUnlocked(
                teamID: teamID,
                worktree: recipientWorktree,
                messageIDs: allMessages[...targetIndex]
                    .filter { $0.to.worktree == recipientWorktree }
                    .map(\.id),
                allMessages: allMessages
            )
        }
    }

    /// Records accepted rows without discarding skipped rows targeted to a
    /// different runtime or exact agent. The watermark advances to the newest
    /// accepted row while skipped IDs stay as explicit pending gaps.
    @discardableResult
    public func acknowledgeMessages(
        teamID: String,
        worktree: String,
        messageIDs: [String]
    ) throws -> Bool {
        guard !messageIDs.isEmpty else { return false }
        return try withWorktreeWatermarkLock(teamID: teamID, worktree: worktree) {
            try acknowledgeMessagesUnlocked(
                teamID: teamID,
                worktree: worktree,
                messageIDs: messageIDs
            )
        }
    }

    /// Atomically selects a subset of pending messages for `worktree` and
    /// acknowledges them under the worktree watermark lock. Any unchosen
    /// pending rows (including earlier unconsumed `.wake` rows or rows
    /// targeted to another runtime/agent) remain retained in
    /// `pendingBeforeWatermarkIDs`. Rows currently reserved by an active
    /// native delivery pass are excluded so concurrent `userPromptSubmit`
    /// claims and native delivery never duplicate a row.
    public func claimPendingMessages(
        teamID: String,
        worktree: String,
        selecting select: ([TeamInboxMessage]) -> [TeamInboxMessage]
    ) throws -> [TeamInboxMessage] {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: worktree) {
            let allMessages = try messages(teamID: teamID)
            let current = try worktreeWatermark(teamID: teamID, worktree: worktree)
            let pending = pendingMessages(
                from: allMessages,
                recipientWorktree: worktree,
                watermark: current
            )
            let reserved = reservedMessageIDs(teamID: teamID, worktree: worktree)
            let available = reserved.isEmpty
                ? pending
                : pending.filter { !reserved.contains($0.id) }
            let chosen = select(available)
            guard !chosen.isEmpty else { return [] }
            let changed = try acknowledgeMessagesUnlocked(
                teamID: teamID,
                worktree: worktree,
                messageIDs: chosen.map(\.id),
                allMessages: allMessages,
                currentWatermark: current
            )
            return changed ? chosen : []
        }
    }

    /// Re-verifies under the worktree watermark lock which of `messageIDs`
    /// remain unacknowledged and unreserved, and marks those surviving IDs
    /// in-flight until `releasePendingReservation` runs. This keeps
    /// `TeamDeliveryPipeline` from duplicating rows that a simultaneous
    /// `userPromptSubmit` hook already claimed (or vice versa) without
    /// holding the file lock across async transport I/O.
    func reservePendingMessages(
        teamID: String,
        worktree: String,
        messageIDs: [String]
    ) throws -> (token: UUID, survivingIDs: Set<String>) {
        let token = UUID()
        guard !messageIDs.isEmpty else { return (token, []) }
        let key = deliveryReservationKey(teamID: teamID, worktree: worktree)
        let surviving: Set<String> = try withWorktreeWatermarkLock(teamID: teamID, worktree: worktree) {
            let allMessages = try messages(teamID: teamID)
            let current = try worktreeWatermark(teamID: teamID, worktree: worktree)
            let pendingIDs = Set(pendingMessages(
                from: allMessages,
                recipientWorktree: worktree,
                watermark: current
            ).map(\.id))
            return Self.deliveryReservationsGuard.withLock {
                var reserved: Set<String> = []
                if let entries = Self.deliveryReservations[key] {
                    for ids in entries.values { reserved.formUnion(ids) }
                }
                let matched = Set(messageIDs.filter { pendingIDs.contains($0) && !reserved.contains($0) })
                if !matched.isEmpty {
                    Self.deliveryReservations[key, default: [:]][token] = matched
                }
                return matched
            }
        }
        return (token, surviving)
    }

    func releasePendingReservation(
        teamID: String,
        worktree: String,
        token: UUID
    ) {
        let key = deliveryReservationKey(teamID: teamID, worktree: worktree)
        Self.deliveryReservationsGuard.withLock {
            guard var entries = Self.deliveryReservations[key] else { return }
            entries.removeValue(forKey: token)
            if entries.isEmpty {
                Self.deliveryReservations.removeValue(forKey: key)
            } else {
                Self.deliveryReservations[key] = entries
            }
        }
    }

    private func reservedMessageIDs(teamID: String, worktree: String) -> Set<String> {
        let key = deliveryReservationKey(teamID: teamID, worktree: worktree)
        return Self.deliveryReservationsGuard.withLock {
            guard let entries = Self.deliveryReservations[key] else { return [] }
            var reserved: Set<String> = []
            for ids in entries.values { reserved.formUnion(ids) }
            return reserved
        }
    }

    private func deliveryReservationKey(teamID: String, worktree: String) -> String {
        watermarkURL(teamID: teamID, worktree: worktree).standardizedFileURL.path
    }

    /// Reads the log once and chooses the later known append-order anchor for
    /// hook delivery. If a persisted non-nil anchor is absent from the
    /// retained log, preserve the legacy session-cursor fallback instead of
    /// guessing its former order.
    func hookUnreadMessages(
        teamID: String,
        recipientWorktree: String,
        sessionLastSeenID: String?
    ) throws -> (readPosition: String?, messages: [TeamInboxMessage]) {
        let watermark = try worktreeWatermark(
            teamID: teamID,
            worktree: recipientWorktree
        )
        let watermarkID = watermark?.lastDeliveredToAnySessionID
        let allMessages = try messages(teamID: teamID)
        let readPosition = effectiveHookReadPosition(
            sessionLastSeenID: sessionLastSeenID,
            watermarkID: watermarkID,
            messages: allMessages
        )
        return (
            readPosition.id,
            pendingMessages(
                from: allMessages,
                recipientWorktree: recipientWorktree,
                afterIndex: readPosition.index,
                retainedPendingIDs: Set(watermark?.pendingBeforeWatermarkIDs ?? [])
            )
        )
    }

    private func effectiveHookReadPosition(
        sessionLastSeenID: String?,
        watermarkID: String?,
        messages: [TeamInboxMessage]
    ) -> (id: String?, index: Int?) {
        let sessionIndex = messageIndex(sessionLastSeenID, in: messages)
        if sessionLastSeenID != nil, sessionIndex == nil {
            return (sessionLastSeenID, nil)
        }

        let watermarkIndex = messageIndex(watermarkID, in: messages)
        if watermarkID != nil, watermarkIndex == nil {
            return (sessionLastSeenID, sessionIndex)
        }

        if (watermarkIndex ?? -1) > (sessionIndex ?? -1) {
            return (watermarkID, watermarkIndex)
        }
        return (sessionLastSeenID, sessionIndex)
    }

    @discardableResult
    public func compareAndAdvanceWorktreeWatermark(
        teamID: String,
        worktree: String,
        to proposedMessageID: String
    ) throws -> Bool {
        try withWorktreeWatermarkLock(teamID: teamID, worktree: worktree) {
            let allMessages = try messages(teamID: teamID)
            guard let targetIndex = messageIndex(proposedMessageID, in: allMessages) else {
                return false
            }
            return try acknowledgeMessagesUnlocked(
                teamID: teamID,
                worktree: worktree,
                messageIDs: allMessages[...targetIndex]
                    .filter { $0.to.worktree == worktree }
                    .map(\.id),
                allMessages: allMessages
            )
        }
    }

    private func messageIndex(
        _ messageID: String?,
        in messages: [TeamInboxMessage]
    ) -> Int? {
        guard let messageID else { return nil }
        return messages.lastIndex(where: { $0.id == messageID })
    }

    private func pendingMessages(
        from allMessages: [TeamInboxMessage],
        recipientWorktree: String,
        watermark: TeamInboxWorktreeWatermark?
    ) -> [TeamInboxMessage] {
        pendingMessages(
            from: allMessages,
            recipientWorktree: recipientWorktree,
            afterIndex: messageIndex(watermark?.lastDeliveredToAnySessionID, in: allMessages),
            retainedPendingIDs: Set(watermark?.pendingBeforeWatermarkIDs ?? [])
        )
    }

    private func pendingMessages(
        from allMessages: [TeamInboxMessage],
        recipientWorktree: String,
        afterIndex: Int?,
        retainedPendingIDs: Set<String>
    ) -> [TeamInboxMessage] {
        messageLogCacheLock.withLock { pendingScanCount += 1 }
        let floor = afterIndex ?? -1
        return allMessages.enumerated().compactMap { index, message in
            guard message.to.worktree == recipientWorktree,
                  retainedPendingIDs.contains(message.id) || index > floor else {
                return nil
            }
            return message
        }
    }

    private func acknowledgeMessagesUnlocked(
        teamID: String,
        worktree: String,
        messageIDs: [String],
        allMessages suppliedMessages: [TeamInboxMessage]? = nil,
        currentWatermark suppliedWatermark: TeamInboxWorktreeWatermark? = nil
    ) throws -> Bool {
        let allMessages = try suppliedMessages ?? messages(teamID: teamID)
        let current = try suppliedWatermark ?? worktreeWatermark(
            teamID: teamID,
            worktree: worktree
        )
        let requested = Set(messageIDs)
        // Last occurrence wins, matching `messageIndex(_:in:)`.
        var lastIndexByID: [String: Int] = [:]
        lastIndexByID.reserveCapacity(allMessages.count)
        for (index, message) in allMessages.enumerated() {
            lastIndexByID[message.id] = index
        }
        for id in requested {
            guard let index = lastIndexByID[id] else {
                throw TeamInboxError.advanceTargetNotFound(id)
            }
            guard allMessages[index].to.worktree == worktree else {
                throw TeamInboxError.advanceTargetNotAddressed(
                    messageID: id,
                    worktree: worktree
                )
            }
        }

        let currentIndex = current?.lastDeliveredToAnySessionID.flatMap { lastIndexByID[$0] }
        var retainedPending = Set(current?.pendingBeforeWatermarkIDs ?? [])
        retainedPending.subtract(requested)

        let newestRequestedIndex = requested.compactMap {
            lastIndexByID[$0]
        }.filter { $0 > (currentIndex ?? -1) }.max()
        var watermarkID = current?.lastDeliveredToAnySessionID
        if let newestRequestedIndex {
            let start = (currentIndex ?? -1) + 1
            if start <= newestRequestedIndex {
                for message in allMessages[start...newestRequestedIndex]
                    where message.to.worktree == worktree && !requested.contains(message.id) {
                    retainedPending.insert(message.id)
                }
            }
            watermarkID = allMessages[newestRequestedIndex].id
        }

        let orderedPending = allMessages.compactMap { message in
            retainedPending.contains(message.id) ? message.id : nil
        }
        let updated = TeamInboxWorktreeWatermark(
            worktree: worktree,
            lastDeliveredToAnySessionID: watermarkID,
            pendingBeforeWatermarkIDs: orderedPending.isEmpty ? nil : orderedPending
        )
        guard updated != current else { return false }
        try writeWorktreeWatermarkUnlocked(updated, teamID: teamID)
        return true
    }

    private func shouldWriteWorktreeWatermarkUnlocked(
        teamID: String,
        worktree: String,
        proposedID: String?,
        allowUnknownProposedID: Bool
    ) throws -> Bool {
        let currentID = try worktreeWatermark(
            teamID: teamID,
            worktree: worktree
        )?.lastDeliveredToAnySessionID
        guard currentID != proposedID else {
            return false
        }
        guard let currentID else {
            return true
        }
        guard let proposedID else {
            return false
        }

        let messages = try messages(teamID: teamID)
        guard let proposedIndex = messages.lastIndex(where: { $0.id == proposedID }) else {
            return allowUnknownProposedID
        }
        guard let currentIndex = messages.lastIndex(where: { $0.id == currentID }) else {
            return true
        }
        return proposedIndex > currentIndex
    }

    private func writeWorktreeWatermarkUnlocked(
        _ watermark: TeamInboxWorktreeWatermark,
        teamID: String
    ) throws {
        let url = watermarkURL(teamID: teamID, worktree: watermark.worktree)
        try ensureParentDirectory(for: url)
        let data = try encoder.encode(watermark)
        try PrivateFile.write(data, to: url, createsDirectory: false)
    }

    private func append(_ message: TeamInboxMessage, teamID: String) throws {
        let url = messagesURL(teamID: teamID)
        try ensureParentDirectory(for: url)
        var data = try encoder.encode(message)
        data.append(0x0A)
        let fd = try openForAppend(at: url.path)
        defer { _ = close(fd) }
        // O_APPEND protects one write, but a short write can split a record.
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw currentPOSIXError() }
        }
        try writeAll(data, to: fd)
    }

    private func dataIfFileExists(at url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain &&
                  error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }

    private func openForAppend(at path: String) throws -> Int32 {
        let permissions = S_IRUSR | S_IWUSR
        #if canImport(Darwin)
        let fd = GrafttyPOSIX.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, permissions)
        #elseif canImport(Glibc)
        let fd = Glibc.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(permissions))
        #else
        #error("Unsupported platform")
        #endif
        guard fd >= 0 else { throw currentPOSIXError() }
        do {
            try PrivateFile.restrictRegularFile(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func withWorktreeWatermarkLock<T>(
        teamID: String,
        worktree: String,
        _ body: () throws -> T
    ) throws -> T {
        let deadline = Date().addingTimeInterval(watermarkLockTimeout)
        let url = worktreeWatermarkLockURL(teamID: teamID, worktree: worktree)
        let processLock = Self.worktreeWatermarkProcessLock(for: url)
        guard processLock.lock(before: deadline) else {
            throw TeamInboxError.watermarkLockTimeout
        }
        defer { processLock.unlock() }

        try ensureParentDirectory(for: url)
        let permissions = S_IRUSR | S_IWUSR
        #if canImport(Darwin)
        let fd = GrafttyPOSIX.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, permissions)
        #elseif canImport(Glibc)
        let fd = Glibc.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(permissions))
        #else
        #error("Unsupported platform")
        #endif
        guard fd >= 0 else { throw currentPOSIXError() }
        defer { close(fd) }

        try PrivateFile.restrictRegularFile(fd)
        try acquireRecordLock(fd: fd, deadline: deadline)
        #if canImport(Darwin)
        defer { _ = GrafttyPOSIX.lockf(fd, F_ULOCK, 0) }
        #elseif canImport(Glibc)
        defer { _ = Glibc.lockf(fd, F_ULOCK, 0) }
        #endif
        return try body()
    }

    /// TEAM-11.6: non-blocking `F_TLOCK` in a short retry loop instead of
    /// an unbounded `F_LOCK`, so a stuck or convoying lock holder can
    /// delay a caller by at most `watermarkLockTimeout`.
    private func acquireRecordLock(fd: Int32, deadline: Date) throws {
        while true {
            #if canImport(Darwin)
            let result = GrafttyPOSIX.lockf(fd, F_TLOCK, 0)
            #elseif canImport(Glibc)
            let result = Glibc.lockf(fd, F_TLOCK, 0)
            #endif
            if result == 0 { return }
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EACCES else {
                throw currentPOSIXError()
            }
            guard Date() < deadline else {
                throw TeamInboxError.watermarkLockTimeout
            }
            usleep(10_000)
        }
    }

    private static func worktreeWatermarkProcessLock(for url: URL) -> NSLock {
        let key = url.standardizedFileURL.path
        worktreeWatermarkProcessLocksGuard.lock()
        defer { worktreeWatermarkProcessLocksGuard.unlock() }
        if let lock = worktreeWatermarkProcessLocks[key] {
            return lock
        }
        let lock = NSLock()
        worktreeWatermarkProcessLocks[key] = lock
        return lock
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                #if canImport(Darwin)
                let written = GrafttyPOSIX.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                #elseif canImport(Glibc)
                let written = Glibc.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                #endif
                if written < 0 {
                    if errno == EINTR { continue }
                    throw currentPOSIXError()
                }
                guard written > 0 else { throw POSIXError(.EIO) }
                offset += written
            }
        }
    }

    private func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func messagesURL(teamID: String) -> URL {
        Self.messagesURLFor(rootDirectory: rootDirectory, teamID: teamID)
    }

    /// Static helper used by `TeamInboxObserver` so the FSEvents tail
    /// computes the same path as the writer without needing a live
    /// `TeamInbox` instance reference. Mirrors the directory layout
    /// `<rootDirectory>/<sanitized-teamID>/messages.jsonl` produced by
    /// `appendMessage` / `messages(teamID:)`.
    public static func messagesURLFor(rootDirectory: URL, teamID: String) -> URL {
        rootDirectory
            .appendingPathComponent(fileComponent(teamID), isDirectory: true)
            .appendingPathComponent("messages.jsonl")
    }

    private func cursorURL(teamID: String, sessionID: String) -> URL {
        teamDirectory(teamID: teamID)
            .appendingPathComponent("cursors", isDirectory: true)
            .appendingPathComponent(Self.fileComponent(sessionID) + ".json")
    }

    private func watermarkURL(teamID: String, worktree: String) -> URL {
        teamDirectory(teamID: teamID)
            .appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent(Self.fileComponent(worktree) + ".json")
    }

    private func worktreeWatermarkLockURL(teamID: String, worktree: String) -> URL {
        teamDirectory(teamID: teamID)
            .appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent(Self.fileComponent(worktree) + ".lock")
    }

    private func teamDirectory(teamID: String) -> URL {
        rootDirectory.appendingPathComponent(Self.fileComponent(teamID), isDirectory: true)
    }

    private func ensureParentDirectory(for url: URL) throws {
        try PrivateFile.ensureDirectory(at: rootDirectory)
        try PrivateFile.createDirectories(at: url.deletingLastPathComponent())
    }

    /// Sanitizes an arbitrary string so it can be safely used as a single
    /// filesystem path component. Replaces any character outside
    /// `[A-Za-z0-9._-]` with `_`. Used by every Teams subsystem that maps
    /// `teamID`/`sessionID`/`worktree` into a directory or filename — keeps
    /// path-separator characters in those identifiers from escaping the
    /// team subtree.
    public static func fileComponent(_ raw: String) -> String {
        var result = ""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", ".", "_", "-":
                result.unicodeScalars.append(scalar)
            default:
                result.append("_")
            }
        }
        return result.isEmpty ? "_" : result
    }

    public static func defaultID() -> String {
        let micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        return "\(String(format: "%016lld", micros))-\(UUID().uuidString)"
    }
}
