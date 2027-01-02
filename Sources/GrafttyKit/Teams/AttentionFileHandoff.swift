#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import GrafttyProtocol

public enum AttentionFileStopAction: Equatable, Sendable {
    case requestRecap
    case queued
}

public struct AttentionFileStopEvent: Codable, Sendable {
    public let worktree: String
    public let agentID: String?
    public let runtime: TeamHookRuntime
    public let sessionID: String?
    public let paneSessionName: String?
    public let recap: AttentionRecap?
    public let stoppedAt: Date
    public var recapReportedAt: Date? = nil
    public var turnID: String? = nil
    // Optional so stop files queued by older CLIs remain readable.
    public var subagentsRunning: Bool? = nil
    public var finalMessage: AgentFinalMessage? = nil
    public var agentsInFlight: Bool? = nil
}

/// The CLI publishes this independently of the provider's eventual Stop.
public struct AttentionFileRecapEvent: Codable, Sendable, Equatable {
    public let worktree: String
    public let agentID: String
    public let recap: AttentionRecap
    public let reportedAt: Date
}

public struct AttentionFileProgressEvent: Codable, Sendable {
    public let worktree: String
    public let agentID: String?
    public let runtime: TeamHookRuntime
    public let sessionID: String?
    public let progressedAt: Date
    public let userInput: WorktreeHistory.UserInput?
    // Optional so older CLIs and transcript-only input remain readable.
    public var paneSessionName: String? = nil
    public var hookEvent: TeamHookEvent? = nil
    public var attentionReason: AgentHookAttentionReason? = nil
    /// Prompt attribution for Mac direct shells, which have no zmx session.
    public var inputPaneSessionName: String? = nil
    public var toolCall: String? = nil

    public var endedPrompts: AgentPromptEnd {
        AgentHookAttentionTransition.endedPrompts(event: hookEvent, toolCall: toolCall)
    }

    public var clearsAttention: Bool {
        guard let hookEvent else { return true }
        return AgentHookAttentionTransition.action(event: hookEvent, reason: attentionReason) == .clear
    }
}

public struct AttentionFileResponseEvent: Codable, Sendable {
    public let worktree: String
    public let response: WorktreeHistory.AgentResponse
}

/// Raises or ends prompts and nothing else. A child hook must never update the parent’s liveness, turn or inbox.
public struct AttentionFilePromptEvent: Codable, Sendable {
    public let request: TeamHookRequest
    public let occurredAt: Date

    var isValid: Bool {
        guard !request.callerWorktree.isEmpty else { return false }
        guard let subagentID = request.subagentID else {
            return request.attentionReason != nil || request.endsPrompts == true
        }
        return request.runtime == .claude && !subagentID.isEmpty
    }
}

public enum AttentionFileActivityEvent: Sendable {
    case prompt(AttentionFilePromptEvent)
    case recap(AttentionFileRecapEvent)
    case stop(AttentionFileStopEvent)
    case progress(AttentionFileProgressEvent)
    case response(AttentionFileResponseEvent)

    public var worktreePath: String {
        switch self {
        case .prompt(let event): event.request.callerWorktree
        case .recap(let event): event.worktree
        case .stop(let event): event.worktree
        case .progress(let event): event.worktree
        case .response(let event): event.worktree
        }
    }

    public var publishesContextSnapshot: Bool {
        switch self {
        case .recap, .stop: true
        case .prompt, .response: false
        case .progress(let event): event.hookEvent == .sessionStart || event.hookEvent == .userPromptSubmit
        }
    }

    var occurredAt: Date {
        switch self {
        case .prompt(let event): event.occurredAt
        case .recap(let event): event.reportedAt
        case .stop(let event): event.stoppedAt
        case .progress(let event): event.progressedAt
        case .response(let event): Date(timeIntervalSinceReferenceDate: event.response.timestamp)
        }
    }
}

/// How far a drain of the waiting agent events got.
public enum AttentionDrainOutcome: Sendable, Equatable {
    /// Some waiting events may be missing from the state in memory.
    case readFailed
    /// The state in memory has every event, but the files stay for a retry.
    case saveFailed
    case saved
}

/// Prompts applied from files that stay for a retry of the save. Nothing may report
/// that a prompt ended, so applying its file again would reopen it.
public struct AppliedPromptFiles {
    private var files: Set<URL> = []

    public init() {}

    public mutating func unapplied(_ events: [AttentionFileActivityEvent], from sources: [URL]) -> [AttentionFileActivityEvent] {
        zip(events, sources).compactMap { event, file in
            guard case .prompt = event else { return event }
            return files.insert(file).inserted ? event : nil
        }
    }

    public mutating func forget(_ removed: [URL]) { files.subtract(removed) }
}

public enum AttentionFileHandoffError: Error, Equatable {
    case unsafeDirectory
    case invalidRecap
    case contextUnavailable
    case unverifiedContextHost
}

/// A read-only brief and capability receipt from the host that owns this worktree.
public struct WorktreeContextSnapshot: Codable, Sendable, Equatable {
    public let version: Int
    public let worktree: String
    public let brief: WorktreeBrief?
    public let emoji: String?
    public let iconDescription: String?
    public let hostPID: Int32
    public let hostStart: Int64
}

/// Transfers Attention and provider hook activity through files writable by
/// a sandboxed agent. Team and worktree commands keep using the control socket.
public struct AttentionFileHandoff: Sendable {
    public static var defaultRootDirectory: URL {
        rootDirectory(environment: ProcessInfo.processInfo.environment)
    }

    public static func rootDirectory(environment: [String: String]) -> URL {
        if let path = environment["GRAFTTY_ATTENTION_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return LocalIPC.runtimeDirectory(environment: environment)
            .appendingPathComponent("attention", isDirectory: true)
    }

    private static let reportLimit = 131_072
    /// JSON can take six bytes for one byte of the final message.
    private static let stopLimit = reportLimit + 6 * AgentFinalMessage.maximumBytes
    private static let contextLimit = 262_144
    public let rootDirectory: URL

    public init(rootDirectory: URL = defaultRootDirectory) {
        self.rootDirectory = rootDirectory
    }

    private static let contextWrites = DispatchQueue(label: "com.graftty.context-publication", qos: .userInitiated)
    private static let hostIdentity: (pid: Int32, start: Int64)? = {
        let pid = ProcessInfo.processInfo.processIdentifier
        return ProcessIdentityReader.startTimeMicroseconds(ofPID: pid).map { (pid, $0) }
    }()
    private static let contextCache = ContextSnapshotCache()

    /// Atomic and unchanged-content aware so the observer does not trigger itself forever.
    public func publishContext(_ brief: WorktreeBrief?, worktree: String, emoji: String?, iconDescription: String? = nil,
                               initializing: Bool = false) throws {
        try Self.contextWrites.sync {
            try writeContext(brief, worktree: worktree, emoji: emoji, iconDescription: iconDescription,
                             initializing: initializing)
        }
    }

    /// Preserve admission order with synchronous socket updates. The main actor
    /// can enqueue the current brief without doing file I/O while applying a batch.
    public func enqueueContext(_ brief: WorktreeBrief?, worktree: String, emoji: String?, iconDescription: String?) {
        Self.contextWrites.async {
            try? writeContext(brief, worktree: worktree, emoji: emoji, iconDescription: iconDescription,
                              initializing: false)
        }
    }

    public static func finishContextWrites() async {
        await withCheckedContinuation { continuation in
            contextWrites.async { continuation.resume() }
        }
    }

    public func finishContextWrites() async {
        await Self.finishContextWrites()
    }

    private func writeContext(_ brief: WorktreeBrief?, worktree: String, emoji: String?, iconDescription: String?,
                              initializing: Bool) throws {
        guard let identity = Self.hostIdentity else {
            throw AttentionFileHandoffError.contextUnavailable
        }
        let snapshot = WorktreeContextSnapshot(version: 1, worktree: worktree, brief: brief, emoji: emoji,
                                               iconDescription: iconDescription, hostPID: identity.pid, hostStart: identity.start)
        let url = contextURL(worktree: worktree)
        try ensureDirectory()
        try ensureDirectory(contextsDirectory)
        let fileIdentity = ContextSnapshotCache.fileIdentity(at: url)
        var previous: WorktreeContextSnapshot?
        if let fileIdentity, let cached = Self.contextCache.snapshot(for: url, matching: fileIdentity) {
            previous = cached
        } else if fileIdentity != nil,
                  let data = try? read(url, limit: Self.contextLimit),
                  let decoded = try? JSONDecoder().decode(WorktreeContextSnapshot.self, from: data) {
            previous = decoded
            if let fileIdentity {
                Self.contextCache.store(decoded, identity: fileIdentity, for: url)
            }
        }
        if let previous {
            // A launch snapshot captured before a live update can run later.
            if initializing, previous.hostPID == identity.pid, previous.hostStart == identity.start { return }
            if previous == snapshot { return }
        }
        do {
            try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            if let writtenIdentity = ContextSnapshotCache.fileIdentity(at: url) {
                Self.contextCache.store(snapshot, identity: writtenIdentity, for: url)
            } else {
                Self.contextCache.remove(for: url)
            }
        } catch {
            Self.contextCache.remove(for: url)
            throw error
        }
    }

    public static func contextReadMessage(for error: Error) -> String {
        switch error {
        case AttentionFileHandoffError.unverifiedContextHost:
            return "cannot verify the context snapshot’s host process. Check that the host is running and its process is visible to this command."
        case AttentionFileHandoffError.unsafeDirectory:
            return "the context handoff directory must be private and owned by the current user"
        default:
            return "no readable context snapshot for this worktree. Check that the owning host is running and uses the same runtime directory."
        }
    }

    public func context(worktree: String,
                        isCurrentHost: (Int32, Int64) -> Bool = { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) == $1 }) throws -> WorktreeContextSnapshot {
        try ensureDirectory()
        let decoder = JSONDecoder()
        var failure = AttentionFileHandoffError.contextUnavailable
        for url in [contextURL(worktree: worktree), legacyContextURL(worktree: worktree)] {
            guard let data = try? read(url, limit: Self.contextLimit),
                  let snapshot = try? decoder.decode(WorktreeContextSnapshot.self, from: data),
                  snapshot.version == 1, snapshot.worktree == worktree else { continue }
            guard isCurrentHost(snapshot.hostPID, snapshot.hostStart) else {
                failure = .unverifiedContextHost
                continue
            }
            return snapshot
        }
        throw failure
    }

    private var contextsDirectory: URL {
        rootDirectory.appendingPathComponent("contexts", isDirectory: true)
    }

    func contextURL(worktree: String) -> URL {
        contextsDirectory.appendingPathComponent("context-\(key(for: worktree)).json")
    }

    private func legacyContextURL(worktree: String) -> URL {
        rootDirectory.appendingPathComponent("context-\(key(for: worktree)).json")
    }

    /// A successful first command can still be waiting for the host's next drain.
    public func hasQueuedContextInitialization(worktree: String, agentID: String) throws -> Bool {
        try ensureDirectory()
        let files = try FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        for file in files where file.lastPathComponent.hasPrefix("recap-") && file.pathExtension == "json" {
            guard let data = try? read(file, limit: Self.reportLimit),
                  let event = try? decoder.decode(AttentionFileRecapEvent.self, from: data),
                  event.worktree == worktree, event.agentID == agentID, event.recap.isValid else { continue }
            if let update = event.recap.contextUpdate {
                if update.purpose != nil && update.now != nil { return true }
            } else { return true }
        }
        return false
    }

    public func stage(_ recap: AttentionRecap, worktree: String, agentID: String) throws {
        guard recap.isValid, !worktree.isEmpty, !agentID.isEmpty else {
            throw AttentionFileHandoffError.invalidRecap
        }
        try ensureDirectory()
        let lease = try ExclusiveFileLock(url: rootDirectory.appendingPathComponent(".handoff.lock"))
        defer { withExtendedLifetime(lease) {} }
        let data = try JSONEncoder().encode(recap)
        try data.write(to: reportURL(worktree: worktree, agentID: agentID), options: .atomic)
    }

    /// Publish the brief now and retain the full report as the current turn's
    /// receipt. Stop verifies it and attaches `need` to completion attention.
    public func publish(_ recap: AttentionRecap, worktree: String, agentID: String) throws {
        guard recap.isValid, !worktree.isEmpty, !agentID.isEmpty else {
            throw AttentionFileHandoffError.invalidRecap
        }
        try ensureDirectory()
        let lease = try ExclusiveFileLock(url: rootDirectory.appendingPathComponent(".handoff.lock"))
        defer { withExtendedLifetime(lease) {} }
        let event = AttentionFileRecapEvent(worktree: worktree, agentID: agentID, recap: recap, reportedAt: Date())
        let data = try JSONEncoder().encode(event)
        let name = "recap-\(UUID().uuidString).json"
        // Commit the receipt only after the publication event is durable. If
        // writing the receipt fails, Stop can still request its fallback.
        try data.write(to: rootDirectory.appendingPathComponent(name), options: .atomic)
        try data.write(to: reportURL(worktree: worktree, agentID: agentID), options: .atomic)
    }

    /// Read-only transport fallback. A report remains readable even if the
    /// directory can no longer accept the completion event.
    public func publishedReport(worktree: String, agentID: String) -> AttentionFileRecapEvent? {
        guard (try? ensureDirectory()) != nil,
              let data = try? read(reportURL(worktree: worktree, agentID: agentID), limit: Self.reportLimit),
              let report = try? JSONDecoder().decode(AttentionFileRecapEvent.self, from: data),
              report.worktree == worktree, report.agentID == agentID, report.recap.isValid else { return nil }
        return report
    }

    private func requirementURL(_ worktree: String, _ agentID: String) -> URL {
        rootDirectory.appendingPathComponent("required-\(key(for: worktree + "\0" + agentID)).txt")
    }

    private func confirmationURL(_ worktree: String, _ agentID: String) -> URL {
        rootDirectory.appendingPathComponent("confirmed-\(key(for: worktree + "\0" + agentID)).txt")
    }

    /// Successful edits and explicit assignment completion survive separate hook
    /// processes. A new prompt discards evidence from an interrupted turn.
    public func requireContext(worktree: String, agentID: String) throws {
        try ensureDirectory()
        let lease = try ExclusiveFileLock(url: rootDirectory.appendingPathComponent(".handoff.lock"))
        defer { withExtendedLifetime(lease) {} }
        try Data(UUID().uuidString.utf8).write(to: requirementURL(worktree, agentID), options: .atomic)
    }

    public func requiresContext(worktree: String, agentID: String) -> Bool {
        requirementID(worktree: worktree, agentID: agentID) != nil
    }

    public func requirementID(worktree: String, agentID: String) -> UUID? {
        readText(requirementURL(worktree, agentID), limit: 36).flatMap(UUID.init(uuidString:))
    }

    func confirmedAt(worktree: String, agentID: String) -> Double? {
        readText(confirmationURL(worktree, agentID), limit: 64).flatMap(Double.init)
    }

    private func completeCheck(worktree: String, agentID: String, reportedAt: Date?) {
        try? FileManager.default.removeItem(at: requirementURL(worktree, agentID))
        recordConfirmation(worktree: worktree, agentID: agentID, reportedAt: reportedAt)
    }

    private func recordConfirmation(worktree: String, agentID: String, reportedAt: Date?) {
        if let reportedAt, reportedAt.timeIntervalSinceReferenceDate > (confirmedAt(worktree: worktree, agentID: agentID) ?? -.infinity) {
            try? Data(String(reportedAt.timeIntervalSinceReferenceDate).utf8)
                .write(to: confirmationURL(worktree, agentID), options: .atomic)
        }
    }

    /// A socket completion must also retire its matching file receipt. Never
    /// delete a newer report that arrived while the socket request was running.
    public func acknowledgeSocketStop(worktree: String, agentID: String?, sessionID: String?,
                                      turnID: String?, reportedAt: Date?, subagentsRunning: Bool = false,
                                      agentsInFlight: Bool? = nil, requirementID: UUID? = nil) throws {
        try ensureDirectory()
        let lease = try ExclusiveFileLock(url: rootDirectory.appendingPathComponent(".handoff.lock"))
        defer { withExtendedLifetime(lease) {} }
        if let agentID, let reportedAt,
           publishedReport(worktree: worktree, agentID: agentID)?.reportedAt == reportedAt {
            try FileManager.default.removeItem(at: reportURL(worktree: worktree, agentID: agentID))
        }
        if let agentID {
            recordConfirmation(worktree: worktree, agentID: agentID, reportedAt: reportedAt)
            // A later tool or prompt may have replaced the marker during the round trip.
            guard self.requirementID(worktree: worktree, agentID: agentID) == requirementID else { return }
            if requirementID != nil { try? FileManager.default.removeItem(at: requirementURL(worktree, agentID)) }
        }
        if agentID != nil || sessionID != nil || turnID != nil {
            try Data(Self.completedTurn(turnID, subagentsRunning: subagentsRunning, agentsInFlight: agentsInFlight).utf8).write(
                to: markerURL(worktree: worktree, agentID: agentID, sessionID: sessionID), options: .atomic)
        }
    }

    public func stop(
        worktree: String,
        agentID: String?,
        runtime: TeamHookRuntime,
        sessionID: String?,
        paneSessionName: String?,
        stopHookActive: Bool,
        turnID: String? = nil,
        subagentsRunning: Bool = false,
        agentsInFlight: Bool? = nil,
        stoppedAt: Date = Date(),
        finalMessage: AgentFinalMessage? = nil
    ) throws -> AttentionFileStopAction {
        try ensureDirectory()
        let lease = try ExclusiveFileLock(url: rootDirectory.appendingPathComponent(".handoff.lock"))
        defer { withExtendedLifetime(lease) {} }
        let marker = agentID != nil || sessionID != nil || turnID != nil
            ? markerURL(worktree: worktree, agentID: agentID, sessionID: sessionID) : nil
        let completedTurn = Self.completedTurn(turnID, subagentsRunning: subagentsRunning, agentsInFlight: agentsInFlight)
        if let marker, readText(marker, limit: 65_536) == completedTurn {
            return .queued
        }
        if let agentID {
            let receipt = publishedURL(worktree: worktree, agentID: agentID)
            if let timestamp = readText(receipt, limit: 128),
               let reportedAt = TimeInterval(timestamp),
               (0..<600).contains(Date().timeIntervalSince1970 - reportedAt) {
                completeCheck(worktree: worktree, agentID: agentID, reportedAt: Date(timeIntervalSince1970: reportedAt))
                if let marker { try? Data(completedTurn.utf8).write(to: marker, options: .atomic) }
                try? FileManager.default.removeItem(at: receipt)
                return .queued
            }
            try? FileManager.default.removeItem(at: receipt)
        }
        let report = agentID.map { reportURL(worktree: worktree, agentID: $0) }
        let data = report.flatMap { try? read($0, limit: Self.reportLimit) }
        let published = data.flatMap { try? JSONDecoder().decode(AttentionFileRecapEvent.self, from: $0) }
        // Raw recap files were staged by older CLIs. Keep accepting those.
        let recap = published?.recap ?? data.flatMap { try? JSONDecoder().decode(AttentionRecap.self, from: $0) }
        if recap == nil, let agentID, !agentID.isEmpty, !stopHookActive, runtime != .antigravity {
            let confirmed = confirmedAt(worktree: worktree, agentID: agentID)
            if requiresContext(worktree: worktree, agentID: agentID)
                || ContextReporting.required(brief: try? context(worktree: worktree).brief, confirmedAt: confirmed, now: stoppedAt) {
                let answer = answerURL(worktree: worktree, agentID: agentID)
                try? FileManager.default.removeItem(at: answer)
                if let finalMessage { try? JSONEncoder().encode(finalMessage).write(to: answer, options: .atomic) }
                return .requestRecap
            }
        }
        // After a correction, the last reply may only confirm the context update.
        let answer = agentID.map { answerURL(worktree: worktree, agentID: $0) }
        let earlier = stopHookActive ? answer.flatMap { try? read($0, limit: Self.stopLimit) }
            .flatMap { try? JSONDecoder().decode(AgentFinalMessage.self, from: $0) } : nil
        let finalMessage = [finalMessage, earlier].compactMap { $0 }.max { $0.text.utf8.count < $1.text.utf8.count }
        let event = AttentionFileStopEvent(
            worktree: worktree,
            agentID: agentID,
            runtime: runtime,
            sessionID: sessionID,
            paneSessionName: paneSessionName,
            recap: recap,
            stoppedAt: stoppedAt,
            recapReportedAt: published?.reportedAt,
            turnID: turnID,
            subagentsRunning: subagentsRunning ? true : nil,
            finalMessage: finalMessage,
            agentsInFlight: agentsInFlight
        )
        try enqueueStop(event)
        if let agentID { completeCheck(worktree: worktree, agentID: agentID, reportedAt: published?.reportedAt) }
        if let marker { try? Data(completedTurn.utf8).write(to: marker, options: .atomic) }
        for receipt in [report, answer].compactMap({ $0 }) { try? FileManager.default.removeItem(at: receipt) }
        return .queued
    }

    /// Queue both raises and clears alongside Stop so a restart cannot
    /// reorder an offline permission with its online completion.
    @discardableResult
    public func prompt(_ request: TeamHookRequest, at date: Date = Date()) throws -> URL {
        let event = AttentionFilePromptEvent(request: request, occurredAt: date)
        guard event.isValid else { throw AttentionFileHandoffError.invalidRecap }
        try ensureDirectory()
        let data = try JSONEncoder().encode(event)
        guard data.count <= 65_536 else { throw AttentionFileHandoffError.invalidRecap }
        let file = rootDirectory.appendingPathComponent("subagent-\(UUID().uuidString).json")
        try data.write(to: file, options: .atomic)
        return file
    }

    /// Turn-start hooks use this path because a sandboxed agent may be
    /// unable to reach the control socket that clears its prior stopped card.
    public func progress(
        worktree: String,
        agentID: String?,
        runtime: TeamHookRuntime,
        sessionID: String?,
        progressedAt: Date = Date(),
        userPrompt: String? = nil,
        startsTurn: Bool = false,
        paneSessionName: String? = nil,
        hookEvent: TeamHookEvent? = nil,
        attentionReason: AgentHookAttentionReason? = nil,
        inputPaneSessionName: String? = nil,
        toolCall: String? = nil
    ) throws {
        guard !worktree.isEmpty else { throw AttentionFileHandoffError.invalidRecap }
        try ensureDirectory()
        let lease = try ExclusiveFileLock(url: rootDirectory.appendingPathComponent(".handoff.lock"))
        defer { withExtendedLifetime(lease) {} }
        if startsTurn {
            var receipts = [markerURL(worktree: worktree, agentID: agentID, sessionID: sessionID)]
            if let agentID {
                receipts += [requirementURL(worktree, agentID), reportURL(worktree: worktree, agentID: agentID),
                             publishedURL(worktree: worktree, agentID: agentID), answerURL(worktree: worktree, agentID: agentID)]
            }
            for url in receipts where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        var event = AttentionFileProgressEvent(
            worktree: worktree, agentID: agentID, runtime: runtime,
            sessionID: sessionID, progressedAt: progressedAt,
            userInput: userPrompt.map { .init(text: $0, at: progressedAt, runtime: runtime.rawValue) },
            paneSessionName: paneSessionName, hookEvent: hookEvent, attentionReason: attentionReason,
            inputPaneSessionName: inputPaneSessionName
        )
        event.toolCall = toolCall
        let micros = Int64(progressedAt.timeIntervalSince1970 * 1_000_000)
        let name = "progress-\(micros)-\(UUID().uuidString).json"
        try JSONEncoder().encode(event).write(
            to: rootDirectory.appendingPathComponent(name), options: .atomic
        )
    }

    public func response(_ response: WorktreeHistory.AgentResponse, worktree: String) throws {
        guard !worktree.isEmpty, !response.text.isEmpty else { throw AttentionFileHandoffError.invalidRecap }
        try ensureDirectory()
        let event = AttentionFileResponseEvent(worktree: worktree, response: response)
        // A final upgrade must survive acknowledgement of an earlier nonfinal file.
        let version = response.isFinal == true ? "\0final" : ""
        let name = "response-\(key(for: worktree + "\0" + response.id + version)).json"
        try JSONEncoder().encode(event).write(to: rootDirectory.appendingPathComponent(name), options: .atomic)
    }

    /// Transcript-only answers have stable identities and do not reset turn-start markers.
    public func input(_ input: WorktreeHistory.UserInput, worktree: String, runtime: TeamHookRuntime, sessionID: String) throws {
        guard !worktree.isEmpty, !input.text.isEmpty else { throw AttentionFileHandoffError.invalidRecap }
        try ensureDirectory()
        let event = AttentionFileProgressEvent(worktree: worktree, agentID: nil, runtime: runtime,
            sessionID: sessionID, progressedAt: Date(timeIntervalSinceReferenceDate: input.timestamp), userInput: input)
        try JSONEncoder().encode(event).write(
            to: rootDirectory.appendingPathComponent("progress-input-\(input.id).json"), options: .atomic)
    }

    /// Replays durable events after a restart and removes each file only after
    /// its handler returns. Repeating a card after an app crash is safer than
    /// silently losing the stopped turn.
    @discardableResult
    public func consumeStops(_ handle: (AttentionFileStopEvent) -> Void) throws -> Int {
        try consumeFiles(includeProgress: false) { event in
            if case .stop(let stop) = event { handle(stop) }
        }
    }

    @discardableResult
    public func consumeActivities(
        drainAll: Bool = false,
        acceptingWorktree: (String) -> Bool = { _ in true },
        _ handle: (AttentionFileActivityEvent) throws -> Void
    ) throws -> Int {
        try processFiles(includeProgress: true, removeHandled: true, drainAll: drainAll,
                         acceptingWorktree: acceptingWorktree, handle).count
    }

    /// Like `consumeActivities`, but leaves each handled event's file in
    /// place and returns it, so a caller that persists asynchronously can
    /// `remove(_:)` the files only once the result is on disk (REMOTE-23.10).
    public func takeActivities(
        drainAll: Bool = false,
        acceptingWorktree: (String) -> Bool = { _ in true },
        _ handle: (AttentionFileActivityEvent) throws -> Void
    ) throws -> [URL] {
        try processFiles(
            includeProgress: true, removeHandled: false, drainAll: drainAll,
            acceptingWorktree: acceptingWorktree, handle
        )
    }

    /// Deletes event files returned by `takeActivities` once their result
    /// is persisted. Attempts every file, then throws the first failure, so
    /// an undeletable event is reported rather than silently replayed on
    /// every scan.
    public func remove(_ files: [URL]) throws {
        var firstFailure: (any Error)?
        for file in files {
            do { try removeIfPresent(file) } catch { firstFailure = firstFailure ?? error }
        }
        if let firstFailure { throw firstFailure }
    }

    private func consumeFiles(
        includeProgress: Bool,
        acceptingWorktree: (String) -> Bool = { _ in true },
        _ handle: (AttentionFileActivityEvent) throws -> Void
    ) throws -> Int {
        try processFiles(
            includeProgress: includeProgress, removeHandled: true,
            acceptingWorktree: acceptingWorktree, handle
        ).count
    }

    /// Returns the files of the events `handle` accepted. Invalid, oversized
    /// and undecodable files are always deleted; handled ones only when
    /// `removeHandled`.
    private func processFiles(
        includeProgress: Bool,
        removeHandled: Bool,
        drainAll: Bool = false,
        acceptingWorktree: (String) -> Bool,
        _ handle: (AttentionFileActivityEvent) throws -> Void
    ) throws -> [URL] {
        try ensureDirectory()
        let directory = try LocalIPC.openOwnedDirectory(rootDirectory.path)
        defer { close(directory) }
        let files = try eventFiles(includeProgress: includeProgress)
        var events: [(URL, AttentionFileActivityEvent)] = []
        let decoder = JSONDecoder()
        for file in files {
            let name = file.lastPathComponent
            let data: Data
            do {
                data = try Self.readEvent(name, in: directory)
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            } catch let error as POSIXError where Self.rejectedEventErrors.contains(error.code) {
                // Leave valid events in place on transient I/O failures. For
                // rejected entries, unlink without following links or recursing.
                unlinkat(directory, name, 0)
                continue
            }
            let event: AttentionFileActivityEvent?
            if name.hasPrefix("stop-") {
                event = (try? decoder.decode(AttentionFileStopEvent.self, from: data))
                    .map { AttentionFileActivityEvent.stop($0) }
            } else if name.hasPrefix("subagent-") {
                event = (try? decoder.decode(AttentionFilePromptEvent.self, from: data))
                    .map { AttentionFileActivityEvent.prompt($0) }
            } else if name.hasPrefix("recap-") {
                event = (try? decoder.decode(AttentionFileRecapEvent.self, from: data))
                    .map { AttentionFileActivityEvent.recap($0) }
            } else if name.hasPrefix("response-") {
                event = (try? decoder.decode(AttentionFileResponseEvent.self, from: data))
                    .map { AttentionFileActivityEvent.response($0) }
            } else {
                event = (try? decoder.decode(AttentionFileProgressEvent.self, from: data))
                    .map { AttentionFileActivityEvent.progress($0) }
            }
            guard let event else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard acceptingWorktree(event.worktreePath) else { continue }
            events.append((file, event))
        }
        events.sort { $0.1.occurredAt < $1.1.occurredAt }
        var handled: [URL] = []
        // Background scans are bounded. An explicit input check needs the whole snapshot.
        for (file, event) in events.prefix(drainAll ? events.count : 100) {
            let isValid: Bool
            switch event {
            case .prompt(let child):
                isValid = child.isValid
            case .recap(let report): isValid = !report.worktree.isEmpty && !report.agentID.isEmpty && report.recap.isValid
            case .stop(let stop): isValid = !stop.worktree.isEmpty && stop.recap?.isValid != false
            case .progress(let progress): isValid = !progress.worktree.isEmpty
            case .response(let response): isValid = !response.worktree.isEmpty && !response.response.text.isEmpty
            }
            guard isValid else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            try handle(event)
            if removeHandled { try removeIfPresent(file) }
            handled.append(file)
        }
        return handled
    }

    private static let rejectedEventErrors: [POSIXErrorCode] = [.EACCES, .EFBIG, .ELOOP, .ENOTDIR]

    private func eventFiles(includeProgress: Bool) throws -> [URL] {
        let prefixes = ["stop-"] + (includeProgress ? ["subagent-", "progress-", "response-", "recap-"] : [])
        return try FileManager.default.contentsOfDirectory(
            at: rootDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).filter { file in
            file.pathExtension == "json" && prefixes.contains { file.lastPathComponent.hasPrefix($0) }
        }
    }

    private static func readEvent(_ name: String, in directory: Int32) throws -> Data {
        // Sparse receipts also carry their original update, including the drawing.
        let limit = name.hasPrefix("stop-") ? stopLimit : name.hasPrefix("recap-") ? reportLimit : 65_536
        return try LocalIPC.readRegularFile(directoryFD: directory, name: name, limit: limit)
    }

    private static let passingEventErrors: [POSIXErrorCode] = [.ENOENT, .EMFILE, .ENFILE, .ENOMEM, .EINTR, .EAGAIN]

    static func needsRepair(_ error: POSIXError) -> Bool {
        !(rejectedEventErrors + passingEventErrors).contains(error.code)
    }

    var hasUsableFolder: Bool {
        do {
            _ = try existingDirectoryInfo()
            return true
        } catch {
            return false
        }
    }

    /// The waiting event that makes every drain fail, because a drain neither reads nor deletes it.
    func unreadableEventFile() -> URL? {
        guard let directory = try? LocalIPC.openOwnedDirectory(rootDirectory.path) else { return nil }
        defer { close(directory) }
        return try? eventFiles(includeProgress: true).first { file in
            do {
                _ = try Self.readEvent(file.lastPathComponent, in: directory)
                return false
            } catch let error as POSIXError {
                return Self.needsRepair(error)
            } catch {
                return true
            }
        }
    }

    /// A hook deletes its queued prompt once the socket confirms it, even while a drain holds that prompt.
    private func removeIfPresent(_ file: URL) throws {
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
    }

    private func reportURL(worktree: String, agentID: String) -> URL {
        rootDirectory.appendingPathComponent("report-\(key(for: "\(worktree)\0\(agentID)")).json")
    }

    private func publishedURL(worktree: String, agentID: String) -> URL {
        rootDirectory.appendingPathComponent("published-\(key(for: "\(worktree)\0\(agentID)")).txt")
    }

    /// The turn's reply when Stop asked for a context update.
    private func answerURL(worktree: String, agentID: String) -> URL {
        rootDirectory.appendingPathComponent("answer-\(key(for: "\(worktree)\0\(agentID)")).json")
    }

    private func enqueueStop(_ event: AttentionFileStopEvent) throws {
        let micros = Int64(event.stoppedAt.timeIntervalSince1970 * 1_000_000)
        let name = "stop-\(micros)-\(UUID().uuidString).json"
        try JSONEncoder().encode(event).write(
            to: rootDirectory.appendingPathComponent(name), options: .atomic
        )
    }

    /// AGENT-2.12: a Stop that waited on background subagents does not fence
    /// the resumed turn's final Stop when the provider supplies no turn ID.
    private static func completedTurn(_ turnID: String?, subagentsRunning: Bool, agentsInFlight: Bool?) -> String {
        let turn = turnID ?? "current"
        if subagentsRunning { return turn + "\0subagents" }
        switch agentsInFlight {
        case true: return turn + "\0agents"
        case false: return turn + "\0finished"
        case nil: return turn // Also the legacy marker.
        }
    }

    private func markerURL(worktree: String, agentID: String?, sessionID: String?) -> URL {
        rootDirectory.appendingPathComponent(
            "turn-\(key(for: "\(worktree)\0\(agentID ?? "unknown")\0\(sessionID ?? "unknown")")).txt"
        )
    }

    private func key(for input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let fd = try LocalIPC.openOwnedDirectory(rootDirectory.path)
        defer { close(fd) }
        let name = url.lastPathComponent
        let relativePath = url.deletingLastPathComponent().path == contextsDirectory.path ? "contexts/" + name : name
        return try LocalIPC.readRegularFile(directoryFD: fd, name: relativePath, limit: limit)
    }

    private func readText(_ url: URL, limit: Int) -> String? {
        guard let data = try? read(url, limit: limit) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func ensureDirectory() throws {
        try ensureDirectory(rootDirectory)
    }

    private func ensureDirectory(_ directory: URL) throws {
        if try existingDirectoryInfo(at: directory) != nil { return }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard try existingDirectoryInfo(at: directory) != nil else { throw AttentionFileHandoffError.unsafeDirectory }
    }

    func existingDirectoryInfo() throws -> stat? {
        try existingDirectoryInfo(at: rootDirectory)
    }

    private func existingDirectoryInfo(at directory: URL) throws -> stat? {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw AttentionFileHandoffError.unsafeDirectory
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else {
            throw AttentionFileHandoffError.unsafeDirectory
        }
        return info
    }

    /// Cheap filename-only scan so directory-watch callbacks ignore Graftty's
    /// own file removals and non-event metadata files.
    func hasPendingEventFiles() -> Bool {
        guard (try? ensureDirectory()) != nil,
              let fd = try? LocalIPC.openOwnedDirectory(rootDirectory.path) else { return false }
        guard let dir = fdopendir(fd) else {
            close(fd)
            return false
        }
        defer { closedir(dir) }
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { return false }
        while let entry = readdir(dir) {
            guard entry.pointee.d_type != UInt8(DT_DIR) else { continue }
            let name = String(cString: UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self))
            guard name.hasSuffix(".json") else { continue }
            if name.hasPrefix("stop-") || name.hasPrefix("subagent-") || name.hasPrefix("progress-")
                || name.hasPrefix("response-") || name.hasPrefix("recap-") {
                return true
            }
        }
        return false
    }
}

private final class ContextSnapshotCache: @unchecked Sendable {
    struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct Entry {
        let snapshot: WorktreeContextSnapshot
        let identity: FileIdentity
    }

    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]

    static func fileIdentity(at url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        #if canImport(Darwin)
        let sec = info.st_mtimespec.tv_sec
        let nsec = info.st_mtimespec.tv_nsec
        #else
        let sec = info.st_mtim.tv_sec
        let nsec = info.st_mtim.tv_nsec
        #endif
        return FileIdentity(dev: info.st_dev, ino: info.st_ino, size: info.st_size, mtimeSec: sec, mtimeNsec: nsec)
    }

    func snapshot(for url: URL, matching identity: FileIdentity) -> WorktreeContextSnapshot? {
        lock.withLock {
            guard let entry = entries[url], entry.identity == identity else { return nil }
            return entry.snapshot
        }
    }

    func store(_ snapshot: WorktreeContextSnapshot, identity: FileIdentity, for url: URL) {
        lock.withLock {
            if entries.count >= 512, entries[url] == nil {
                entries.removeAll(keepingCapacity: true)
            }
            entries[url] = Entry(snapshot: snapshot, identity: identity)
        }
    }

    func remove(for url: URL) {
        _ = lock.withLock {
            entries.removeValue(forKey: url)
        }
    }
}

/// A directory event makes stopped cards prompt; the timer catches missed
/// vnode events and files left behind by an app restart.
public final class AttentionFileHandoffObserver: @unchecked Sendable {
    public static let defaultDebounceDelay: Duration = .milliseconds(75)

    private let handoff: AttentionFileHandoff
    private let debounceDelay: Duration
    private let queue = DispatchQueue(label: "com.graftty.attention-file-handoff", qos: .utility)
    #if !os(Linux)
    private var source: DispatchSourceFileSystemObject?
    #endif
    private var timer: DispatchSourceTimer?
    private var pendingWork: DispatchWorkItem?
    private var isStopped = false

    public init(
        handoff: AttentionFileHandoff = AttentionFileHandoff(),
        debounceDelay: Duration = AttentionFileHandoffObserver.defaultDebounceDelay
    ) {
        self.handoff = handoff
        self.debounceDelay = debounceDelay
    }

    public func start(_ onChange: @escaping @Sendable () -> Void) throws {
        try handoff.ensureDirectory()
        queue.sync {
            guard timer == nil else { return }
            isStopped = false
            var recoverySeconds = 1
            #if !os(Linux)
            if let fd = try? LocalIPC.openOwnedDirectory(handoff.rootDirectory.path) {
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd, eventMask: [.write], queue: queue
                )
                source.setEventHandler { [weak self] in
                    self?.scheduleDebouncedChange(onChange)
                }
                source.setCancelHandler { _ = close(fd) }
                source.resume()
                self.source = source
                recoverySeconds = 10
            }
            #endif
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(recoverySeconds), repeating: .seconds(recoverySeconds))
            timer.setEventHandler { [weak self] in
                guard let self, !self.isStopped, self.handoff.hasPendingEventFiles() else { return }
                onChange()
            }
            timer.resume()
            self.timer = timer
            if handoff.hasPendingEventFiles() {
                onChange()
            }
        }
    }

    private func scheduleDebouncedChange(_ onChange: @escaping @Sendable () -> Void) {
        guard !isStopped, pendingWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.pendingWork = nil
            guard self.handoff.hasPendingEventFiles() else { return }
            onChange()
        }
        pendingWork = work
        let components = debounceDelay.components
        let delayMs = Int(components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
        queue.asyncAfter(deadline: .now() + .milliseconds(max(1, delayMs)), execute: work)
    }

    public func stop() {
        queue.sync {
            isStopped = true
            pendingWork?.cancel()
            pendingWork = nil
            #if !os(Linux)
            source?.cancel()
            source = nil
            #endif
            timer?.cancel()
            timer = nil
        }
    }
}
