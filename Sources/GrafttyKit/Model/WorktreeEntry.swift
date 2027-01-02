import Foundation
import GrafttyProtocol

public enum WorktreeState: String, Codable, Sendable {
    case closed
    case running
    case stale
    /// Placeholder shown in the sidebar between the user submitting the
    /// Add Worktree sheet and `git worktree add` returning. Only ever
    /// produced by `AddWorktreeFlow`; the row renders a spinner in place
    /// of its type icon and suppresses pane rows / context-menu actions
    /// while the git invocation (and any pre-commit / post-checkout
    /// hooks) is running. Transient by design — see custom `encode` for
    /// the persistence policy.
    case creating
    /// Placeholder shown while `DeleteWorktreeFlow` is mid-`git worktree
    /// remove`. Only ever produced by that flow. Transient by design —
    /// see custom `encode` for the persistence policy.
    case deleting

    /// `.creating` / `.deleting` are in-memory only. If the app crashes
    /// mid-flight, the on-disk worktree may or may not exist — the next
    /// launch's reconciler will resolve it (see `GIT-2.2`). Persisting
    /// either transient state would otherwise leave a phantom row
    /// spinning forever after restart, so we coerce both to `.closed` on
    /// encode and let the reconciler classify based on `git worktree
    /// list --porcelain`.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .creating, .deleting: try container.encode(WorktreeState.closed.rawValue)
        case .closed, .running, .stale: try container.encode(self.rawValue)
        }
    }

    /// True iff the entry's path corresponds to an actual on-disk
    /// worktree git can inspect. Polling stores (stats, PR), per-
    /// worktree subprocess scans, and FSEvents watcher arming should
    /// gate on this — `.creating` placeholders have no directory yet,
    /// `.stale` placeholders have lost theirs, and `.deleting` rows are
    /// about to lose theirs; firing fresh subprocesses against any of
    /// them is wasted work at best, racey at worst.
    public var hasOnDiskWorktree: Bool { wireState.hasOnDiskWorktree }

    /// True iff the entry is a transient placeholder owned by a flow
    /// (`AddWorktreeFlow` for `.creating`, `DeleteWorktreeFlow` for
    /// `.deleting`). The on-disk path is either not there yet or
    /// about to vanish — every consumer that touches the path or the
    /// row's interactivity gates on this so it doesn't race the flow.
    public var isInFlight: Bool { wireState.isInFlight }

    /// Cross-platform projection used by shared sidebar accessors
    /// (e.g. `GhosttyThemeColors.worktreeStateIcon`) and the
    /// `WorktreePanes` projection.
    public var wireState: WorktreeWireState { WorktreeWireState(self) }
}

extension WorktreeWireState {
    /// The one bridge from the persistence-side `WorktreeState` (whose
    /// `encode(to:)` coerces `.creating` and `.deleting` to `.closed`) to
    /// the wire enum. A `switch` rather than a `rawValue` round-trip so a
    /// future `WorktreeState` case is a compile error here.
    public init(_ state: WorktreeState) {
        switch state {
        case .closed: self = .closed
        case .running: self = .running
        case .stale: self = .stale
        case .creating: self = .creating
        case .deleting: self = .deleting
        }
    }
}

public enum WorktreeEmojiSource: String, Codable, Sendable {
    case agent
    case manual
}

/// @spec LAYOUT-2.76: When a worktree has no emoji identity, the application shall leave it identity-less until the first valid agent recap proposes an unused emoji, then retain that emoji across later recaps and relaunches while honoring manual edits.
public struct WorktreeEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    /// The worktree's absolute path on disk. Mutable so the relocate
    /// cascade (LAYOUT-4.8) can rewrite it when a repo folder is renamed
    /// or moved in Finder — carrying forward `id` / `splitTree` / state
    /// fields while the containing repo moves to a new prefix. Outside
    /// the relocate cascade, callers treat this as write-once.
    public var path: String
    public var branch: String
    public internal(set) var customName: String?
    /// Present only between automatic creation and the first accepted icon.
    var awaitingAgentName: Bool?
    /// User-editable, worktree-scoped identity shown in navigation and Attention.
    public var emoji: String?
    /// Nil for pre-migration state. Current identities record their source.
    public var emojiSource: WorktreeEmojiSource?
    /// An agent drawing that identifies this linked worktree ahead of its agent emoji.
    private var drawingSnapshot: WorktreeColdSnapshot<WorktreeDrawing>?
    public var drawing: WorktreeDrawing? {
        get { drawingSnapshot?.value }
        set {
            if newValue == drawingSnapshot?.value { return }
            drawingSnapshot = newValue.map { WorktreeColdSnapshot($0) }
        }
    }
    /// The OKLCH hue assigned with the first drawing; it never changes afterwards.
    public var drawingHue: Double?
    /// True only for an emoji the user picked after drawings shipped. Legacy
    /// migration also marks emojis `.manual`, so the source alone can't say.
    public var emojiChosenByUser: Bool = false
    public var queue: WorktreeQueue?
    var queueDelivery: WorktreeCheckOwner?
    /// Explicit sidebar pin; instruction files alone do not imply it.
    public var isPinned: Bool = false
    /// Fractional order among pinned rows on every device. Nil when not pinned.
    public var pinnedRank: String? = nil
    /// Pull origin in the main checkout; merge the local default in pinned agents.
    public var autoTrackEnabled: Bool = false
    /// Suppresses retries against the same upstream after an app restart.
    public var autoTrackLastAttempt: GitAutoTracking.Target?
    /// Initial activity for a newly added worktree. Legacy entries have no creation time.
    public var createdAt: Date?
    public var showsCreationProgress: Bool {
        state != .deleting && creationProgress?.showsInTerminalArea(isRunning: state == .running) == true
    }
    public var creationProgress: WorktreeCreationProgress?
    public var state: WorktreeState
    /// Wall-clock time when this entry most recently transitioned to
    /// `.stale`. Persisted so the stale-worktree auto-dismiss grace
    /// period survives app relaunches instead of restarting from zero.
    ///
    /// Older state files decode this as `nil`; the next successful
    /// reconcile seeds the timestamp if the worktree is still absent.
    public var staleSince: Date?
    /// Worktree-scoped attention slot. Driven by the CLI
    /// (`graftty notify`), which targets a worktree path rather than a
    /// specific pane. Rendered on the worktree's own sidebar row
    /// (STATE-2.3), independent of the pane rows beneath it.
    public var attention: Attention?
    public var unseenAgentStop: SidebarAgentStop? {
        didSet {
            // Keep identical stops while the ask is live for hotColdSplit.
            // The retained stop outlives the question on acknowledgement or progress.
            if lastAgentStop?.recap?.illustration != nil,
               lastAgentStop?.occurrence != unseenAgentStop?.occurrence {
                lastAgentStop?.recap?.illustration = nil
                lastAgentStop?.recap?.contextUpdate?.attention?.illustration = nil
            }
        }
    }
    /// Notices survive provider progress and subsequent stopped turns.
    public var unreadAgentNotices: [SidebarAgentStop] = []
    /// Last stop remains available after the user views its card, so its
    /// first subsequent progress event can retire that viewed occurrence.
    public private(set) var lastAgentStop: SidebarAgentStop?
    private var briefSnapshot: WorktreeColdSnapshot<WorktreeBrief>?
    public private(set) var brief: WorktreeBrief? {
        get { briefSnapshot?.value }
        set {
            if newValue == briefSnapshot?.value { return }
            briefSnapshot = newValue.map { WorktreeColdSnapshot($0) }
        }
    }
    private var historySnapshot: WorktreeHistorySnapshot?
    public var history: WorktreeHistory? { historySnapshot?.value }

    @discardableResult
    private mutating func updateHistory(_ change: (inout WorktreeHistory) -> Bool) -> Bool {
        var updated = history ?? WorktreeHistory()
        guard change(&updated) else { return false }
        historySnapshot = WorktreeHistorySnapshot(updated)
        return true
    }
    /// Recent provider progress timestamps let viewed stopped cards retire
    /// even after acknowledging them cleared `unseenAgentStop`.
    public var agentProgressTimes: [String: Double]
    /// Recent completed report timestamps fence file/socket retries even
    /// when handoff cleanup fails or the app restarts.
    public struct ConsumedAgentReport: Codable, Sendable, Equatable {
        public let reportedAt: Double
        public let turnID: String?
        public var receiptIDs: [UUID]? = nil

        public func contains(receiptID: UUID?, reportedAt: Date) -> Bool {
            if let receiptID { return receiptIDs?.contains(receiptID) == true }
            return self.reportedAt >= reportedAt.timeIntervalSinceReferenceDate
        }
    }
    public var consumedAgentReports: [String: ConsumedAgentReport]
    /// Pane-scoped attention slots keyed by pane `PaneSlotID`. Driven by
    /// shell-integration events (`COMMAND_FINISHED`) that are emitted by
    /// one specific pane — so the ping must land on that pane's sidebar
    /// row and leave its siblings untouched. The two scopes render in
    /// different rows and do not fall back onto one another.
    public var paneAttention: [PaneSlotID: Attention]
    /// Dismissal hides the card, but Enter still answers the live permission dialog.
    private var dismissedPrompts: [PaneSlotID: Attention]?

    func promptOwnsInput(in pane: PaneSlotID) -> Bool {
        paneAttention[pane]?.awaitsAnswer == true || dismissedPrompts?[pane] != nil
    }

    var openPromptSessionKeys: [String] {
        ([attention].compactMap { $0 } + paneAttention.values + (dismissedPrompts ?? [:]).values)
            .flatMap(\.openItems)
            .compactMap { $0.source == .agentStop ? $0.providerSessionKey.map(AgentHookAttentionIdentity.sessionKey(of:)) : nil }
    }

    /// Returns whether the provider's observation ended a prompt (AGENT-3.72, AGENT-3.74).
    mutating func endPrompts(observed observation: AgentPromptObservation, ownedBy sessionKey: String) -> Bool {
        let changed: Bool
        switch observation {
        case .dialogClosed(let date):
            changed = endPrompts(.all, ownedBy: sessionKey, at: date)
        case .processEnded(let date):
            changed = updateAttention {
                $0.ending(.processEnded, of: { item in
                    item.providerSessionKey.map { AgentHookAttentionIdentity.isOwned($0, bySession: sessionKey) } == true
                }, at: date)
            }
        }
        guard changed, case .dialogClosed = observation else { return changed }
        for index in agents.indices where agents[index].status == .waiting {
            let agent = agents[index]
            let key = AgentHookAttentionIdentity.key(
                runtime: agent.provider, sessionID: agent.providerSessionID, callerAgentID: agent.nativeAgentID)
            guard key == sessionKey, let slot = agent.paneSlotID, !hasOpenPrompt(in: slot, ownedBy: sessionKey) else { continue }
            agents[index].observeWaiting(false)
        }
        return true
    }

    func hasOpenPrompt(in pane: PaneSlotID, ownedBy sessionKey: String) -> Bool {
        !openPrompts(in: pane, ownedBy: sessionKey).isEmpty
    }

    func openPrompts(in pane: PaneSlotID, ownedBy sessionKey: String) -> [Attention] {
        openPrompts(in: pane) { $0 == sessionKey }
    }

    /// Includes dismissed prompts, which still own the pane's input.
    func openPrompts(in pane: PaneSlotID, where isOwned: (_ owner: String) -> Bool) -> [Attention] {
        [paneAttention[pane], dismissedPrompts?[pane]].compactMap { $0 }.flatMap(\.openItems).filter {
            $0.source == .agentStop && $0.providerSessionKey.map(isOwned) == true
        }
    }

    /// A question's hook runs before Codex opens the dialog, and Codex waits up to two seconds for that hook.
    private static let codexHookSettles: TimeInterval = 5

    /// Ends the pane's Codex prompts whose conversations no longer wait (AGENT-3.75, AGENT-3.77, AGENT-3.78).
    mutating func endCodexPrompts(in pane: PaneSlotID, stillWaiting: Set<String>, readAt: Date) -> Bool {
        endCodexPrompts(in: pane, reportedBefore: readAt, askedByHookBefore: readAt - Self.codexHookSettles) { key in
            AgentHookAttentionIdentity.codexThreadID(of: key).map { !stillWaiting.contains($0) } ?? stillWaiting.isEmpty
        }
    }

    mutating func endCodexServerPrompts(in pane: PaneSlotID) -> Bool {
        endCodexPrompts(in: pane, reportedBefore: .distantFuture, askedByHookBefore: .distantPast) { _ in true }
    }

    private mutating func endCodexPrompts(in pane: PaneSlotID, reportedBefore: Date, askedByHookBefore: Date,
                                          where isOver: (String) -> Bool) -> Bool {
        func isOverCodexPrompt(_ prompt: Attention) -> Bool {
            prompt.providerSessionKey.map { AgentHookAttentionIdentity.isCodexKey($0) && isOver($0) } == true
        }
        func remaining(_ attention: Attention) -> Attention? {
            attention
                .ending(.toolCall(Attention.codexServerCall), of: isOverCodexPrompt, at: reportedBefore)?
                .ending(.all, of: { $0.isSubagentPrompt && isOverCodexPrompt($0) }, at: reportedBefore)?
                .ending(.all, of: isOverCodexPrompt, at: askedByHookBefore)
        }
        let (shown, dismissed) = (paneAttention[pane], dismissedPrompts?[pane])
        let (shownLeft, dismissedLeft) = (shown.flatMap(remaining), dismissed.flatMap(remaining))
        guard shownLeft != shown || dismissedLeft != dismissed else { return false }
        paneAttention[pane] = shownLeft
        dismissedPrompts?[pane] = dismissedLeft
        return true
    }

    /// Returns false when no hook raised the request.
    mutating func nameHookPrompt(for request: ClaudeChatPrompts.Request, of sessionKey: String, in pane: PaneSlotID) -> Bool {
        func named(_ attention: Attention?) -> Attention? {
            attention?.naming(Attention.chatCall(request.id), reason: request.reason) { item in
                guard let id = request.subagentID else { return item.providerSessionKey == sessionKey }
                let prefix = AgentHookAttentionIdentity.subagentPrefix(parent: sessionKey, subagentID: id)
                return item.providerSessionKey?.hasPrefix(prefix) == true
            }
        }
        if let shown = named(paneAttention[pane]) {
            paneAttention[pane] = shown
        } else if let dismissed = named(dismissedPrompts?[pane]) {
            dismissedPrompts?[pane] = dismissed
        } else {
            return false
        }
        return true
    }

    /// What a hook added to an answered request is either the same request or a new one, which the helper reports itself.
    mutating func endAnsweredItemsInChat(ownedBy sessionKey: String, stillWaiting: Set<String>) -> Bool {
        updateAttention {
            $0.removing { item in
                let calls = item.chatCalls
                return !calls.isEmpty && stillWaiting.isDisjoint(with: calls)
                    && item.providerSessionKey.map { AgentHookAttentionIdentity.isOwned($0, bySession: sessionKey) } == true
            }
        }
    }

    mutating func endChatRequests(where isOver: (_ sessionKey: String, _ call: String) -> Bool) -> Bool {
        updateAttention { attention in
            attention.openItems.reduce(Optional(attention)) { left, item in
                guard let owner = item.providerSessionKey else { return left }
                return item.chatCalls.filter { isOver(AgentHookAttentionIdentity.sessionKey(of: owner), $0) }.reduce(left) {
                    $0?.ending(.toolCall($1), of: { $0.providerSessionKey == owner }, at: .distantFuture)
                }
            }
        }
    }

    /// Claude runs a request's hook before it asks the helper.
    private static let chatHookSettles: TimeInterval = 5

    mutating func endHookPromptsInChat(ownedBy sessionKey: String, readAt: Date) -> Bool {
        updateAttention {
            $0.ending(.all, of: { item in
                item.providerSessionKey.map { AgentHookAttentionIdentity.isOwned($0, bySession: sessionKey) } == true
            }, at: readAt - Self.chatHookSettles)
        }
    }

    private mutating func rememberDismissed(_ attention: Attention, in pane: PaneSlotID) {
        for prompt in attention.openItems.reversed() where prompt.source == .agentStop {
            if dismissedPrompts == nil { dismissedPrompts = [:] }
            let existing = dismissedPrompts?[pane]
            let merged = prompt.isSubagentPrompt ? nil : existing?.recordingOverlap(with: prompt)
            dismissedPrompts?[pane] = merged ?? prompt.covering(existing)
        }
    }
    public var paneSessions: [PaneSlotID: PaneSessionID]
    /// Retained after terminal teardown so results and parent obligations survive.
    private var agentsSnapshot: WorktreeColdSnapshot<[ManagedAgent]>?
    public var agents: [ManagedAgent] {
        get { agentsSnapshot?.value ?? [] }
        set {
            if newValue.isEmpty {
                agentsSnapshot = nil
            } else if newValue != agentsSnapshot?.value {
                agentsSnapshot = WorktreeColdSnapshot(newValue)
            }
        }
    }
    /// A native writer handed to a destination may only be retried there.
    public var conversationDestinations: [String: UUID]?
    public var conversationGrantSigners: [String: RemoteIdentityFingerprint]?
    public var conversationWriterHosts: [String: RemoteIdentityFingerprint]?
    public var conversationEpochs: [String: UInt64]?
    /// The signed handoff identifies the source's paired SSH client key for recurring backups.
    public var runnerClaudeRevision: String?
    public var conversationParents: [String: RemoteIdentityFingerprint]?
    private var workspaceLayoutSnapshot: WorktreeColdSnapshot<WorkspaceLayout<PaneSlotID>>?
    public var workspaceLayout: WorkspaceLayout<PaneSlotID>? {
        get { workspaceLayoutSnapshot?.value }
        set {
            if newValue == workspaceLayoutSnapshot?.value { return }
            workspaceLayoutSnapshot = newValue.map {
                WorktreeColdSnapshot($0, externalize: Self.shouldExternalizeWorkspaceLayout($0))
            }
        }
    }
    /// Native agent ID to the history input that started its current turn; only agents mid user-started turn appear.
    public private(set) var activeTurnInputs: [String: UUID]?
    /// Last title and PWD for running panes, saved at application quit.
    public var paneTitleMetadata: [PaneSlotID: PaneTitleMetadata]
    public var splitTree: SplitTree
    public var focusedPaneSlotID: PaneSlotID?
    /// The pane that owns worktree-level startup behavior such as a
    /// worktree-level startup command. Unlike `focusedPaneSlotID`, this
    /// does not change as the user moves focus between panes. Persisting
    /// the slot keeps the same pane primary across worktree stops, app
    /// launches, and zmx restarts.
    public var primaryPaneSlotID: PaneSlotID?

    /// Most recent creation, attention, agent progress, or agent stop time. Drives
    /// the sidebar's recent-activity worktree order.
    public var lastActivity: Date? {
        var times = paneAttention.values.map(\.timestamp)
        if let createdAt { times.append(createdAt) }
        if let attention { times.append(attention.timestamp) }
        times += agentProgressTimes.values.map(Date.init(timeIntervalSinceReferenceDate:))
        times += [unseenAgentStop, lastAgentStop].compactMap { $0 }.map { Date(timeIntervalSinceReferenceDate: $0.timestamp) }
        return times.max()
    }

    public init(
        path: String,
        branch: String,
        state: WorktreeState = .closed,
        createdAt: Date? = nil,
        creationOrigin: WorktreeHistory.Origin? = nil,
        staleSince: Date? = nil,
        attention: Attention? = nil,
        splitTree: SplitTree = SplitTree(root: nil)
    ) {
        self.id = UUID()
        self.path = path
        self.branch = branch
        self.emoji = nil
        self.emojiSource = nil
        self.createdAt = createdAt
        let origin = creationOrigin ?? createdAt.map { .init(date: $0, source: .unknown) }
        self.historySnapshot = origin.map { WorktreeHistorySnapshot(WorktreeHistory(origin: $0)) }
        self.creationProgress = nil
        self.state = state
        self.staleSince = state == .stale ? (staleSince ?? Date()) : nil
        self.attention = attention
        self.unseenAgentStop = nil
        self.lastAgentStop = nil
        self.briefSnapshot = nil
        self.drawingSnapshot = nil
        self.agentsSnapshot = nil
        self.agentProgressTimes = [:]
        self.consumedAgentReports = [:]
        self.paneAttention = [:]
        self.paneSessions = [:]
        self.paneTitleMetadata = [:]
        self.splitTree = splitTree
        self.workspaceLayoutSnapshot = splitTree.root == nil
            ? WorktreeColdSnapshot(WorkspaceLayout(), externalize: false)
            : nil
        self.focusedPaneSlotID = nil
        self.primaryPaneSlotID = nil
    }

    // Custom Decodable so fields added after the initial release are
    // optional on disk. Older persisted blobs don't carry those keys;
    // defaulting lets existing users keep their saved split trees across
    // upgrades rather than failing to decode and silently losing
    // everything.
    private enum CodingKeys: String, CodingKey {
        case historySnapshot = "history"
        case briefSnapshot = "brief"
        case agentsSnapshot = "agents"
        case drawingSnapshot = "drawing"
        case workspaceLayoutSnapshot = "workspaceLayout"
        case id, path, branch, customName, awaitingAgentName, emoji, emojiSource, drawingHue, emojiChosenByUser, queue, queueDelivery, isPinned, pinnedRank, autoTrackEnabled, autoTrackLastAttempt, createdAt, creationProgress, state, staleSince, attention, unseenAgentStop, unreadAgentNotices, lastAgentStop, agentProgressTimes, consumedAgentReports, paneAttention, dismissedPrompts,
             paneSessions, paneTitleMetadata, splitTree, primaryPaneSlotID, conversationDestinations, conversationGrantSigners, conversationWriterHosts, conversationEpochs, conversationParents, runnerClaudeRevision, activeTurnInputs
        case focusedPaneSlotID = "focusedTerminalID"
    }

    private static func shouldExternalizeWorkspaceLayout(_ layout: WorkspaceLayout<PaneSlotID>) -> Bool {
        layout.root != nil || !layout.groups.isEmpty || !layout.terminals.isEmpty
            || layout.selectedTerminal != nil || layout.lastAgent != nil || layout.focusedSession != nil
            || layout.drawerVisible || layout.drawerHeight != 240
            || layout.chatSessions?.isEmpty == false || layout.galleryVisible != nil
    }

    private enum ColdDecodeResult<Value: Codable & Sendable & Equatable> {
        case absent
        case skippedSidecar
        case value(WorktreeColdSnapshot<Value>)
    }

    private static func decodeColdSnapshot<Value: Codable & Sendable & Equatable>(
        _ type: Value.Type,
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        decoder: Decoder,
        externalize: (Value) -> Bool = { _ in true }
    ) throws -> ColdDecodeResult<Value> {
        guard container.contains(key) else { return .absent }
        if try container.decodeNil(forKey: key) { return .absent }
        if let nested = try? container.nestedContainer(keyedBy: WorktreeColdSidecarKey.self, forKey: key),
           let id = try nested.decodeIfPresent(UUID.self, forKey: .sidecar) {
            guard let store = decoder.userInfo[WorktreeColdStore.key] as? WorktreeColdStore else {
                return .skippedSidecar
            }
            guard let value = store.read(Value.self, revision: id) else {
                return .skippedSidecar
            }
            return .value(WorktreeColdSnapshot(value, revision: id, externalize: externalize(value)))
        }
        let value = try container.decode(Value.self, forKey: key)
        return .value(WorktreeColdSnapshot(value, externalize: externalize(value)))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        conversationGrantSigners = try container.decodeIfPresent([String: RemoteIdentityFingerprint].self, forKey: .conversationGrantSigners)
        conversationWriterHosts = try container.decodeIfPresent([String: RemoteIdentityFingerprint].self, forKey: .conversationWriterHosts)
        conversationEpochs = try container.decodeIfPresent([String: UInt64].self, forKey: .conversationEpochs)
        runnerClaudeRevision = try container.decodeIfPresent(String.self, forKey: .runnerClaudeRevision)
        conversationParents = try container.decodeIfPresent([String: RemoteIdentityFingerprint].self, forKey: .conversationParents)
        conversationDestinations = try container.decodeIfPresent([String: UUID].self, forKey: .conversationDestinations)
        activeTurnInputs = try container.decodeIfPresent([String: UUID].self, forKey: .activeTurnInputs)
        switch try Self.decodeColdSnapshot([ManagedAgent].self, from: container, forKey: .agentsSnapshot, decoder: decoder) {
        case .value(let snapshot) where !snapshot.value.isEmpty:
            self.agentsSnapshot = snapshot
        case .absent, .skippedSidecar, .value:
            self.agentsSnapshot = nil
        }
        switch try Self.decodeColdSnapshot(
            WorkspaceLayout<PaneSlotID>.self,
            from: container,
            forKey: .workspaceLayoutSnapshot,
            decoder: decoder,
            externalize: Self.shouldExternalizeWorkspaceLayout
        ) {
        case .value(let snapshot):
            self.workspaceLayoutSnapshot = snapshot
        case .absent, .skippedSidecar:
            self.workspaceLayoutSnapshot = nil
        }
        self.path = try container.decode(String.self, forKey: .path)
        self.branch = try container.decode(String.self, forKey: .branch)
        self.awaitingAgentName = try container.decodeIfPresent(Bool.self, forKey: .awaitingAgentName)
        self.customName = try container.decodeIfPresent(String.self, forKey: .customName)
        self.emoji = try container.decodeIfPresent(String.self, forKey: .emoji)
        self.emojiSource = try container.decodeIfPresent(WorktreeEmojiSource.self, forKey: .emojiSource)
        switch try Self.decodeColdSnapshot(WorktreeDrawing.self, from: container, forKey: .drawingSnapshot, decoder: decoder) {
        case .value(let snapshot):
            self.drawingSnapshot = snapshot
        case .absent, .skippedSidecar:
            self.drawingSnapshot = nil
        }
        self.drawingHue = try container.decodeIfPresent(Double.self, forKey: .drawingHue)
        self.emojiChosenByUser = try container.decodeIfPresent(Bool.self, forKey: .emojiChosenByUser) ?? false
        self.queue = try container.decodeIfPresent(WorktreeQueue.self, forKey: .queue)
        self.queueDelivery = try container.decodeIfPresent(WorktreeCheckOwner.self, forKey: .queueDelivery)
        self.isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.pinnedRank = try container.decodeIfPresent(String.self, forKey: .pinnedRank)
        self.autoTrackEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoTrackEnabled) ?? false
        self.autoTrackLastAttempt = try container.decodeIfPresent(GitAutoTracking.Target.self, forKey: .autoTrackLastAttempt)
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        self.historySnapshot = try container.decodeIfPresent(WorktreeHistorySnapshot.self, forKey: .historySnapshot)
            ?? createdAt.map { WorktreeHistorySnapshot(WorktreeHistory(origin: .init(date: $0, source: .unknown))) }
        self.creationProgress = try container.decodeIfPresent(WorktreeCreationProgress.self, forKey: .creationProgress)
        self.creationProgress?.interruptAfterRestart()
        self.state = try container.decode(WorktreeState.self, forKey: .state)
        self.staleSince = try container.decodeIfPresent(Date.self, forKey: .staleSince)
        self.attention = try container.decodeIfPresent(Attention.self, forKey: .attention)
        self.unseenAgentStop = try container.decodeIfPresent(SidebarAgentStop.self, forKey: .unseenAgentStop)
        self.unreadAgentNotices = try container.decodeIfPresent([SidebarAgentStop].self, forKey: .unreadAgentNotices) ?? []
        self.lastAgentStop = try container.decodeIfPresent(SidebarAgentStop.self, forKey: .lastAgentStop)
        let legacyReport = [lastAgentStop, unseenAgentStop].compactMap { $0 }
            .filter { $0.recap != nil && $0.recap?.contextUpdate == nil }.max { $0.timestamp < $1.timestamp }
        switch try Self.decodeColdSnapshot(WorktreeBrief.self, from: container, forKey: .briefSnapshot, decoder: decoder) {
        case .value(let snapshot):
            self.briefSnapshot = snapshot
        case .skippedSidecar:
            self.briefSnapshot = nil
        case .absent:
            self.briefSnapshot = legacyReport.flatMap { stop in
                stop.recap.map { WorktreeColdSnapshot(WorktreeBrief(recap: $0, at: stop.stoppedAt)) }
            }
        }
        self.agentProgressTimes = try container.decodeIfPresent([String: Double].self, forKey: .agentProgressTimes) ?? [:]
        self.consumedAgentReports = try container.decodeIfPresent([String: ConsumedAgentReport].self, forKey: .consumedAgentReports) ?? [:]
        dismissedPrompts = try container.decodeIfPresent([PaneSlotID: Attention].self, forKey: .dismissedPrompts)
        self.paneAttention = try container.decodeIfPresent(
            [PaneSlotID: Attention].self,
            forKey: .paneAttention
        ) ?? [:]
        self.paneSessions = try container.decodeIfPresent(
            [PaneSlotID: PaneSessionID].self,
            forKey: .paneSessions
        ) ?? [:]
        self.paneTitleMetadata = try container.decodeIfPresent(
            [PaneSlotID: PaneTitleMetadata].self,
            forKey: .paneTitleMetadata
        ) ?? [:]
        self.splitTree = try container.decode(SplitTree.self, forKey: .splitTree)
        // A layout derived from a split tree with a repeated slot repeats it too. Derive it again.
        if let sessions = workspaceLayout?.sessions, Set(sessions).count != sessions.count {
            workspaceLayoutSnapshot = nil
        }
        self.focusedPaneSlotID = try container.decodeIfPresent(
            PaneSlotID.self,
            forKey: .focusedPaneSlotID
        )
        self.primaryPaneSlotID = try container.decodeIfPresent(
            PaneSlotID.self,
            forKey: .primaryPaneSlotID
        )
    }

    /// True when this worktree is requesting attention at either scope — a
    /// worktree-level ping (`graftty notify`) or any per-pane badge — from
    /// any `AttentionSource`, or an unseen agent stop. Single home for the predicate so worktree
    /// navigation (KBD-5) and any other consumer can't drift on scope.
    public var hasAttention: Bool {
        attention != nil || !paneAttention.isEmpty || unseenAgentStop?.requestsAttention == true || !unreadAgentNotices.isEmpty
    }

    /// Only a recap newer than the brief may change it or the worktree's drawing.
    public func isNewerThanBrief(_ reportedAt: Date) -> Bool {
        brief.map { $0.updatedAt < reportedAt.timeIntervalSinceReferenceDate } ?? true
    }

    /// Report content persists independently of unread completion attention.
    public mutating func recordAgentRecap(_ recap: AttentionRecap, at reportedAt: Date,
                                          agentID: String? = nil, codeChurn: WorktreeBrief.CodeChurn? = nil) {
        guard recap.contextUpdate != nil || isNewerThanBrief(reportedAt) else { return }
        if let update = recap.contextUpdate, brief == nil, update.purpose == nil || update.now == nil { return }
        if brief == nil { brief = WorktreeBrief(recap: recap, at: reportedAt, agentID: agentID, codeChurn: codeChurn) }
        else {
            let boundary = history?.inputs.last(where: { $0.timestamp <= reportedAt.timeIntervalSinceReferenceDate })
                .map { Date(timeIntervalSinceReferenceDate: $0.timestamp) }
            brief?.update(recap, at: reportedAt, preservingCheckpointBefore: boundary,
                          agentID: agentID, codeChurn: codeChurn)
        }
    }

    public mutating func recordAgentStop(_ stop: SidebarAgentStop, recapReportedAt: Date? = nil, updatesContext: Bool = true) {
        if updatesContext, let recap = stop.recap {
            recordAgentRecap(recap, at: recapReportedAt ?? stop.stoppedAt)
        }
        var composed = stop
        if let recap = stop.recap, let brief { composed.recap = brief.snapshot(attentionFrom: recap) }
        if composed.notice != nil {
            if !unreadAgentNotices.contains(where: { $0.occurrence == composed.occurrence }) { unreadAgentNotices.append(composed) }
        } else if composed.question != nil || unseenAgentStop?.question == nil || unseenAgentStop?.providerSessionKey == composed.providerSessionKey {
            unseenAgentStop = composed
        }
        if lastAgentStop.map({ $0.timestamp <= composed.timestamp }) ?? true { lastAgentStop = composed }
    }

    /// Links a question to its document unless another stop has replaced it.
    @discardableResult
    public mutating func setQuestionPreview(_ id: UUID, for occurrence: SidebarAttentionOccurrence) -> Bool {
        guard unseenAgentStop?.occurrence == occurrence else { return false }
        unseenAgentStop?.questionPreviewID = id
        if lastAgentStop?.occurrence == occurrence { lastAgentStop?.questionPreviewID = id }
        return true
    }

    public mutating func expectLaunchPrompt(_ prompt: String, runtime: TeamHookRuntime) {
        updateHistory { $0.expectLaunchPrompt(prompt, runtime: runtime.rawValue) }
    }

    public mutating func expectLaunchPrompt(_ prompt: WorktreeHistory.LaunchPrompt, in session: PaneSessionID?) {
        updateHistory { $0.expectLaunchPrompt(prompt, paneSessionName: session.map(ZmxLauncher.sessionName(for:))) }
    }

    public mutating func bindExpectedLaunch(to session: PaneSessionID) {
        updateHistory { $0.bindExpectedLaunch(to: ZmxLauncher.sessionName(for: session)) }
    }

    public mutating func cancelExpectedLaunch() {
        updateHistory { $0.cancelExpectedLaunch() }
    }

    public mutating func endExpectedLaunch(in session: PaneSessionID) {
        updateHistory { $0.endExpectedLaunches(in: [ZmxLauncher.sessionName(for: session)], at: Date()) }
    }

    public mutating func recordUserInput(_ input: WorktreeHistory.UserInput) {
        updateHistory { $0.record(input) }
    }

    /// Records a progress event's input with its agent and session (CONTEXT-106). A user prompt marks that
    /// agent's active turn; a prompt without input, or not from the user, ends it. Transcript-only input has no agent.
    @discardableResult
    public mutating func recordTurnProgress(input: WorktreeHistory.UserInput?, agentID: String?, sessionID: String?,
                                            hookEvent: TeamHookEvent?, paneSessionName: String? = nil) -> Bool {
        var ignored = false
        return recordTurnProgress(
            input: input, agentID: agentID, sessionID: sessionID,
            hookEvent: hookEvent, paneSessionName: paneSessionName, didMutate: &ignored
        )
    }

    @discardableResult
    public mutating func recordTurnProgress(input: WorktreeHistory.UserInput?, agentID: String?, sessionID: String?,
                                            hookEvent: TeamHookEvent?, paneSessionName: String? = nil,
                                            didMutate: inout Bool) -> Bool {
        var userInputID: UUID?
        if let attributed = input?.attributed(agentID: agentID, sessionID: sessionID) {
            let boundPane = paneSessionName ?? agents.first { agent in
                agent.provider.rawValue == attributed.runtime && agent.status != .closed
                    && ((agentID != nil && agent.nativeAgentID == agentID)
                        || (sessionID != nil && agent.providerSessionID == sessionID))
            }?.paneSessionID.map(ZmxLauncher.sessionName(for:))
            if updateHistory({ $0.record(attributed, paneSessionName: boundPane) }) {
                didMutate = true
            }
            if attributed.isFromUser, history?.suppressedLaunchInput(attributed.id) != true {
                userInputID = attributed.id
            }
        }
        if let agentID, hookEvent == .userPromptSubmit {
            if setActiveTurn(userInputID, for: agentID) {
                didMutate = true
            }
        }
        return userInputID != nil
    }

    @discardableResult
    public mutating func recordTurnStop(agentID: String?) -> Bool {
        guard let agentID else { return false }
        return setActiveTurn(nil, for: agentID)
    }

    /// The stored input that started the agent's current turn; nil once evicted from history.
    public func activeTurnInput(for nativeAgentID: String) -> WorktreeHistory.UserInput? {
        guard let id = activeTurnInputs?[nativeAgentID] else { return nil }
        return history?.inputs.first { $0.id == id }
    }

    @discardableResult
    private mutating func setActiveTurn(_ id: UUID?, for agentID: String) -> Bool {
        if activeTurnInputs?[agentID] == id { return false }
        var map = activeTurnInputs ?? [:]
        map[agentID] = id
        activeTurnInputs = map.isEmpty ? nil : map
        return true
    }

    /// Records what a pull request poll saw; true when the history changed (CONTEXT-91).
    @discardableResult
    public mutating func observeForge(_ info: PRInfo?, at date: Date) -> Bool {
        let observation = info.map {
            ForgeObservation(number: $0.number, title: $0.title,
                             state: $0.state == .merged ? .merged : $0.state == .closed ? .closed : .open,
                             headSHA: $0.headSHA, checks: $0.checks == .none ? nil : $0.checks.rawValue)
        }
        return updateHistory { $0.observeForge(observation, at: date) }
    }

    @discardableResult
    public mutating func recordAgentResponse(_ response: WorktreeHistory.AgentResponse) -> Bool {
        updateHistory { $0.record(response) }
    }

    /// Single setter for attention: pane-scoped when `pane` is non-nil,
    /// worktree-scoped otherwise. All three sources (agent-stop, user
    /// notify, command-finished) route through here so the scoping rule
    /// lives in one place. Prompts still open there stay behind it (AGENT-3.61).
    public mutating func setAttention(_ attention: Attention, pane: PaneSlotID?) {
        if let pane {
            if attention.source == .commandFinished { dismissedPrompts?[pane] = nil }
            paneAttention[pane] = attention.covering(paneAttention[pane])
        } else {
            self.attention = attention.covering(self.attention)
        }
    }

    /// @spec AGENT-3.7: While provider-owned needs-input attention remains unacknowledged at a pane or worktree target, repeated signals from the same stable provider session shall keep that attention and its time, name the most recent request, and post no other desktop notification.
    /// Records one provider attention transition per target and provider
    /// session. A different provider session may own a later request at the
    /// same target; suppressing it would hide a real prompt.
    @discardableResult
    public mutating func setAgentStopAttentionIfAbsent(
        _ attention: Attention,
        pane: PaneSlotID?
    ) -> Bool {
        let existing: Attention?
        if let pane {
            existing = paneAttention[pane]
        } else {
            existing = self.attention
        }
        var attention = attention
        if let existing, existing.source == .commandFinished, existing.timestamp >= attention.timestamp { return false }
        if attention.isSubagentPrompt {
            if let pane, let dismissed = dismissedPrompts?[pane]?.openItems.first(where: {
                $0.providerSessionKey == attention.providerSessionKey
            }) {
                guard attention.timestamp > dismissed.timestamp else { return false }
                attention.waitForBatch = true
            }
        } else if let pane, let dismissed = dismissedPrompts?[pane] {
            guard !dismissed.isSecondDelivery(attention) else { return false }
            attention.waitForBatchIfRepeating(dismissed)
        }
        if let updated = existing?.recordingOverlap(with: attention) {
            if let pane { paneAttention[pane] = updated } else { self.attention = updated }
            return false
        }
        setAttention(attention, pane: pane)
        return true
    }

    /// Viewing a worktree clears notifications. Stopped agents still need
    /// attention until the user leaves (`leaveAttention`), provider progress,
    /// or explicit occurrence dismissal.
    public mutating func viewAttention() {
        updateAttention { $0.removing { $0.source != .agentStop } }
    }

    /// Replaces every worktree- and pane-scoped item with what `body` leaves of it.
    @discardableResult
    private mutating func updateAttention(_ body: (Attention) -> Attention?) -> Bool {
        let (oldAttention, oldPaneAttention, oldDismissed) = (attention, paneAttention, dismissedPrompts)
        attention = oldAttention.flatMap(body)
        paneAttention = oldPaneAttention.compactMapValues(body)
        dismissedPrompts = oldDismissed?.compactMapValues(body)
        return attention != oldAttention || paneAttention != oldPaneAttention || dismissedPrompts != oldDismissed
    }

    /// STATE-2.13: leaving a worktree for another means its finished turn was
    /// seen. A turn that asks something stays until answered or dismissed.
    public mutating func leaveAttention() {
        if unseenAgentStop?.question == nil {
            unseenAgentStop = nil
        }
    }

    /// Viewing a pane clears its notification while preserving agent requests.
    @discardableResult
    public mutating func viewPaneAttention(_ pane: PaneSlotID) -> Bool {
        guard let existing = paneAttention[pane], existing.source != .agentStop else { return false }
        paneAttention[pane] = existing.removing { $0.source != .agentStop }
        return true
    }

    /// Explicitly acknowledges every request and notification on the worktree.
    public mutating func acknowledgeAttention() {
        unseenAgentStop = nil
        unreadAgentNotices.removeAll()
        attention = nil
        for (pane, shown) in paneAttention { rememberDismissed(shown, in: pane) }
        paneAttention.removeAll()
    }

    /// Explicitly acknowledges the stopped turn and the chosen pane's attention.
    @discardableResult
    public mutating func acknowledgePaneAttention(_ pane: PaneSlotID) -> Bool {
        var changed = false
        if unseenAgentStop != nil {
            unseenAgentStop = nil
            changed = true
        }
        let noticeCount = unreadAgentNotices.count
        unreadAgentNotices.removeAll { $0.paneSlotID == pane.id.uuidString }
        if unreadAgentNotices.count != noticeCount { changed = true }
        if let shown = paneAttention.removeValue(forKey: pane) {
            rememberDismissed(shown, in: pane)
            changed = true
        }
        return changed
    }

    /// A prompt to an agent is the user's answer to what it left for review (CONTEXT-103).
    @discardableResult
    public mutating func dismissNotices(promptedSessionKey: String?, at promptedAt: Date = Date()) -> Bool {
        guard let promptedSessionKey, !unreadAgentNotices.isEmpty else { return false }
        let before = unreadAgentNotices.count
        unreadAgentNotices.removeAll { $0.providerSessionKey == promptedSessionKey && $0.stoppedAt <= promptedAt }
        return unreadAgentNotices.count != before
    }

    /// @spec AGENT-3.4: When a provider reports SessionStart, UserPromptSubmit, PostToolUse, or PostToolUseFailure, the application shall clear that session's stopped-turn attention and the prompts that AGENT-3.68 says are over, and older unowned legacy attention, while preserving other identified sessions, user notifications, and command-finished markers.
    /// Finds attention by its persisted owner rather than re-resolving the
    /// provider's current pane, which may have moved since the prompt began.
    @discardableResult
    public mutating func clearAgentStopAttention(
        providerSessionKey: String?,
        ended: AgentPromptEnd = .all,
        progressedAt: Date = Date()
    ) -> Bool {
        guard let providerSessionKey else { return false }
        var changed = false
        let timestamp = progressedAt.timeIntervalSinceReferenceDate
        let previousProgress = agentProgressTimes[providerSessionKey]
        let previousStop = lastAgentStop ?? unseenAgentStop
        let resumedStop = previousStop.flatMap { stop -> SidebarAgentStop? in
            stop.providerSessionKey == nil || stop.providerSessionKey == providerSessionKey ? stop : nil
        }
        let shouldRecordProgress: Bool
        if let previousProgress {
            // A sibling's stop can replace lastAgentStop while this session's notice remains unread.
            shouldRecordProgress = timestamp > previousProgress
                && ((resumedStop?.timestamp ?? -.infinity) > previousProgress
                    || unreadAgentNotices.contains {
                        $0.providerSessionKey == providerSessionKey && $0.timestamp > previousProgress && $0.timestamp <= timestamp
                    })
        } else {
            shouldRecordProgress = true
        }
        if shouldRecordProgress {
            agentProgressTimes[providerSessionKey] = timestamp
            if agentProgressTimes.count > 20,
               let oldest = agentProgressTimes.min(by: { $0.value < $1.value })?.key {
                agentProgressTimes.removeValue(forKey: oldest)
            }
            changed = true
        }
        // Older saved stops have no owner. Since there is only one stop card
        // per worktree, prefer clearing an ambiguous legacy card when any
        // agent makes progress here rather than showing a false stopped state.
        if let stop = unseenAgentStop,
           stop.stoppedAt <= progressedAt,
           (stop.providerSessionKey == nil || stop.providerSessionKey == providerSessionKey) {
            unseenAgentStop = nil
            changed = true
        }
        // Restored overlays predating session ownership use the same
        // timestamp-guarded fallback as legacy stopped-turn reports above.
        let cleared = updateAttention {
            $0.removing { $0.source == .agentStop && $0.providerSessionKey == nil && $0.timestamp <= progressedAt }?
                .ending(ended, of: { $0.providerSessionKey == providerSessionKey }, at: progressedAt)
        }
        return changed || cleared
    }

    @discardableResult
    mutating func endPrompts(_ end: AgentPromptEnd, ownedBy sessionKey: String, at date: Date) -> Bool {
        updateAttention { $0.ending(end, of: { $0.providerSessionKey == sessionKey }, at: date) }
    }

    /// Clears the prompt a subagent raised for one tool call, all of its prompts
    /// when `toolCall` is nil, or every subagent prompt of the session when
    /// `subagentID` is nil. Subagents never own a stopped turn, so this leaves
    /// the stop card and progress times alone.
    @discardableResult
    public mutating func clearSubagentAttention(
        parentSessionKey: String?, subagentID: String?, toolCall: String? = nil, progressedAt: Date = Date()
    ) -> Bool {
        guard let parentSessionKey else { return false }
        func isCleared(_ attention: Attention) -> Bool {
            guard attention.source == .agentStop, attention.timestamp <= progressedAt,
                  let key = attention.providerSessionKey else { return false }
            guard let subagentID, let toolCall else {
                return key.hasPrefix(AgentHookAttentionIdentity.subagentPrefix(parent: parentSessionKey, subagentID: subagentID))
            }
            return attention.waitForBatch != true && key == AgentHookAttentionIdentity.subagentKey(
                parent: parentSessionKey, subagentID: subagentID, toolCall: toolCall)
        }
        return updateAttention { $0.removing(where: isCleared) }
    }

    /// A different session in the pane means the old one's Stop, which would
    /// have cleared its subagents' prompts, can no longer arrive (as in AGENT-2.12).
    @discardableResult
    public mutating func clearSupersededSubagentAttention(pane: PaneSlotID, currentSessionKey: String,
                                                          progressedAt: Date = Date()) -> Bool {
        let current = AgentHookAttentionIdentity.subagentPrefix(parent: currentSessionKey)
        func superseded(_ prompt: Attention) -> Bool {
            prompt.isSubagentPrompt && prompt.timestamp <= progressedAt && prompt.providerSessionKey?.hasPrefix(current) == false
        }
        let existing = paneAttention[pane], dismissed = dismissedPrompts?[pane]
        paneAttention[pane] = existing?.removing(where: superseded)
        dismissedPrompts?[pane] = dismissed?.removing {
            $0.timestamp <= progressedAt && $0.providerSessionKey.map {
                !AgentHookAttentionIdentity.isOwned($0, bySession: currentSessionKey)
            } == true
        }
        return paneAttention[pane] != existing || dismissedPrompts?[pane] != dismissed
    }

    /// Dismisses what the pane, or the worktree when `pane` is nil, shows now.
    /// A prompt still open behind it shows next (AGENT-3.61).
    @discardableResult
    mutating func dismissShownAttention(pane: PaneSlotID?) -> Bool {
        guard let shown = pane.map({ paneAttention[$0] }) ?? attention else { return false }
        if let pane, shown.source == .agentStop { rememberDismissed(shown.openItems[0], in: pane) }
        let rest = shown.dismissingShown()
        if let pane { paneAttention[pane] = rest } else { attention = rest }
        return true
    }

    /// Clears the worktree-scoped attention overlay iff it still has the
    /// given `timestamp`. Used by the auto-clear timer scheduled for a
    /// `--clear-after` notification: if the attention has been replaced
    /// by a newer `notify` in the meantime, or cleared manually, the
    /// pending timer must leave the current state alone.
    @discardableResult
    public mutating func clearAttentionIfTimestamp(_ timestamp: Date) -> Bool {
        guard let existing = attention, existing.timestamp == timestamp, existing.source != .agentStop else { return false }
        attention = existing.dismissingShown()
        return true
    }

    /// Clears the pane-scoped attention overlay for `terminalID` iff it
    /// still has the given `timestamp`. Same STATE-2.6 invariant as
    /// `clearAttentionIfTimestamp`, applied to shell-integration pings
    /// (`COMMAND_FINISHED` events) that target a specific pane rather
    /// than the worktree slot.
    @discardableResult
    public mutating func clearPaneAttentionIfTimestamp(
        _ timestamp: Date,
        for terminalID: PaneSlotID
    ) -> Bool {
        guard let existing = paneAttention[terminalID], existing.timestamp == timestamp, existing.source != .agentStop else { return false }
        paneAttention[terminalID] = existing.dismissingShown()
        return true
    }

    @discardableResult
    public mutating func ensurePaneSession(for slot: PaneSlotID) -> PaneSessionID {
        if let existing = paneSessions[slot] {
            return existing
        }

        let session = PaneSessionID()
        paneSessions[slot] = session
        return session
    }

    public mutating func ensurePaneSessionsForRunningRestore() {
        guard state == .running else { return }

        for slot in splitTree.allLeaves where paneSessions[slot] == nil {
            paneSessions[slot] = .migratedFromLegacySlot(slot)
        }
    }

    public mutating func clearPaneSession(for slot: PaneSlotID) {
        dismissedPrompts?[slot] = nil
        if let session = paneSessions.removeValue(forKey: slot) {
            endExpectedLaunch(in: session)
        }
    }

    @discardableResult
    public mutating func takePaneSession(for slot: PaneSlotID) -> PaneSessionID? {
        paneSessions.removeValue(forKey: slot)
    }

    public mutating func recordPaneSession(_ session: PaneSessionID, for slot: PaneSlotID) {
        paneSessions[slot] = session
    }

    @discardableResult
    public mutating func movePaneSession(
        for slot: PaneSlotID,
        to target: inout WorktreeEntry
    ) -> PaneSessionID? {
        // The dialog travels with the terminal. Ordinary badges belong to the source.
        let prompts = paneAttention.removeValue(forKey: slot)?.removing { $0.source != .agentStop }
        guard let session = takePaneSession(for: slot) else { return nil }
        target.paneAttention[slot] = prompts
        if let prompts = dismissedPrompts?.removeValue(forKey: slot) { target.rememberDismissed(prompts, in: slot) }
        target.recordPaneSession(session, for: slot)
        return session
    }

    public mutating func clearAllPaneSessions() {
        dismissedPrompts = nil
        let sessions = Set(paneSessions.values.map(ZmxLauncher.sessionName(for:)))
        paneSessions.removeAll()
        updateHistory { $0.endExpectedLaunches(in: sessions, at: Date()) }
    }

    /// Return the persisted primary pane when it is still part of the
    /// current split tree.
    public var primaryPane: PaneSlotID? {
        guard let primaryPaneSlotID,
              splitTree.containsLeaf(primaryPaneSlotID) else {
            return nil
        }
        return primaryPaneSlotID
    }

    /// Preserve a valid persisted primary pane, or elect and persist a
    /// replacement. A valid focused pane is the migration fallback for
    /// state written before `primaryPaneSlotID` existed; otherwise tree
    /// order provides a deterministic choice. An empty tree has no
    /// primary pane.
    @discardableResult
    public mutating func ensurePrimaryPane() -> PaneSlotID? {
        if let primaryPane {
            return primaryPane
        }
        let replacement: PaneSlotID?
        if let focusedPaneSlotID,
           splitTree.containsLeaf(focusedPaneSlotID) {
            replacement = focusedPaneSlotID
        } else {
            replacement = splitTree.allLeaves.first
        }
        primaryPaneSlotID = replacement
        return replacement
    }

    /// Inverts `paneSessions` to find the pane slot whose zmx session name
    /// matches `sessionName` (the `ZMX_SESSION` an agent inherited). Shared
    /// by busy/idle rendering, agent-stop attribution, and `notify --session`.
    public func paneSlot(forSessionName sessionName: String) -> PaneSlotID? {
        for (slot, paneSession) in paneSessions
        where ZmxLauncher.sessionName(for: paneSession) == sessionName {
            return slot
        }
        return nil
    }

    /// Records a real non-stale → stale transition. Repeated deletion
    /// signals keep the original timestamp so noisy FSEvents cannot extend
    /// the one-hour auto-dismiss grace period indefinitely.
    public mutating func markStale(at date: Date = Date()) {
        if state != .stale || staleSince == nil {
            staleSince = date
        }
        state = .stale
        queue = nil
        queueDelivery = nil
    }

    /// Transitions this entry from `.stale` back to `.closed`, returning
    /// the list of leaf `PaneSlotID`s whose surfaces the caller MUST
    /// destroy via `TerminalManager.destroySurfaces(terminalIDs:)` before
    /// the UI re-creates the worktree (`GIT-3.9`).
    ///
    /// When a worktree went stale *while running* (`GIT-3.4` keeps its
    /// Ghostty surfaces alive across the stale transition), those
    /// surfaces are still registered in `TerminalManager`. The resurrect
    /// path then creates a *new* `PaneSlotID` and a *new* surface, which
    /// leaves the old surfaces orphan: their render/io/kqueue threads
    /// keep running forever. On macOS this has been observed to corrupt
    /// libghostty's internal `os_unfair_lock` during window resize and
    /// SIGKILL the app.
    ///
    /// Returning the old leaves from the same mutation that clears
    /// `splitTree` forces the caller to either destroy them or
    /// deliberately drop them — silently clearing the tree in-place (the
    /// pre-`GIT-3.9` shape) is no longer spellable from the outside.
    @discardableResult
    public mutating func prepareForResurrection() -> [PaneSlotID] {
        let oldLeaves = splitTree.allLeaves
        state = .closed
        staleSince = nil
        splitTree = SplitTree(root: nil)
        focusedPaneSlotID = nil
        primaryPaneSlotID = nil
        paneAttention.removeAll()
        clearAllPaneSessions()
        return oldLeaves
    }

    /// Returns the leaf `PaneSlotID`s whose surfaces the caller MUST
    /// destroy via `TerminalManager.destroySurfaces(terminalIDs:)` before
    /// removing this entry from the model (`GIT-3.10`). Same orphan-
    /// surfaces concern as `prepareForResurrection` (`GIT-3.9`), but via
    /// the Dismiss path instead of the resurrect path.
    ///
    /// `GIT-3.4` keeps terminal surfaces alive when a worktree goes
    /// stale-while-running. Dismiss (`GIT-3.6`) then removes the entry
    /// from the sidebar — but if the caller forgets to tear the
    /// surfaces down, their render/IO/kqueue threads keep running
    /// forever. Same corruption path that SIGKILL'd the app under
    /// window resize pre-`GIT-3.9`.
    ///
    /// Clearing `splitTree` / `focusedPaneSlotID` / `paneAttention`
    /// here is largely symbolic since the caller is about to drop the
    /// whole entry, but it ensures a caller that ignores the return
    /// value leaves a visibly-empty entry rather than a sidebar row
    /// that still looks populated.
    @discardableResult
    public mutating func prepareForDismissal() -> [PaneSlotID] {
        let leaves = splitTree.allLeaves
        splitTree = SplitTree(root: nil)
        focusedPaneSlotID = nil
        primaryPaneSlotID = nil
        paneAttention.removeAll()
        clearAllPaneSessions()
        return leaves
    }

    /// Transitions the entry from `.running` to `.closed` as part of the
    /// Stop menu action, dropping `paneAttention` for every pane (all
    /// panes are being destroyed; their pane-scoped badges must go per
    /// `STATE-2.11`). Leaves `splitTree`, `focusedPaneSlotID`, and
    /// `primaryPaneSlotID` alone so re-open recreates the exact same
    /// layout, focus, and primary pane at the same leaf IDs (`TERM-1.2`),
    /// and leaves the worktree-level `attention` slot alone since a
    /// CLI-notify ping is a worktree-level concern independent of which
    /// panes are alive.
    public mutating func prepareForStop() {
        state = .closed
        paneAttention.removeAll()
        paneTitleMetadata.removeAll()
        clearAllPaneSessions()
    }

    /// User-facing label for the worktree *in the context of its siblings*.
    ///
    /// Common case: the directory name the user picked when running
    /// `git worktree add ../<name>` is unique and informative, so we show
    /// the last path component.
    ///
    /// Collision case: when two worktrees of the same repo share a last
    /// component (e.g. `/Users/ben/projects/blindspots` AND
    /// `/Users/ben/.codex/worktrees/6750/blindspots` — common with tools
    /// that auto-create worktrees in namespaced directories), the label
    /// would be ambiguous. Grow the suffix one component at a time until
    /// it's unique among siblings. LAYOUT-2.15: this recurses — the
    /// pre-fix 1-level version stopped at `parent/last` and still
    /// collided for layouts like `<root>/.worktrees/<ns>/<ns>/feature`
    /// sharing both leaf and immediate parent. Falls back to the full
    /// path when no suffix length produces a unique candidate (e.g. one
    /// sibling's path is a strict suffix of another's).
    ///
    /// `siblingPaths` must include this worktree's own path; everything
    /// else is compared against the self candidate of the same depth.
    public func displayName(amongSiblingPaths siblingPaths: [String]) -> String {
        customName ?? defaultDisplayName(amongSiblingPaths: siblingPaths)
    }

    func defaultDisplayName(amongSiblingPaths siblingPaths: [String]) -> String {
        let selfComponents = WorktreeEntry.significantComponents(path)
        let fallback: String = selfComponents.last ?? branch

        let othersComponents = siblingPaths
            .filter { $0 != path }
            .map(WorktreeEntry.significantComponents)

        guard !selfComponents.isEmpty else { return fallback }

        for suffixLen in 1...selfComponents.count {
            let candidate = selfComponents.suffix(suffixLen).joined(separator: "/")
            let collides = othersComponents.contains { other in
                // Sibling must have at least as many components to produce
                // the same candidate; shorter siblings with the same
                // suffix CAN'T match at this depth.
                other.count >= suffixLen
                    && other.suffix(suffixLen).joined(separator: "/") == candidate
            }
            if !collides { return candidate }
        }
        // Exhausted: no suffix is unique. Could happen if a sibling's
        // full path equals ours (git prevents this) OR if one sibling's
        // path is strictly contained in another. Fall back to the full
        // path so SOMETHING distinguishes them.
        return path
    }

    /// Path split into components with `/` (root separator) dropped,
    /// matching NSString.pathComponents semantics minus the leading `/`
    /// entry. An empty input produces an empty array.
    private static func significantComponents(_ path: String) -> [String] {
        (path as NSString).pathComponents.filter { $0 != "/" }
    }

    /// @spec GIT-2.10
    /// When the application renders a worktree's branch name in the UI
    /// (the breadcrumb bar per `LAYOUT-1.3` and the secondary dimmed
    /// caption in the sidebar row), it shall read this property rather
    /// than `WorktreeEntry.branch`. `displayBranch` strips every Unicode
    /// bidirectional-override scalar (same ranges as `PR-5.5`) so a
    /// collaborator-controlled branch name like `"feat\u{202E}lanigiro"`
    /// — which git accepts and which propagates into `state.json` via
    /// `git worktree list --porcelain` — can't render RTL-reversed in
    /// the breadcrumb or row. `branch` itself is preserved unchanged so
    /// downstream `git` subprocess calls, `gh pr list --head <branch>`,
    /// and the `PRStatusStore.isFetchableBranch` gate keep operating on
    /// the real ref. This is the same strip-not-reject policy `PR-5.5`
    /// uses for externally-sourced text.
    public var displayBranch: String {
        BidiOverrides.stripping(branch)
    }
}

extension WorktreeEntry {
    public func iconIdentity(in repo: RepoEntry) -> WorktreeIconIdentity {
        .resolve(isMainCheckout: path == repo.path, emoji: emoji, drawingRevision: drawing?.revision,
                 emojiChosenByUser: emojiChosenByUser)
    }

    public func effectiveEmoji(in repo: RepoEntry) -> String? {
        iconIdentity(in: repo).fallbackEmoji
    }
}
