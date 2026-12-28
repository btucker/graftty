import Foundation
import GrafttyProtocol

/// A durable assignment. Presence and terminal layout have independent lifetimes.
/// @spec AGENT-6.86
/// When an unfinished provider exits, the application shall retain an interrupted outcome without claiming successful completion and require parent acknowledgment only for CLI-added additional agents in existing worktrees.
public struct ManagedAgent: Codable, Sendable, Equatable, Identifiable {
    public enum LaunchOrigin: String, Codable, Sendable {
        case cliAgentAdd, userInterface, observedSession, resumedSession
    }

    public enum Status: String, Codable, Sendable {
        case starting, running, waiting
        case awaitingCleanup = "awaiting-cleanup"
        case closing, closed, failed, interrupted
    }

    public struct Completion: Codable, Sendable, Equatable, Identifiable {
        public enum Outcome: String, Codable, Sendable { case completed, interrupted, failed }
        public let id: UUID
        public let assignmentID: UUID
        public let result: String
        public let date: Date
        /// Absent in records written before interrupted assignments were supported.
        public var outcome: Outcome? = nil
    }

    public enum LifecycleError: String, Error, LocalizedError {
        case staleAssignment, staleCompletion, invalidState, emptyResult, ongoingSession
        public var errorDescription: String? {
            switch self {
            case .staleAssignment: "This assignment has been replaced. Refresh the agent status."
            case .staleCompletion: "Cleanup requires the current completion ID. Refresh the agent status."
            case .invalidState: "This agent cannot perform that transition in its current state."
            case .emptyResult: "Provide a result before finishing the assignment."
            case .ongoingSession: "This is an ongoing session. Only CLI-added additional agents can finish a bounded assignment. Close this session explicitly when needed."
            }
        }
    }

    public let id: String
    public let provider: TeamHookRuntime
    public var name: String
    public var parent: TeamInboxEndpoint?
    /// Nil identifies a saved record from before primary-session lifetime was explicit.
    public var isPrimary: Bool?
    /// A former lead keeps its ongoing lifetime and cannot replay a superseded launch.
    var wasPrimary: Bool?
    /// Unknown provenance never grants bounded-assignment cleanup eligibility.
    public var launchOrigin: LaunchOrigin?
    public private(set) var assignmentID: UUID
    public private(set) var status: Status
    public var paneSlotID: PaneSlotID? {
        didSet { if let paneSlotID { retainedPaneSlotID = paneSlotID } }
    }
    /// Presentation survives terminal cleanup; a restart reserves this same slot.
    public var retainedPaneSlotID: PaneSlotID?
    /// Exact provider conversation ID, never the hashed team routing identity.
    public var providerSessionID: String? {
        didSet {
            if let previous = oldValue, !previous.isEmpty, previous != providerSessionID {
                var sessions = retainedProviderSessions ?? [:]
                sessions[assignmentID, default: []].insert(previous)
                retainedProviderSessions = sessions
            }
        }
    }
    /// Earlier assignments and provider /clear operations can leave more than one native history.
    public private(set) var retainedProviderSessions: [UUID: Set<String>]?
    /// Digest installed before launching an imported native history. Retained across retries.
    var acceptedConversationSHA256: String?
    /// Exact conversation seen in a provider hook for the current assignment.
    var observedProviderSessionID: String?
    /// Registrations from an earlier process in a reused terminal cannot confirm this launch.
    var resumeLaunchStartedAt: Date?
    public var resumingSessionID: String?
    public var presentationSlotID: PaneSlotID? { paneSlotID ?? retainedPaneSlotID }
    public var paneSessionID: PaneSessionID?
    public var processObservation: AgentProcessObservation?
    public var nativeAgentID: String?
    public var nativeBindingDate: Date?
    public var parentManagedAgentID: String?
    /// Who launched this agent and the user's words that asked for it. Set once at launch;
    /// restart, retry and resume keep it (CONTEXT-108).
    public private(set) var launchSource: AgentLaunchSource?

    public mutating func bindLaunchSource(_ source: AgentLaunchSource) {
        guard launchSource == nil else { return }
        launchSource = source
    }
    /// What this agent says it is here to do, and the roles that one replaced (AGENT-3.53).
    public private(set) var role: String?
    public private(set) var previousRoles: [AgentRole]?
    private var roleReportedAt: Date?
    /// This agent's own latest progress sentence and milestone history (CONTEXT-102).
    public private(set) var nowSummary: String?
    public private(set) var nowUpdatedAt: Date?
    public private(set) var milestones: [WorktreeBrief.Checkpoint]?

    public mutating func recordRole(_ text: String, at date: Date) {
        guard let text = AgentRole.valid(text), text != role else { return }
        if let role {
            let replaced = AgentRole(text: role, timestamp: (roleReportedAt ?? date).timeIntervalSinceReferenceDate)
            previousRoles = Array(((previousRoles ?? []) + [replaced]).suffix(8))
        }
        role = text
        roleReportedAt = date
    }

    /// A name made for an agent that was never given one, kept so every device shows the same (LAYOUT-2.306).
    public private(set) var suggestedName: String?

    public mutating func recordSuggestedName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48, trimmed != suggestedName else { return }
        suggestedName = trimmed
    }

    public mutating func recordNow(_ text: String, at date: Date) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, date >= (nowUpdatedAt ?? .distantPast) else { return }
        nowSummary = trimmed
        nowUpdatedAt = date
    }

    public mutating func recordMilestone(_ entry: AttentionRecap.HistoryEntry, receiptID: UUID?, at date: Date,
                                         diff: WorktreeBrief.CodeChurn? = nil) {
        let timestamp = date.timeIntervalSinceReferenceDate
        var list = milestones ?? []
        if let receiptID, list.contains(where: { $0.id == receiptID }) { return }
        let detail = entry.detail ?? ""
        if let last = list.last, last.title == entry.headline, last.completed == detail { return }
        list.append(WorktreeBrief.Checkpoint(
            id: receiptID ?? UUID(), timestamp: timestamp, title: entry.headline, completed: detail,
            decisions: [], isExplicitEntry: true, agentID: id,
            insertions: diff?.insertions, deletions: diff?.deletions, filesChanged: diff?.filesChanged))
        list.sort { $0.timestamp < $1.timestamp }
        if list.count > 32 { list.removeFirst(list.count - 32) }
        milestones = list
    }

    /// Facts this agent reported revising or extending, oldest first (CONTEXT-111).
    public private(set) var revisions: [ReportedRevision]?

    public mutating func recordRevisions(_ revisions: [ContextRevision], receiptID: UUID?, at date: Date) {
        guard !revisions.isEmpty else { return }
        var list = self.revisions ?? []
        for revision in revisions where !list.contains(where: {
            $0.receiptID == receiptID && $0.subject == revision.subject && $0.now == revision.now
        }) {
            list.append(ReportedRevision(receiptID: receiptID, timestamp: date.timeIntervalSinceReferenceDate, revision: revision))
        }
        // Stable sort keeps the reported order of one update's entries.
        list = list.enumerated().sorted { ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset) }.map(\.element)
        if list.count > 32 { list.removeFirst(list.count - 32) }
        self.revisions = list
    }

    /// The first sentence of the prompt this agent was launched with, as a role until it reports one.
    public var launchRole: String? {
        guard let prompt = initialPrompt, !prompt.hasPrefix(WorktreeAgentLaunchCommand.bootstrapPrompt),
              let start = prompt.unicodeScalars.firstIndex(where: { !CharacterSet.whitespacesAndNewlines.contains($0) })
        else { return nil }
        // The sidebar needs only the first 80 characters, even on an unbroken prompt line.
        var end = start
        for _ in 0..<AgentRole.maximumLength {
            guard end < prompt.endIndex, !prompt[end].isNewline else { break }
            prompt.formIndex(after: &end)
        }
        let line = prompt[start..<end]
        let sentenceEnd = line.range(of: ". ")?.upperBound ?? line.endIndex
        return AgentRole.valid(String(line[..<sentenceEnd]))
    }
    public var launchOperationID: String?
    public var launchAssignmentID: UUID?
    public var launchTargetWorktree: String?
    public var transcript: String?
    /// Host-owned archive. `transcript` is retained only for legacy decoding and full detail transport.
    public var transcriptArchive: AgentTranscriptArchive?
    public var transcriptHistory: [UUID: AgentTranscriptArchive]?
    /// Requested for the initial launch and retries of that task. Resume uses the saved conversation.
    public var launchModel: String?
    public var launchEffort: String?
    public var launchSelection: AgentLaunchSelection?
    public var initialPrompt: String?
    var promptImageSet: WorktreePromptImageSet?
    public private(set) var completion: Completion?
    public private(set) var results: [Completion]
    public private(set) var failure: String?
    /// How the current assignment ended; set with `completion`.
    public private(set) var ending: AgentSessionEnding?
    /// Completion is an outbox item until its exact parent inbox row is durable.
    public var deliveredCompletionID: UUID?
    public var deliveryFailure: String?
    public var retainedResultCount: Int?
    public var detailsOmitted: Bool?

    public init(name: String, provider: TeamHookRuntime, parent: TeamInboxEndpoint?, status: Status = .running,
                launchOrigin: LaunchOrigin? = nil, isPrimary: Bool? = nil) {
        self.id = TeamAgentIdentity(runtime: provider, nativeSessionID: UUID().uuidString).rawValue
        self.provider = provider
        self.name = name
        self.parent = parent
        self.launchOrigin = launchOrigin
        self.isPrimary = isPrimary
        self.assignmentID = UUID()
        self.launchAssignmentID = self.assignmentID
        self.status = status
        self.results = []
    }

    /// Whether `input` is the prompt Graftty launched this agent with (or retried it with). Compared as
    /// history stores it, trimmed and bounded, by the task prefix that the session instructions follow.
    /// Graftty follows the task only with a line break and its image list or session instructions, so
    /// text that merely begins with the task is the user's.
    func isLaunchPrompt(_ input: WorktreeHistory.UserInput) -> Bool {
        let task = WorktreeHistory.UserInput(text: WorktreeAgentLaunchCommand.initialPrompt(initialPrompt),
                                             at: .distantPast, runtime: input.runtime)
        guard !task.text.isEmpty, input.text.hasPrefix(task.text) else { return false }
        let rest = input.text.dropFirst(task.text.count)
        return rest.isEmpty || input.wasTruncated || rest.first?.isNewline == true || rest.contains("Managed agent \(id),")
    }

    public func launchPrompt(_ task: String?) -> String {
        """
        \(WorktreeAgentLaunchCommand.initialPrompt(task))

        \(sessionInstructions)
        """
    }

    public var sessionInstructions: String {
        let role: ManagedAgentPrompt = isPrimary == true ? .primary : (isBoundedAssignment ? .bounded : .ongoing)
        return role.footer(id: id, assignmentID: assignmentID.uuidString)
    }

    @discardableResult
    public mutating func finish(assignment: UUID, result: String) throws -> Completion {
        guard assignment == assignmentID else { throw LifecycleError.staleAssignment }
        guard isBoundedAssignment else { throw LifecycleError.ongoingSession }
        if let completion { return completion }
        guard [.starting, .running, .waiting, .failed].contains(status) else { throw LifecycleError.invalidState }
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LifecycleError.emptyResult }
        let record = Completion(id: UUID(), assignmentID: assignmentID, result: result, date: Date(), outcome: .completed)
        completion = record
        ending = .finished
        results.append(record)
        status = .awaitingCleanup
        failure = nil
        return record
    }

    public mutating func beginClose(completion expectedID: UUID) throws {
        guard completion?.id == expectedID, completion?.assignmentID == assignmentID else {
            throw LifecycleError.staleCompletion
        }
        if status == .closed { return }
        guard [.awaitingCleanup, .interrupted, .failed, .closing].contains(status) else { throw LifecycleError.invalidState }
        retainedPaneSlotID = presentationSlotID
        status = .closing
        failure = nil
    }

    public mutating func didClose() {
        guard status == .closing else { return }
        status = .closed
        paneSlotID = nil
        processObservation = .exited
        failure = nil
    }

    public mutating func closeFailed(reason: String) {
        guard status == .closing else { return }
        status = completion?.outcome == .interrupted ? .interrupted : completion?.outcome == .failed ? .failed : .awaitingCleanup
        failure = reason
    }

    public mutating func recordFailure(_ reason: String) { failure = reason }

    public mutating func launchFailed(reason: String) {
        guard completion == nil, status != .closed else { return }
        // A launch refused before its pane opened still needs a place to show the failure.
        if presentationSlotID == nil { retainedPaneSlotID = PaneSlotID() }
        sessionEnded(reason: reason, ending: .launchFailed)
    }

    public mutating func sessionEnded(reason: String, ending: AgentSessionEnding = .exited) {
        processObservation = .exited
        recordInterruption(reason: reason, ending: ending)
    }

    /// The reason recorded when no exit was reported for a missing terminal.
    static let missingTerminalReason = "Terminal process exited"

    /// The end was inferred from a session list, so a provider found running disproves it.
    /// A bounded assignment's terminal is closed with the record, so it has nothing to restore.
    var canRestoreMissingSession: Bool {
        guard !isBoundedAssignment, status == .interrupted, processObservation == .exited, paneSlotID != nil else { return false }
        switch ending {
        case .sessionMissing, .hostStopped: return true
        // Records from before endings were tracked.
        case nil: return completion?.result == Self.missingTerminalReason
        case .finished, .stopped, .exited, .crashed, .launchFailed, .hostRestartAttempted: return false
        }
    }

    mutating func restoreMissingSession() {
        guard canRestoreMissingSession else { return }
        results.removeAll { $0.id == completion?.id }
        completion = nil
        ending = nil
        deliveredCompletionID = nil
        failure = nil
        processObservation = .reachable
        status = .running
    }

    /// An ongoing agent ended without the user or the host asking for it. A bounded
    /// assignment reports to its parent, and a provider the user started in a shell
    /// can vanish because the user closed that shell.
    var endedUnexpectedly: Bool {
        guard !isBoundedAssignment, status == .interrupted else { return false }
        return ending == .crashed || (ending == .sessionMissing && launchOrigin != .observedSession)
    }

    /// A provider bound by the running host did not end with an earlier host stop.
    public func launchedBefore(_ hostStart: Date) -> Bool { nativeBindingDate.map { $0 < hostStart } ?? true }

    /// A closed tab has no pane slot, and a bounded assignment keeps its outcome for the parent.
    public var awaitsHostRestart: Bool {
        !isBoundedAssignment && status == .interrupted && paneSlotID != nil && providerSessionID?.isEmpty == false
            && ending == .hostStopped
    }

    /// One attempt per host stop: a failed restart leaves the manual Resume action.
    public mutating func hostRestartAttempted() {
        if ending == .hostStopped { ending = .hostRestartAttempted }
    }

    /// Closing intent records the assignment outcome without claiming the process has exited.
    public mutating func requestSessionClose(reason: String) {
        recordInterruption(reason: reason, ending: .stopped)
    }

    /// The first recorded end is kept, with two exceptions: a provider's own report replaces
    /// an inferred end, and a later stop marks an ended session as one the user closed.
    private mutating func recordInterruption(reason: String, ending: AgentSessionEnding) {
        guard status != .closed else { return }
        let replaced = completion
        if let replaced {
            switch (self.ending, ending) {
            case (.sessionMissing, .stopped), (.hostStopped, .stopped), (.hostRestartAttempted, .stopped),
                 (.exited, .stopped), (.crashed, .stopped):
                self.ending = .stopped
                return
            case (.sessionMissing, .exited), (.sessionMissing, .crashed), (.sessionMissing, .launchFailed):
                // A close in progress can finish only from its own status.
                guard status == .interrupted else { return }
                results.removeAll { $0.id == replaced.id }
            default: return
            }
        }
        let failedLaunch = ending == .launchFailed
        let record = Completion(id: replaced?.id ?? UUID(), assignmentID: assignmentID, result: reason,
            date: replaced?.date ?? Date(), outcome: failedLaunch ? .failed : .interrupted)
        completion = record
        self.ending = ending
        results.append(record)
        if replaced == nil { deliveredCompletionID = nil }
        status = failedLaunch ? .failed : .interrupted
        failure = reason
    }

    public var isBoundedAssignment: Bool {
        launchOrigin == .cliAgentAdd && isPrimary == false && wasPrimary != true
    }

    public var requiresAcknowledgment: Bool { isBoundedAssignment && completion != nil && status != .closed }

    /// A transport projection. The stored record is never modified.
    public func summary(maximumResultBytes: Int = 1024) -> Self {
        var value = self
        value.transcript = nil
        value.transcriptHistory = nil
        value.retainedProviderSessions = nil
        value.initialPrompt = nil
        value.promptImageSet = nil
        value.retainedResultCount = results.count
        value.results = []
        value.detailsOmitted = true
        value.name = AgentTextPreview.prefix(name, bytes: 256)
        value.failure = failure.map { AgentTextPreview.prefix($0, bytes: 1024) }
        if let completion {
            value.completion = Completion(id: completion.id, assignmentID: completion.assignmentID,
                result: AgentTextPreview.prefix(completion.result, bytes: maximumResultBytes),
                date: completion.date, outcome: completion.outcome)
        }
        return value
    }

    @discardableResult
    public mutating func observeWaiting(_ waiting: Bool) -> Bool {
        guard [.starting, .running, .waiting].contains(status) else { return false }
        let nextStatus: Status = waiting ? .waiting : .running
        guard processObservation != .reachable || status != nextStatus else { return false }
        processObservation = .reachable
        status = nextStatus
        return true
    }

    public mutating func restartConversation() throws {
        guard status == .closed, let conversation = providerSessionID, !conversation.isEmpty else {
            throw LifecycleError.invalidState
        }
        resetConversationAssignment()
        resumingSessionID = conversation
        if acceptedConversationSHA256 != nil { resumeLaunchStartedAt = Date() }
        launchOrigin = .resumedSession
        paneSlotID = presentationSlotID ?? PaneSlotID()
        if paneSessionID == nil { paneSessionID = PaneSessionID() }
        processObservation = nil
        status = .starting
    }

    /// A launch that failed before its provider started holds no conversation, only its task.
    public var canRetryLaunch: Bool {
        status == .failed && completion?.outcome == .failed && providerSessionID?.isEmpty != false
    }

    public var canResumeConversation: Bool {
        // Imported conversations are closed without a local completion.
        providerSessionID?.isEmpty == false && (completion != nil || status == .closed) && status != .closing
            && processObservation != .disconnected
    }

    /// A parent may acknowledge a terminated child before the user relaunches it.
    var isClosedInterruption: Bool {
        status == .closed && completion?.outcome == .interrupted && completion?.assignmentID == assignmentID && canResumeConversation
    }

    public var exitRecovery: AgentSessionInfo.ExitRecovery? {
        guard completion?.assignmentID == assignmentID, processObservation == .exited,
              status == .failed || status == .interrupted,
              completion?.outcome == .failed || completion?.outcome == .interrupted else { return nil }
        if canRetryLaunch { return .retryTask }
        return providerSessionID?.isEmpty == false ? .resumeConversation : .closeOnly
    }

    public mutating func retryLaunch() throws {
        guard canRetryLaunch else { throw LifecycleError.invalidState }
        let task = initialPrompt
        let images = promptImageSet
        resetConversationAssignment()
        initialPrompt = task
        promptImageSet = images
        launchTargetWorktree = nil
        paneSlotID = presentationSlotID ?? PaneSlotID()
        paneSessionID = PaneSessionID()
        processObservation = nil
        status = .starting
    }

    /// A new provider started in a surviving ongoing shell owns a fresh assignment.
    mutating func recoverOngoingConversation() {
        guard !isBoundedAssignment, completion != nil,
              [.interrupted, .failed, .awaitingCleanup].contains(status) else { return }
        resetConversationAssignment()
        launchOrigin = .observedSession
        launchModel = nil
        launchEffort = nil
        resumingSessionID = nil
        status = .running
    }

    private mutating func resetConversationAssignment() {
        if let providerSessionID {
            var sessions = retainedProviderSessions ?? [:]
            sessions[assignmentID, default: []].insert(providerSessionID)
            retainedProviderSessions = sessions
        }
        if let transcriptArchive { transcriptHistory = (transcriptHistory ?? [:]).merging([assignmentID: transcriptArchive]) { _, new in new } }
        transcriptArchive = nil
        transcript = nil
        assignmentID = UUID()
        launchAssignmentID = assignmentID
        nativeBindingDate = nil
        observedProviderSessionID = nil
        resumeLaunchStartedAt = nil
        completion = nil
        ending = nil
        deliveredCompletionID = nil
        deliveryFailure = nil
        failure = nil
        initialPrompt = nil
        promptImageSet = nil
    }

    /// A restart that never acquired a live binding is safe to retry after host recovery.
    public mutating func recoverUnlaunchedConversation() {
        guard status == .starting, resumingSessionID != nil else { return }
        if let previous = results.last {
            assignmentID = previous.assignmentID
            completion = previous
            launchAssignmentID = previous.assignmentID
            transcriptArchive = transcriptHistory?[previous.assignmentID]
        } else if acceptedConversationSHA256 == nil {
            return
        }
        paneSlotID = nil
        processObservation = .exited
        resumingSessionID = nil
        status = .closed
        failure = "The host stopped before the conversation could restart. Resume session to retry."
    }

    public mutating func resume() throws {
        guard status == .awaitingCleanup, processObservation != .exited,
              processObservation != .disconnected else { throw LifecycleError.invalidState }
        assignmentID = UUID()
        completion = nil
        deliveredCompletionID = nil
        failure = nil
        status = .running
    }
}
