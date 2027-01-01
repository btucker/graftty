import Foundation

/// An enum that crosses a process or device. Its wire form is the kind's name,
/// or an object whose one key is that name and whose value is its content.
/// A kind this version cannot read becomes its unknown case, because a failed
/// decode would close the whole connection.
protocol ConversationWireEnum: Codable {
    /// Nil for a name this version does not know.
    static func known(_ wire: WireCase) throws -> Self?
    static func unrecognized(_ name: String) -> Self
    var wire: WireContent { get }
}

extension ConversationWireEnum {
    public init(from decoder: Decoder) throws {
        let wire = try WireCase(from: decoder)
        self = (try? Self.known(wire)) ?? .unrecognized(wire.name)
    }

    public func encode(to encoder: Encoder) throws { try wire.encode(to: encoder) }
}

struct WireKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

struct WireCase {
    let name: String
    private let object: KeyedDecodingContainer<WireKey>?

    init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            self.name = name
            object = nil
        } else {
            let object = try decoder.container(keyedBy: WireKey.self)
            name = object.allKeys.map(\.stringValue).min() ?? ""
            self.object = object
        }
    }

    func content<T: Decodable>() throws -> T {
        guard let object else { throw missingContent }
        return try object.decode(T.self, forKey: WireKey(stringValue: name))
    }

    func field<T: Decodable>(_ field: String) throws -> T {
        try fields().decode(T.self, forKey: WireKey(stringValue: field))
    }

    func optional<T: Decodable>(_ field: String) throws -> T? {
        try fields().decodeIfPresent(T.self, forKey: WireKey(stringValue: field))
    }

    private func fields() throws -> KeyedDecodingContainer<WireKey> {
        guard let object else { throw missingContent }
        return try object.nestedContainer(keyedBy: WireKey.self, forKey: WireKey(stringValue: name))
    }

    private var missingContent: DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: "\(name) has no content"))
    }
}

enum WireContent {
    case name(String)
    case content(String, any Encodable)
    case fields(String, [String: (any Encodable)?])

    func encode(to encoder: Encoder) throws {
        switch self {
        case .name(let name):
            var container = encoder.singleValueContainer()
            try container.encode(name)
        case .content(let name, let content):
            var container = encoder.container(keyedBy: WireKey.self)
            try container.encode(content, forKey: WireKey(stringValue: name))
        case .fields(let name, let fields):
            var container = encoder.container(keyedBy: WireKey.self)
            var nested = container.nestedContainer(keyedBy: WireKey.self, forKey: WireKey(stringValue: name))
            for case (let key, let value?) in fields { try nested.encode(value, forKey: WireKey(stringValue: key)) }
        }
    }
}

// MARK: Records

extension ConversationActor: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "user": .user
        case "agent": .agent
        case "subagent": .subagent(id: try wire.field("id"), name: try wire.optional("name"))
        case "peer": .peer(name: try wire.field("name"))
        case "graftty": .graftty
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .user: .name("user")
        case .agent: .name("agent")
        case .subagent(let id, let name): .fields("subagent", ["id": id, "name": name])
        case .peer(let name): .fields("peer", ["name": name])
        case .graftty: .name("graftty")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationBody: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(kind: name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "message": .message(try wire.content())
        case "step": .step(try wire.content())
        case "ask": .ask(try wire.content())
        case "result": .result(try wire.content())
        case "task": .task(try wire.content())
        case "turn": .turn(try wire.content())
        case "notice": .notice(try wire.content())
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .message(let message): .content("message", message)
        case .step(let step): .content("step", step)
        case .ask(let ask): .content("ask", ask)
        case .result(let result): .content("result", result)
        case .task(let task): .content("task", task)
        case .turn(let turn): .content("turn", turn)
        case .notice(let notice): .content("notice", notice)
        case .unknown(let kind): .name(kind)
        }
    }
}

extension ConversationMessage.Evidence: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) -> Self? {
        switch wire.name {
        case "reported": .reported
        case "position": .position
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .reported: .name("reported")
        case .position: .name("position")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationMessage.Delivery: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "sending": .sending
        case "queued": .queued
        case "sent": .sent
        case "seen": .seen
        case "held": .held(blocked: try wire.optional("blocked"))
        case "failed": .failed(retrySafe: try wire.field("retrySafe"))
        case "uncertain": .uncertain
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .sending: .name("sending")
        case .queued: .name("queued")
        case .sent: .name("sent")
        case .seen: .name("seen")
        case .held(let blocked): .fields("held", ["blocked": blocked])
        case .failed(let retrySafe): .fields("failed", ["retrySafe": retrySafe])
        case .uncertain: .name("uncertain")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationStep.State: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) -> Self? {
        switch wire.name {
        case "running": .running
        case "finished": .finished
        case "failed": .failed
        case "stopped": .stopped
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .running: .name("running")
        case .finished: .name("finished")
        case .failed: .name("failed")
        case .stopped: .name("stopped")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationAsk.Kind: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) -> Self? {
        switch wire.name {
        case "question": .question
        case "plan": .plan
        case "approval": .approval
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .question: .name("question")
        case .plan: .name("plan")
        case .approval: .name("approval")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationAsk.State: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "open": .open
        case "answered": .answered(summary: try wire.field("summary"))
        case "withdrawn": .withdrawn
        case "interrupted": .interrupted
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .open: .name("open")
        case .answered(let summary): .fields("answered", ["summary": summary])
        case .withdrawn: .name("withdrawn")
        case .interrupted: .name("interrupted")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationResult.Kind: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) -> Self? {
        switch wire.name {
        case "files": .files
        case "pullRequest": .pullRequest
        case "preview": .preview
        case "link": .link
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .files: .name("files")
        case .pullRequest: .name("pullRequest")
        case .preview: .name("preview")
        case .link: .name("link")
        case .unknown(let name): .name(name)
        }
    }
}

/// It has no unknown case of its own. A record with a turn event this version
/// cannot read is an unknown record.
extension ConversationTurn {
    public init(from decoder: Decoder) throws {
        let wire = try WireCase(from: decoder)
        switch wire.name {
        case "started": self = .started
        case "ended": self = .ended(try wire.content())
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: wire.name))
        }
    }

    public func encode(to encoder: Encoder) throws {
        let wire: WireContent = switch self {
        case .started: .name("started")
        case .ended(let reason): .content("ended", reason)
        }
        try wire.encode(to: encoder)
    }
}

extension ConversationTurn.Reason: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "completed": .completed
        case "stopped": .stopped
        case "failed": .failed(try wire.content())
        case "cutOff": .cutOff
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .completed: .name("completed")
        case .stopped: .name("stopped")
        case .failed(let reason): .content("failed", reason)
        case .cutOff: .name("cutOff")
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationFailureCause: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "usageLimit": .usageLimit(resetsAt: try wire.optional("resetsAt"))
        case "signedOut": .signedOut
        case "notResponding": .notResponding
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .usageLimit(let resetsAt): .fields("usageLimit", ["resetsAt": resetsAt])
        case .signedOut: .name("signedOut")
        case .notResponding: .name("notResponding")
        case .unknown(let name): .name(name)
        }
    }
}

// MARK: Events, rows and changes

extension ConversationEvent: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(kind: name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "record": .record(try wire.content())
        case "removed": .removed(id: try wire.field("id"))
        case "textDelta": .textDelta(id: try wire.field("id"), delta: try wire.field("delta"))
        case "settings": .settings(try wire.content())
        case "ended": .ended(reason: try wire.field("reason"))
        case "historyLoaded": .historyLoaded
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .record(let record): .content("record", record)
        case .removed(let id): .fields("removed", ["id": id])
        case .textDelta(let id, let delta): .fields("textDelta", ["id": id, "delta": delta])
        case .settings(let settings): .content("settings", settings)
        case .ended(let reason): .fields("ended", ["reason": reason])
        case .historyLoaded: .name("historyLoaded")
        case .unknown(let kind): .name(kind)
        }
    }
}

extension ConversationRequestState: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "waitingToStart": .waitingToStart
        case "working": .working
        case "needsYou": .needsYou
        case "replied": .replied(running: try wire.field("running"))
        case "done": .done
        case "stopped": .stopped
        case "failed": .failed(try wire.content())
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .waitingToStart: .name("waitingToStart")
        case .working: .name("working")
        case .needsYou: .name("needsYou")
        case .replied(let running): .fields("replied", ["running": running])
        case .done: .name("done")
        case .stopped: .name("stopped")
        case .failed(let reason): .content("failed", reason)
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationRow.Content: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(kind: name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "message": .message(try wire.content())
        case "steps": .steps(try wire.content())
        case "ask": .ask(try wire.content())
        case "results": .results(try wire.content())
        case "automatic": .automatic(try wire.content())
        case "notice": .notice(try wire.content())
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .message(let record): .content("message", record)
        case .steps(let group): .content("steps", group)
        case .ask(let record): .content("ask", record)
        case .results(let results): .content("results", results)
        case .automatic(let text): .content("automatic", text)
        case .notice(let notice): .content("notice", notice)
        case .unknown(let kind): .name(kind)
        }
    }
}

extension ConversationRowChange: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "upsert": .upsert(try wire.field("row"), after: try wire.optional("after"))
        case "appendText":
            .appendText(rowID: try wire.field("rowID"), utf16Offset: try wire.field("utf16Offset"), text: try wire.field("text"))
        case "steps": .steps(rowID: try wire.field("rowID"), upserted: try wire.field("upserted"), group: try wire.field("group"))
        case "remove": .remove(rowID: try wire.field("rowID"))
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .upsert(let row, let after): .fields("upsert", ["row": row, "after": after])
        case .appendText(let rowID, let offset, let text): .fields("appendText", ["rowID": rowID, "utf16Offset": offset, "text": text])
        case .steps(let rowID, let upserted, let group): .fields("steps", ["rowID": rowID, "upserted": upserted, "group": group])
        case .remove(let rowID): .fields("remove", ["rowID": rowID])
        case .unknown(let name): .name(name)
        }
    }
}

// MARK: Commands and messages

extension ConversationCommand: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "send":
            .send(id: try wire.field("id"), text: try wire.field("text"), files: try wire.field("files"),
                  images: try wire.field("images"), afterThisTurn: try wire.field("afterThisTurn"))
        case "edit": .edit(id: try wire.field("id"), text: try wire.field("text"))
        case "takeBack": .takeBack(id: try wire.field("id"))
        case "answer":
            .answer(askID: try wire.field("askID"), answerID: try wire.field("answerID"),
                    decision: try wire.field("decision"), mode: try wire.optional("mode"), note: try wire.optional("note"))
        case "stop": .stop
        case "forceStop": .forceStop
        case "stopTask": .stopTask(id: try wire.field("id"))
        case "setModel": .setModel(try wire.content())
        case "setEffort": .setEffort(try wire.content())
        case "setMode": .setMode(try wire.content())
        case "continueAfterLimit": .continueAfterLimit(try wire.content())
        case "read": .read(rowID: try wire.field("rowID"))
        case "runInChat": .runInChat
        case "openInTerminal": .openInTerminal(try wire.content())
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .send(let id, let text, let files, let images, let afterThisTurn):
            .fields("send", ["id": id, "text": text, "files": files, "images": images, "afterThisTurn": afterThisTurn])
        case .edit(let id, let text): .fields("edit", ["id": id, "text": text])
        case .takeBack(let id): .fields("takeBack", ["id": id])
        case .answer(let askID, let answerID, let decision, let mode, let note):
            .fields("answer", ["askID": askID, "answerID": answerID, "decision": decision, "mode": mode, "note": note])
        case .stop: .name("stop")
        case .forceStop: .name("forceStop")
        case .stopTask(let id): .fields("stopTask", ["id": id])
        case .setModel(let model): .content("setModel", model)
        case .setEffort(let effort): .content("setEffort", effort)
        case .setMode(let mode): .content("setMode", mode)
        case .continueAfterLimit(let isPlanned): .content("continueAfterLimit", isPlanned)
        case .read(let rowID): .fields("read", ["rowID": rowID])
        case .runInChat: .name("runInChat")
        case .openInTerminal(let move): .content("openInTerminal", move)
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationOutcome: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "accepted": .accepted
        case "refused": .refused(try wire.content())
        case "uncertain": .uncertain
        case "alreadyAnswered": .alreadyAnswered(summary: try wire.field("summary"))
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .accepted: .name("accepted")
        case .refused(let reason): .content("refused", reason)
        case .uncertain: .name("uncertain")
        case .alreadyAnswered(let summary): .fields("alreadyAnswered", ["summary": summary])
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationClientMessage: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "perform": .perform(id: try wire.field("id"), command: try wire.field("command"))
        case "earlier": .earlier(id: try wire.field("id"), token: try wire.field("token"))
        case "detail": .detail(id: try wire.field("id"), recordID: try wire.field("recordID"), offset: try wire.field("offset"))
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .perform(let id, let command): .fields("perform", ["id": id, "command": command])
        case .earlier(let id, let token): .fields("earlier", ["id": id, "token": token])
        case .detail(let id, let recordID, let offset): .fields("detail", ["id": id, "recordID": recordID, "offset": offset])
        case .unknown(let name): .name(name)
        }
    }
}

extension ConversationServerMessage: ConversationWireEnum {
    static func unrecognized(_ name: String) -> Self { .unknown(name) }
    static func known(_ wire: WireCase) throws -> Self? {
        switch wire.name {
        case "attached": .attached(try wire.content())
        case "resumed": .resumed
        case "update": .update(try wire.content())
        case "performed": .performed(id: try wire.field("id"), outcome: try wire.field("outcome"))
        case "earlier": .earlier(id: try wire.field("id"), page: try wire.optional("page"))
        case "detail": .detail(id: try wire.field("id"), data: try wire.optional("data"))
        default: nil
        }
    }
    var wire: WireContent {
        switch self {
        case .attached(let page): .content("attached", page)
        case .resumed: .name("resumed")
        case .update(let update): .content("update", update)
        case .performed(let id, let outcome): .fields("performed", ["id": id, "outcome": outcome])
        case .earlier(let id, let page): .fields("earlier", ["id": id, "page": page])
        case .detail(let id, let data): .fields("detail", ["id": id, "data": data])
        case .unknown(let name): .name(name)
        }
    }
}
