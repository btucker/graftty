import Foundation

/// Identifies the one live conversation behind an agent tab. A host rejects
/// any action whose binding no longer matches the tab's running agent.
public struct AgentChatBinding: Codable, Sendable, Hashable {
    public let agentID: String
    public let assignmentID: String
    public let conversationID: String

    public init(agentID: String, assignmentID: String, conversationID: String) {
        self.agentID = agentID
        self.assignmentID = assignmentID
        self.conversationID = conversationID
    }
}

public struct AgentChatItem: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case user, agent, reasoning, command, fileChange, tool, notice
    }

    /// Why a step did not succeed. Nil while it has no result, after a success,
    /// and from hosts that do not report it.
    public enum Outcome: String, Codable, Sendable {
        /// Permission was refused, so the step never ran.
        case declined
        case failed
        /// It was stopped. It may have run in part.
        case interrupted
    }

    /// The provider's item ID. One ID is one row, whichever view produced it.
    public let id: String
    public let turnID: String?
    public let kind: Kind
    /// Message text, command line, or a one-line summary of the activity.
    public var text: String
    /// Secondary content such as command output.
    public var detail: String?
    /// The submission ID of a message sent from Chat.
    public let submissionID: String?
    public var isComplete: Bool
    public var outcome: Outcome?
    public var isSteer: Bool?
    public var cloudPreviews: [CloudPreviewReference]?

    public init(
        id: String, turnID: String?, kind: Kind, text: String, detail: String? = nil,
        submissionID: String? = nil, isComplete: Bool, outcome: Outcome? = nil, isSteer: Bool? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.kind = kind
        self.text = text
        self.detail = detail
        self.submissionID = submissionID
        self.isComplete = isComplete
        self.outcome = outcome
        self.isSteer = isSteer
    }
}

/// One prompt in a provider request. The provider chooses the key for its reply.
public struct AgentChatQuestion: Codable, Sendable, Equatable, Identifiable {
    public struct Option: Codable, Sendable, Equatable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public let id: String
    public let text: String
    public let header: String?
    public let options: [Option]
    public let multiSelect: Bool
    public let allowsText: Bool
    /// Hosts before this value never send it, and their questions all need an answer.
    private let optional: Bool?
    public var isOptional: Bool { optional == true }

    public init(id: String, text: String, header: String? = nil, options: [Option] = [],
                multiSelect: Bool = false, allowsText: Bool = true, isOptional: Bool = false) {
        self.id = id
        self.text = text
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
        self.allowsText = allowsText
        optional = isOptional ? true : nil
    }

    private func accepts(_ values: [String]) -> Bool {
        guard !values.isEmpty, multiSelect || values.count == 1,
              Set(values).count == values.count else { return false }
        var canWrite = allowsText
        for value in values {
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            if !options.contains(where: { $0.label == value }) {
                guard canWrite else { return false }
                canWrite = false
            }
        }
        return true
    }

    public static func accepts(_ answers: [String: [String]], for questions: [Self]) -> Bool {
        !questions.isEmpty && Set(questions.map(\.id)).isSuperset(of: answers.keys) &&
            questions.allSatisfy { question in answers[question.id].map(question.accepts) ?? question.isOptional }
    }
}

/// A decision the provider is waiting for, such as a command approval.
public struct AgentChatPendingRequest: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case commandApproval, fileChangeApproval, other
    }

    public let id: String
    public let kind: Kind
    public let summary: String
    public let detail: String?
    /// False when only the provider's own terminal interface can answer it.
    public var canAnswerInChat: Bool { acceptsApproval || questions != nil }
    public let questions: [AgentChatQuestion]?
    /// The transcript item that cannot run until this is answered. Nil when the
    /// host cannot tell, or when the request is about something else.
    public var itemID: String?
    // An older viewer only understands approvals. It must offer the terminal
    // for a question, even when a newer viewer can answer it here.
    private let acceptsApproval: Bool
    private enum CodingKeys: String, CodingKey {
        case id, kind, summary, detail, questions, decisions, itemID
        case acceptsApproval = "canAnswerInChat"
    }
    /// The answers this request accepts. Nil means every decision.
    public let decisions: [AgentChatDecision]?

    public init(
        id: String, kind: Kind, summary: String, detail: String? = nil, canAnswerInChat: Bool,
        decisions: [AgentChatDecision]? = nil, itemID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.detail = detail
        self.acceptsApproval = canAnswerInChat
        self.questions = nil
        self.decisions = decisions
        self.itemID = itemID
    }

    public init(id: String, questions: [AgentChatQuestion]) {
        self.id = id
        self.kind = .other
        self.summary = questions.first?.text ?? ""
        self.detail = nil
        self.acceptsApproval = false
        self.questions = questions
        self.decisions = []
    }

    public func allows(_ decision: AgentChatDecision) -> Bool {
        if case .answers(let answers) = decision {
            return AgentChatQuestion.accepts(answers, for: questions ?? [])
        }
        return questions == nil && acceptsApproval && (decisions?.contains(decision) ?? true)
    }
}

public enum AgentChatDecision: Codable, Sendable, Equatable {
    case accept, acceptForSession, decline, cancel
    case answers([String: [String]])

    /// Keep the original approval strings on the wire and in Codex responses.
    public var approval: String? {
        switch self {
        case .accept: "accept"
        case .acceptForSession: "acceptForSession"
        case .decline: "decline"
        case .cancel: "cancel"
        case .answers: nil
        }
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let name = try? value.decode(String.self) {
            switch name {
            case "accept": self = .accept
            case "acceptForSession": self = .acceptForSession
            case "decline": self = .decline
            case "cancel": self = .cancel
            default: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown approval")
            }
        } else {
            self = .answers(try value.decode([String: [String]].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        if case .answers(let answers) = self {
            try value.encode(answers)
        } else {
            try value.encode(approval)
        }
    }
}

public enum AgentChatTurnState: String, Codable, Sendable {
    case idle, active, waitingOnRequest
}

public struct AgentChatCommand: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let argumentHint: String?
    /// The literal text that choosing this command puts in the draft.
    public let invocation: String

    public init(name: String, description: String, argumentHint: String? = nil, invocation: String? = nil) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
        self.invocation = invocation ?? "/\(name)"
    }
}

/// The slash menu's state for a draft. A slash opens the menu only as the
/// first character of the prompt, and only until the command name ends.
public struct AgentChatSlashQuery: Sendable, Equatable {
    public let matches: [AgentChatCommand]

    public init?(draft: String, commands: [AgentChatCommand]) {
        guard draft.hasPrefix("/"), !commands.isEmpty else { return nil }
        let typed = draft.dropFirst()
        guard !typed.contains(where: \.isWhitespace) else { return nil }
        let query = typed.lowercased()
        let names = commands.map { ($0, $0.name.lowercased()) }
        let prefixed = names.filter { $0.1.hasPrefix(query) }.map(\.0)
        let contained = names.filter { !$0.1.hasPrefix(query) && $0.1.contains(query) }.map(\.0)
        matches = prefixed + contained
        if matches.isEmpty { return nil }
    }

    /// The draft after choosing `command`: its invocation, ready for arguments.
    public static func draft(choosing command: AgentChatCommand) -> String {
        command.invocation + " "
    }
}

public struct AgentChatQueuedMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { submissionID }
    public let submissionID: String
    public var text: String
    public let createdAt: Date
    /// Host-owned paths for a queued native image input. Never accepted from a peer.
    package var stagedImagePaths: [String] = []
    private enum CodingKeys: String, CodingKey { case submissionID, text, createdAt }

    public init(submissionID: String, text: String, createdAt: Date) {
        self.submissionID = submissionID
        self.text = text
        self.createdAt = createdAt
    }
}

/// Everything a viewer needs to draw Chat for a conversation, as of `sequence`.
public struct AgentChatSnapshot: Codable, Sendable, Equatable {
    public let binding: AgentChatBinding
    public var items: [AgentChatItem]
    public var turnState: AgentChatTurnState
    public var requests: [AgentChatPendingRequest]
    /// Requests and run status arrive independently. A question can arrive
    /// before the provider indicates that a turn has started.
    public var canStartTurn: Bool {
        endedReason == nil && turnState == .idle && requests.isEmpty
    }
    public var commands: [AgentChatCommand]
    /// The last update folded into this snapshot.
    public var sequence: Int
    /// Set once the conversation can no longer accept input from this binding.
    public var endedReason: String?
    /// What is typed but not sent in the agent's terminal: `""` when its input
    /// is empty, nil when unknown or for providers that do not mirror it.
    public var terminalDraft: String?
    /// Nil when the host or viewer does not support the shared queue.
    public var queuedMessages: [AgentChatQueuedMessage]?
    public var supportsImages: Bool?
    public var supportsDocuments: Bool?
    public var supportsWhy: Bool?
    public var canAskWhy: Bool { supportsWhy == true && endedReason == nil }
    /// Ephemeral host session token distinguishing recreated backend instances
    /// that share the same `AgentChatBinding`. Older peers omit it.
    public var sessionToken: String?

    public init(
        binding: AgentChatBinding, items: [AgentChatItem] = [], turnState: AgentChatTurnState = .idle,
        requests: [AgentChatPendingRequest] = [], commands: [AgentChatCommand] = [],
        sequence: Int = 0, endedReason: String? = nil, terminalDraft: String? = nil,
        queuedMessages: [AgentChatQueuedMessage]? = nil,
        sessionToken: String? = nil
    ) {
        self.binding = binding
        self.items = items
        self.turnState = turnState
        self.requests = requests
        self.commands = commands
        self.sequence = sequence
        self.endedReason = endedReason
        self.terminalDraft = terminalDraft
        self.queuedMessages = queuedMessages
        self.sessionToken = sessionToken
    }
}

/// Optional behaviors a viewer can handle. A host sends a viewer only what it
/// advertised, so an older viewer never receives a message it cannot decode.
public struct AgentChatFeatures: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// The terminal's unsent input, and the `draftChanged` rejection.
    public static let terminalDraft = AgentChatFeatures(rawValue: 1 << 0)

    public static let midTurnSteering = AgentChatFeatures(rawValue: 1 << 5)

    public static let images = AgentChatFeatures(rawValue: 1 << 2)

    public static let documents = AgentChatFeatures(rawValue: 1 << 3)
    public static let why = AgentChatFeatures(rawValue: 1 << 4)

    /// Needs Attention follows pending requests without loading the transcript.
    public static let requestsOnly = AgentChatFeatures(rawValue: 1 << 1)

    /// The new conversation, in place of today's snapshot and updates.
    public static let conversation = AgentChatFeatures(rawValue: 1 << 6)

    /// Capabilities of a conversation viewer on Mac and mobile.
    public static let fullChat: AgentChatFeatures = [.terminalDraft, .midTurnSteering, .images, .documents, .why]

    private static let named: [(String, AgentChatFeatures)] = [
        ("terminalDraft", .terminalDraft), ("midTurnSteering", .midTurnSteering),
        ("images", .images), ("documents", .documents), ("why", .why), ("requestsOnly", .requestsOnly),
        ("conversation", .conversation),
    ]

    /// The features a viewer listed. Names this build does not know are ignored.
    public init(names: [String]?) {
        let names = Set(names ?? [])
        self = AgentChatFeatures(Self.named.filter { names.contains($0.0) }.map(\.1))
    }

    public var names: [String] { Self.named.filter { contains($0.1) }.map(\.0) }

    /// Whether a viewer with these features can decode `message`.
    public func allows(_ message: AgentChatServerMessage) -> Bool {
        if case .conversation = message { contains(.conversation) } else { true }
    }
}

public enum AgentChatEvent: Codable, Sendable, Equatable {
    /// Adds the item, or replaces the row that has the same ID.
    case item(AgentChatItem)
    case textDelta(itemID: String, turnID: String?, kind: AgentChatItem.Kind, delta: String)
    case turnState(AgentChatTurnState)
    case requestOpened(AgentChatPendingRequest)
    case requestResolved(id: String)
    /// The complete command list. It replaces the previous one.
    case commands([AgentChatCommand])
    /// The provider left this conversation, for example after a resume in its terminal.
    case ended(reason: String)
    /// The terminal's unsent input changed. Sent only to viewers with `.terminalDraft`.
    case terminalDraft(String?)
    /// The complete queue, sent only to viewers with midTurnSteering.
    case queuedMessages([AgentChatQueuedMessage])
}

public struct AgentChatUpdate: Codable, Sendable, Equatable {
    public let sequence: Int
    public let event: AgentChatEvent

    public init(sequence: Int, event: AgentChatEvent) {
        self.sequence = sequence
        self.event = event
    }
}

/// Folds updates into a snapshot. The host and every viewer use the same
/// reducer, so a reconnect that replays updates cannot duplicate a row.
public struct AgentChatTranscript: Sendable, Equatable {
    public private(set) var snapshot: AgentChatSnapshot

    public init(snapshot: AgentChatSnapshot) {
        self.snapshot = snapshot
    }

    /// Applies an update unless the snapshot already includes it.
    @discardableResult
    public mutating func apply(_ update: AgentChatUpdate) -> Bool {
        guard update.sequence > snapshot.sequence else { return false }
        apply(update.event)
        snapshot.sequence = update.sequence
        return true
    }

    /// Advances `snapshot.sequence` after a delta resume when the host filtered
    /// out trailing events (such as `.terminalDraft`) for this viewer.
    public mutating func advanceSequence(to sequence: Int) {
        if sequence > snapshot.sequence {
            snapshot.sequence = sequence
        }
    }

    public mutating func apply(_ event: AgentChatEvent) {
        switch event {
        case .item(let item):
            upsert(item)
        case .textDelta(let itemID, let turnID, let kind, let delta):
            // The row being streamed is nearly always the last one.
            if let index = snapshot.items.lastIndex(where: { $0.id == itemID }) {
                guard !snapshot.items[index].isComplete else { return }
                snapshot.items[index].text += delta
            } else {
                snapshot.items.append(AgentChatItem(
                    id: itemID, turnID: turnID, kind: kind, text: delta, isComplete: false
                ))
            }
        case .turnState(let state):
            snapshot.turnState = state
        case .requestOpened(let request):
            if let index = snapshot.requests.firstIndex(where: { $0.id == request.id }) {
                snapshot.requests[index] = request
            } else {
                snapshot.requests.append(request)
            }
        case .requestResolved(let id):
            snapshot.requests.removeAll { $0.id == id }
        case .commands(let commands):
            snapshot.commands = commands
        case .ended(let reason):
            snapshot.endedReason = reason
            snapshot.requests = []
            snapshot.turnState = .idle
            snapshot.queuedMessages = nil
        case .queuedMessages(let messages):
            snapshot.queuedMessages = messages
        case .terminalDraft(let draft):
            snapshot.terminalDraft = draft
        }
    }

    private mutating func upsert(_ item: AgentChatItem) {
        guard let index = snapshot.items.lastIndex(where: { $0.id == item.id }) else {
            snapshot.items.append(item)
            return
        }
        // A start notice can arrive after the completed item when history and
        // live events overlap. The completed row is the newer one.
        if snapshot.items[index].isComplete && !item.isComplete { return }
        snapshot.items[index] = item
    }
}

public enum AgentChatRejection: String, Codable, Sendable {
    /// A turn is already running, or another viewer's submission won the race.
    case busy
    /// The conversation ended or the agent moved to another one.
    case ended
    case staleBinding
    case notController
    case unavailable
    /// The terminal's unsent input changed since the viewer last saw it.
    /// Sent only to viewers with `AgentChatFeatures.terminalDraft`.
    case draftChanged
}

public enum AgentChatSubmissionResult: Codable, Sendable, Equatable {
    case accepted
    case rejected(AgentChatRejection)
    /// The provider may have received the prompt. It is never resent automatically.
    case uncertain
}

public enum AgentChatSubmissionMode: String, Codable, Sendable {
    case steer, queue
}

/// A file copied into a draft. Only the host chooses where its bytes are staged.
public typealias AgentChatDocument = WorktreePromptFile

extension WorktreePromptFile {
    // Leave room for base64, the caption and the JSON envelope in the SSH frame.
    public static let maximumBytes = 4 * 1024 * 1024

    public static func validationError(_ documents: [Self], images: [Data]) -> String? {
        if let error = WorktreeAgentConfiguration.promptImageSizeError(images) { return error }
        let limit = WorktreeAgentConfiguration.maximumPromptImageCount
        guard documents.count + images.count <= limit else { return "Attach up to \(limit) files." }
        var remaining = maximumBytes - images.reduce(0) { $0 + $1.count }
        for document in documents {
            guard !document.data.isEmpty, (1...255).contains(document.name.utf8.count) else {
                return "Choose a nonempty document with a valid name."
            }
            guard document.data.count <= remaining else { return "Attachments must total 4 MB or less." }
            remaining -= document.data.count
        }
        return nil
    }
}

public struct AgentChatSubmission: Codable, Sendable, Equatable {
    public let binding: AgentChatBinding
    /// Chosen by the viewer. A retry with the same ID never starts a second turn.
    public let submissionID: String
    public let text: String
    /// The terminal draft the viewer last saw. A provider that mirrors the
    /// terminal refuses the send if its input changed since.
    public let expectedDraft: String?
    /// Nil preserves the idle-only behavior of older viewers.
    public let mode: AgentChatSubmissionMode?
    public let images: [Data]?
    public let documents: [AgentChatDocument]?
    /// Set by the host only after staging validated bytes.
    package var stagedImagePaths: [String] = []
    private enum CodingKeys: String, CodingKey { case binding, submissionID, text, expectedDraft, mode, images, documents }

    package static func imageReferences(_ paths: [String]) -> String {
        "Read the attached images:\n" + paths.joined(separator: "\n")
    }

    public init(
        binding: AgentChatBinding, submissionID: String, text: String, expectedDraft: String? = nil,
        mode: AgentChatSubmissionMode? = nil, images: [Data]? = nil, documents: [AgentChatDocument]? = nil
    ) {
        self.binding = binding
        self.submissionID = submissionID
        self.text = text
        self.expectedDraft = expectedDraft
        self.mode = mode
        self.images = images?.isEmpty == false ? images : nil
        self.documents = documents?.isEmpty == false ? documents : nil
    }
}

/// Cursor identifying the last snapshot/update state a viewer already holds
/// so reopening Chat after switching to Terminal can replay only missed updates.
public struct AgentChatResumeCursor: Codable, Sendable, Equatable {
    public let binding: AgentChatBinding
    public let sinceSequence: Int
    public let sessionToken: String?
    /// Local-only capability carried across delta-resumed remote channels.
    public let supportsSteering: Bool?
    public let supportsImages: Bool?
    public let supportsDocuments: Bool?
    public let supportsWhy: Bool?

    public init(
        binding: AgentChatBinding,
        sinceSequence: Int,
        sessionToken: String? = nil,
        supportsSteering: Bool? = nil, supportsImages: Bool? = nil, supportsDocuments: Bool? = nil, supportsWhy: Bool? = nil
    ) {
        self.binding = binding
        self.sinceSequence = sinceSequence
        self.sessionToken = sessionToken
        self.supportsSteering = supportsSteering
        self.supportsImages = supportsImages
        self.supportsDocuments = supportsDocuments
        self.supportsWhy = supportsWhy
    }
}

/// What a viewer sends on the agent chat channel.
public enum AgentChatClientMessage: Codable, Sendable, Equatable {
    /// `features` lists `AgentChatFeatures` names. Older viewers omit it.
    /// `sinceSequence` + `binding` request delta resume when the host still
    /// holds the matching live session and update history; older hosts ignore
    /// those fields and reply with a full `.snapshot`.
    case open(
        worktreePath: String,
        agentID: String,
        features: [String]? = nil,
        sinceSequence: Int? = nil,
        binding: AgentChatBinding? = nil,
        sessionToken: String? = nil
    )
    case submit(AgentChatSubmission)
    case teamInbox(id: UUID, request: CloudTeamRequest)
    case preview(id: UUID, request: CloudPreviewRequest)
    case explain(id: UUID, question: AgentChatWhy)
    case answer(binding: AgentChatBinding, requestID: String, decision: AgentChatDecision)

    case cancelQueued(binding: AgentChatBinding, submissionID: String)
    case promoteQueued(binding: AgentChatBinding, submissionID: String)
    case editQueued(binding: AgentChatBinding, submissionID: String, text: String)
    case interrupt(binding: AgentChatBinding)
    case conversation(ConversationClientMessage)

    /// Includes base64-encoded prompt images and JSON escaping within the paired transport limit.
    public static let maximumEncodedBytes = 8 << 20
    public static let maximumTextFrameBytes = 1 << 20

    public var encodedByteLimit: Int {
        if case .submit(let submission) = self, submission.images?.isEmpty == false || submission.documents?.isEmpty == false {
            return Self.maximumEncodedBytes
        }
        if case .conversation(.perform(_, .send(_, _, let files, let images, _))) = self, !files.isEmpty || !images.isEmpty {
            return Self.maximumEncodedBytes
        }
        return Self.maximumTextFrameBytes
    }
}

/// What the host sends on the agent chat channel.
public enum AgentChatServerMessage: Codable, Sendable, Equatable {
    case snapshot(AgentChatSnapshot)
    /// Delta catch-up returned only when the viewer opened with `sinceSequence`
    /// and `binding` matching an active host session with intact ring history.
    case resumed(binding: AgentChatBinding, sequence: Int, updates: [AgentChatUpdate], sessionToken: String? = nil)
    case update(AgentChatUpdate)
    case teamInbox(id: UUID, response: CloudTeamResponse)
    case preview(id: UUID, response: CloudPreviewResponse)
    case explanation(id: UUID, result: AgentChatWhy.Result)
    case submitted(submissionID: String, result: AgentChatSubmissionResult)
    case answered(requestID: String, accepted: Bool)
    case queueUpdated(submissionID: String, accepted: Bool)
    case interrupted(accepted: Bool)
    case conversation(ConversationServerMessage)
    /// Chat cannot attach to this tab. The terminal stays usable.
    case unavailable(reason: String)
}

public enum AgentChatFeed: Sendable {
    case attached(AgentChatSnapshot, AsyncStream<AgentChatUpdate>)
    case resumed(AgentChatBinding, sequence: Int, [AgentChatUpdate], AsyncStream<AgentChatUpdate>, sessionToken: String? = nil)
    case unavailable(String)
}

/// How a Chat view reaches its tab's session: directly on the Mac that hosts
/// the agent, or over the paired connection from another viewer.
public struct AgentChatConnection: Sendable {
    public var open: @Sendable () async -> AgentChatFeed
    public var openResuming: @Sendable (AgentChatResumeCursor?) async -> AgentChatFeed
    public var submit: @Sendable (AgentChatSubmission) async -> AgentChatSubmissionResult
    public var answer: @Sendable (AgentChatBinding, String, AgentChatDecision) async -> Bool
    public var cancelQueued: @Sendable (AgentChatBinding, String) async -> Bool
    public var promoteQueued: @Sendable (AgentChatBinding, String) async -> Bool
    public var editQueued: @Sendable (AgentChatBinding, String, String) async -> Bool
    public var explain: @Sendable (AgentChatWhy) async -> AgentChatWhy.Result
    public var teamInbox: @Sendable (CloudTeamRequest) async -> CloudTeamResponse = { _ in .unavailable }
    public var preview: @Sendable (CloudPreviewRequest) async -> CloudPreviewResponse = { _ in .unavailable }
    public var interrupt: @Sendable (AgentChatBinding) async -> Bool
    /// The new Chat. Nil when this reaches only today's.
    public var conversation: ConversationClient?

    public init(
        open: @escaping @Sendable () async -> AgentChatFeed,
        submit: @escaping @Sendable (AgentChatSubmission) async -> AgentChatSubmissionResult,
        answer: @escaping @Sendable (AgentChatBinding, String, AgentChatDecision) async -> Bool,
        cancelQueued: @escaping @Sendable (AgentChatBinding, String) async -> Bool = { _, _ in false },
        promoteQueued: @escaping @Sendable (AgentChatBinding, String) async -> Bool = { _, _ in false },
        editQueued: @escaping @Sendable (AgentChatBinding, String, String) async -> Bool = { _, _, _ in false },
        explain: @escaping @Sendable (AgentChatWhy) async -> AgentChatWhy.Result = { _ in .unsupported },
        interrupt: @escaping @Sendable (AgentChatBinding) async -> Bool = { _ in false }
    ) {
        self.open = open
        self.openResuming = { _ in await open() }
        self.submit = submit
        self.answer = answer
        self.cancelQueued = cancelQueued
        self.promoteQueued = promoteQueued
        self.editQueued = editQueued
        self.explain = explain
        self.interrupt = interrupt
    }

    public init(
        teamInbox: @escaping @Sendable (CloudTeamRequest) async -> CloudTeamResponse = { _ in .unavailable },
        preview: @escaping @Sendable (CloudPreviewRequest) async -> CloudPreviewResponse = { _ in .unavailable },
        openResuming: @escaping @Sendable (AgentChatResumeCursor?) async -> AgentChatFeed,
        submit: @escaping @Sendable (AgentChatSubmission) async -> AgentChatSubmissionResult,
        answer: @escaping @Sendable (AgentChatBinding, String, AgentChatDecision) async -> Bool,
        cancelQueued: @escaping @Sendable (AgentChatBinding, String) async -> Bool = { _, _ in false },
        promoteQueued: @escaping @Sendable (AgentChatBinding, String) async -> Bool = { _, _ in false },
        editQueued: @escaping @Sendable (AgentChatBinding, String, String) async -> Bool = { _, _, _ in false },
        explain: @escaping @Sendable (AgentChatWhy) async -> AgentChatWhy.Result = { _ in .unsupported },
        interrupt: @escaping @Sendable (AgentChatBinding) async -> Bool = { _ in false }
    ) {
        self.teamInbox = teamInbox
        self.preview = preview
        self.open = { await openResuming(nil) }
        self.openResuming = openResuming
        self.submit = submit
        self.answer = answer
        self.cancelQueued = cancelQueued
        self.promoteQueued = promoteQueued
        self.editQueued = editQueued
        self.explain = explain
        self.interrupt = interrupt
    }

    /// A connection to nothing, which says why.
    public static func unavailable(_ reason: String) -> AgentChatConnection {
        AgentChatConnection(
            open: { .unavailable(reason) }, submit: { _ in .rejected(.unavailable) }, answer: { _, _, _ in false }
        )
    }
}
