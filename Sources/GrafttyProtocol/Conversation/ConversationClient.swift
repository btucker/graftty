import Foundation

/// The last update a device holds, so that reopening sends only what it missed.
public struct ConversationCursor: Codable, Sendable, Equatable {
    public let binding: AgentChatBinding
    public let sequence: Int
    public let token: String

    public init(binding: AgentChatBinding, sequence: Int, token: String) {
        self.binding = binding
        self.sequence = sequence
        self.token = token
    }
}

public enum ConversationFeed: Sendable {
    case attached(ConversationPage, AsyncStream<ConversationUpdate>)
    /// The device keeps its view. The updates after its cursor come first.
    case resumed(AsyncStream<ConversationUpdate>)
    /// The host serves only today's Chat.
    case olderHost
    case unavailable(String)
}

public struct ConversationPage: Codable, Sendable, Equatable {
    public var view: ConversationView
    public var cursor: ConversationCursor
    /// Loads the page before this one. Nil at the start of the conversation.
    public var earlier: String?
    public var readRowID: String?

    public init(view: ConversationView, cursor: ConversationCursor, earlier: String? = nil, readRowID: String? = nil) {
        self.view = view
        self.cursor = cursor
        self.earlier = earlier
        self.readRowID = readRowID
    }
}

public struct ConversationUpdate: Codable, Sendable, Equatable {
    public let sequence: Int
    public let change: ConversationChange

    public init(sequence: Int, change: ConversationChange) {
        self.sequence = sequence
        self.change = change
    }
}

public enum ConversationCommand: Codable, Sendable, Equatable {
    /// A known ID delivers nothing again, except for a message that is `.held` and not blocked,
    /// or `.failed(retrySafe: true)`.
    case send(id: String, text: String, files: [AgentChatDocument], images: [Data], afterThisTurn: Bool)
    case edit(id: String, text: String)
    case takeBack(id: String)
    case answer(askID: String, answerID: String, decision: AgentChatDecision, mode: String?, note: String?)
    case stop, forceStop
    case stopTask(id: String)
    case setModel(String), setEffort(String), setMode(String)
    /// Plans to go on when the usage limit resets, or cancels that. An agent that can do it has `ConversationSettings.continueAfterLimit`.
    case continueAfterLimit(Bool)
    case read(rowID: String)
    case runInChat
    case openInTerminal(AgentMove)
    case unknown(String)
}

/// When an agent that is working moves between Chat and its terminal.
public enum AgentMove: String, Codable, Sendable, Equatable {
    case whenIdle, stopNow
}

public enum ConversationOutcome: Codable, Sendable, Equatable {
    case accepted
    case refused(String)
    /// The agent may have received it. It is never sent again automatically.
    case uncertain
    case alreadyAnswered(summary: String)
    case unknown(String)
}

/// What a screen talks to, on the Mac that runs the agent or on another device.
public struct ConversationClient: Sendable {
    public var open: @Sendable (ConversationCursor?) async -> ConversationFeed
    public var perform: @Sendable (ConversationCommand) async -> ConversationOutcome
    public var earlier: @Sendable (String) async -> ConversationPage?
    /// The full output, diff or image of a record, from a byte offset.
    /// It can come in parts. Empty at the end, and nil when there is none. An image in
    /// the results is asked for by its `target`.
    public var detail: @Sendable (_ recordID: String, _ offset: Int) async -> Data?

    public init(
        open: @escaping @Sendable (ConversationCursor?) async -> ConversationFeed,
        perform: @escaping @Sendable (ConversationCommand) async -> ConversationOutcome,
        earlier: @escaping @Sendable (String) async -> ConversationPage? = { _ in nil },
        detail: @escaping @Sendable (_ recordID: String, _ offset: Int) async -> Data? = { _, _ in nil }
    ) {
        self.open = open
        self.perform = perform
        self.earlier = earlier
        self.detail = detail
    }
}

/// What a device sends about the new conversation. It asks for the conversation
/// with `AgentChatFeatures.conversation` in `AgentChatClientMessage.open`, whose
/// binding, sequence and token carry its `ConversationCursor`.
public enum ConversationClientMessage: Codable, Sendable, Equatable {
    case perform(id: UUID, command: ConversationCommand)
    case earlier(id: UUID, token: String)
    case detail(id: UUID, recordID: String, offset: Int)
    case unknown(String)
}

/// What the host sends to a device that asked for the new conversation.
public enum ConversationServerMessage: Codable, Sendable, Equatable {
    case attached(ConversationPage)
    /// The host still holds every update after the device's cursor, and sends them next.
    case resumed
    case update(ConversationUpdate)
    case performed(id: UUID, outcome: ConversationOutcome)
    case earlier(id: UUID, page: ConversationPage?)
    case detail(id: UUID, data: Data?)
    case unknown(String)
}

extension ConversationFeed {
    /// Reads the host's first reply to `open`. A host that does not know the
    /// feature ignores it, and replies as it does to today's Chat.
    public init(reply: AgentChatServerMessage, updates: AsyncStream<ConversationUpdate>) {
        switch reply {
        case .conversation(.attached(let page)): self = .attached(page, updates)
        case .conversation(.resumed): self = .resumed(updates)
        case .snapshot, .resumed: self = .olderHost
        case .unavailable(let reason): self = .unavailable(reason)
        default: self = .unavailable("Chat could not read the reply from the host that runs this agent.")
        }
    }
}
