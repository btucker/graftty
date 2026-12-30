#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Creation, human input and visible agent responses survive independently of agent reports.
public struct WorktreeHistory: Codable, Sendable, Hashable {
    /// @spec CONTEXT-40
    /// When a provider emits a visible agent response, the application shall retain it once in worktree history independently of attention, order it between human inputs and other events by its original time, and include it in one expandable turn summary with the captured text available on Mac and mobile.
    public struct AgentResponse: Codable, Sendable, Hashable, Identifiable {
        public let id: String
        public let timestamp: Double
        public let text: String
        public let runtime: String
        public let wasTruncated: Bool
        /// Older histories lack provider session and completion metadata.
        public let sessionID: String?
        public var isFinal: Bool?

        public init(id: String, text: String, at date: Date, runtime: String,
                    sessionID: String? = nil, isFinal: Bool? = nil) {
            self.id = id
            timestamp = date.timeIntervalSinceReferenceDate
            self.runtime = runtime
            self.sessionID = sessionID
            self.isFinal = isFinal
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var bytes = 0
            let prefix = trimmed.prefix(4000).prefix { character in
                bytes += String(character).utf8.count
                return bytes <= 16_000
            }
            self.text = String(prefix)
            wasTruncated = prefix.endIndex != trimmed.endIndex
        }
    }

    public struct Origin: Codable, Sendable, Hashable {
        public enum Source: String, Codable, Sendable { case user, worktree, unknown }
        public var timestamp: Double
        public var source: Source
        public var worktreePath: String?
        public var worktreeName: String?

        public init(date: Date, source: Source, worktreePath: String? = nil, worktreeName: String? = nil) {
            timestamp = date.timeIntervalSinceReferenceDate
            self.source = source
            self.worktreePath = worktreePath
            self.worktreeName = worktreeName
        }
    }

    public struct UserInput: Codable, Sendable, Hashable, Identifiable {
        public let id: UUID
        public let timestamp: Double
        public let text: String
        public let wasTruncated: Bool
        public let runtime: String?
        public let promptDigest: String?
        /// Absent in older history or mixed prompts. Those are classified at projection.
        public let source: WorktreePromptContent.Part.Source?
        /// Structured captures retain their meaning even when their provider JSON exceeded the text limit.
        public let parts: [WorktreePromptContent.Part]?
        /// The native agent this input was sent to. Absent in older history and transcript-only captures.
        public private(set) var agentID: String? = nil
        public private(set) var sessionID: String? = nil

        /// The same input, recording which agent session received it.
        public func attributed(agentID: String?, sessionID: String?) -> UserInput {
            var copy = self
            copy.agentID = agentID
            copy.sessionID = sessionID
            return copy
        }

        fileprivate static func digest(_ prompt: String) -> String {
            SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        public init(id: UUID = UUID(), text: String, at date: Date, runtime: String? = nil,
                    parts suppliedParts: [WorktreePromptContent.Part]? = nil) {
            self.id = id
            timestamp = date.timeIntervalSinceReferenceDate
            self.runtime = runtime
            promptDigest = Self.digest(text)
            let parsed = suppliedParts ?? WorktreePromptContent.parts(in: text, runtime: runtime)
            // Capture provenance before bounding text, so truncating a long
            // provider envelope cannot turn it into apparent human input.
            source = parsed.count == 1 ? parsed[0].source : (parsed.isEmpty ? .generated : nil)
            var budget = HarnessInputBudget()
            var retainedByIndex: [Int: WorktreePromptContent.Part] = [:]
            // Generated instruction details must never crowd out authored input.
            for generated in [false, true] {
                var omitted = false
                for (index, part) in parsed.enumerated() where (part.source == .generated) == generated {
                    guard retainedByIndex.count < 32, budget.hasSpace else { omitted = true; continue }
                    retainedByIndex[index] = part.bounded(using: &budget)
                }
                if omitted, let last = retainedByIndex.keys.filter({ (parsed[$0].source == .generated) == generated }).max() {
                    retainedByIndex[last] = retainedByIndex[last]?.markingTruncated()
                }
            }
            let bounded = retainedByIndex.keys.sorted().compactMap { retainedByIndex[$0] }
            parts = parsed.contains(where: { $0.presentation != nil }) ? bounded : nil
            let retained = parts ?? parsed
            let text = (retained.count == 1 ? retained[0].text : WorktreePromptContent.retainedText(from: retained))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var bytes = 0
            let prefix = text.prefix(2000).prefix { character in
                bytes += String(character).utf8.count
                return bytes <= 8000
            }
            self.text = String(prefix)
            wasTruncated = prefix.endIndex != text.endIndex
                || (parts != nil && (bounded.count != parsed.count || bounded.contains { $0.wasTruncated == true }))
        }

        /// Whether the user wrote any of this prompt, rather than a teammate's or Graftty's delivery alone.
        public var isFromUser: Bool {
            if let source { return source == .user }
            return (parts ?? WorktreePromptContent.parts(in: text, runtime: runtime)).contains { $0.source == .user }
        }
    }

    public var origin: Origin?
    public private(set) var inputs: [UserInput]
    public private(set) var responses: [AgentResponse] = []
    private var consumedLaunchInputIDs: [UUID]?
    private var launchExpectations: [LaunchExpectation]?
    /// First turns whose prompt is the launch task, which `inputs` leaves out.
    private var launchTurns: [LaunchTurn]?

    private struct LaunchTurn: Codable, Sendable, Hashable {
        let agentID: String?
        let sessionID: String?
        let timestamp: Double
    }

    private struct LaunchExpectation: Codable, Sendable, Hashable {
        let paneSessionName: String?
        let prompt: LaunchPrompt
        var endedAt: Double?
    }

    /// The staged prompt's digest and provider, persisted without a copy of its text.
    public struct LaunchPrompt: Codable, Sendable, Hashable {
        fileprivate let digest: String
        fileprivate let runtime: String

        public init(_ prompt: String, runtime: String) {
            digest = UserInput.digest(prompt)
            self.runtime = runtime
        }

        fileprivate init(digest: String, runtime: String) {
            self.digest = digest
            self.runtime = runtime
        }
    }
    /// Pushes and other pull request landmarks, oldest first. Absent until one is seen.
    public internal(set) var forgeEvents: [ForgeEvent]?
    var forgeBaseline: ForgeBaseline?
    var forgeSawNoPullRequest: Bool?

    public init(origin: Origin? = nil) {
        self.origin = origin
        inputs = []
    }

    /// An array element that decodes to nothing when this version cannot read it.
    private struct Known<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    private enum CodingKeys: String, CodingKey {
        case origin, inputs, responses, consumedLaunchInputIDs, launchExpectations, launchTurns
        case forgeEvents, forgeBaseline, forgeSawNoPullRequest
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case launchPromptDigest, launchRuntime, consumedLaunchInputID
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        origin = try values.decodeIfPresent(Origin.self, forKey: .origin)
        inputs = try values.decodeIfPresent([UserInput].self, forKey: .inputs) ?? []
        responses = try values.decodeIfPresent([AgentResponse].self, forKey: .responses) ?? []
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        launchExpectations = try values.decodeIfPresent([LaunchExpectation].self, forKey: .launchExpectations)
        if launchExpectations == nil,
           let digest = try legacy.decodeIfPresent(String.self, forKey: .launchPromptDigest),
           let runtime = try legacy.decodeIfPresent(String.self, forKey: .launchRuntime) {
            launchExpectations = [.init(paneSessionName: nil, prompt: .init(digest: digest, runtime: runtime))]
        }
        consumedLaunchInputIDs = try values.decodeIfPresent([UUID].self, forKey: .consumedLaunchInputIDs)
            ?? legacy.decodeIfPresent(UUID.self, forKey: .consumedLaunchInputID).map { [$0] }
        launchTurns = try values.decodeIfPresent([LaunchTurn].self, forKey: .launchTurns)
        // CONTEXT-99: a newer host may send a landmark kind or state this version does not know.
        forgeEvents = try values.decodeIfPresent([Known<ForgeEvent>].self, forKey: .forgeEvents)?.compactMap(\.value)
        forgeBaseline = (try? values.decodeIfPresent(ForgeBaseline.self, forKey: .forgeBaseline)) ?? nil
        forgeSawNoPullRequest = try values.decodeIfPresent(Bool.self, forKey: .forgeSawNoPullRequest)
    }

    @discardableResult
    public mutating func record(_ response: AgentResponse) -> Bool {
        guard !response.text.isEmpty else { return false }
        if let index = responses.lastIndex(where: { $0.id == response.id }) {
            // Completion also freezes the final text and session metadata against
            // stale partial deliveries, including handoffs from older app versions.
            if responses[index].isFinal == true, response.isFinal != true { return false }
            guard responses[index] != response else { return false }
            let timestampChanged = responses[index].timestamp != response.timestamp
            responses[index] = response
            if timestampChanged {
                let beforeOutOfOrder = index > 0 && responses[index - 1].timestamp > response.timestamp
                let afterOutOfOrder = index + 1 < responses.count && response.timestamp > responses[index + 1].timestamp
                if beforeOutOfOrder || afterOutOfOrder {
                    responses.sort { $0.timestamp < $1.timestamp }
                }
            }
            return true
        }
        if let last = responses.last, response.timestamp < last.timestamp {
            if responses.count == 128, responses.allSatisfy({ $0.timestamp > response.timestamp }) { return false }
            responses.append(response)
            responses.sort { $0.timestamp < $1.timestamp }
        } else {
            responses.append(response)
        }
        if responses.count > 128 { responses.removeFirst(responses.count - 128) }
        return true
    }

    @discardableResult
    public mutating func expectLaunchPrompt(_ prompt: String, runtime: String) -> Bool {
        expectLaunchPrompt(.init(prompt, runtime: runtime))
    }

    @discardableResult
    public mutating func expectLaunchPrompt(_ prompt: LaunchPrompt, paneSessionName: String? = nil) -> Bool {
        var pending = launchExpectations ?? []
        let expectation = LaunchExpectation(paneSessionName: paneSessionName, prompt: prompt)
        if let index = pending.firstIndex(where: { $0.paneSessionName == paneSessionName }) {
            guard pending[index] != expectation else { return false }
            pending.remove(at: index)
        }
        pending.append(expectation)
        launchExpectations = pending
        return true
    }

    /// A legacy creation request has no reserved session until its first pane is allocated.
    @discardableResult
    public mutating func bindExpectedLaunch(to paneSessionName: String) -> Bool {
        guard let prompt = launchExpectations?.first(where: { $0.paneSessionName == nil })?.prompt else { return false }
        _ = cancelExpectedLaunch()
        _ = expectLaunchPrompt(prompt, paneSessionName: paneSessionName)
        return true
    }

    @discardableResult
    public mutating func cancelExpectedLaunch() -> Bool {
        guard var pending = launchExpectations,
              let index = pending.firstIndex(where: { $0.paneSessionName == nil }) else { return false }
        pending.remove(at: index)
        launchExpectations = pending.isEmpty ? nil : pending
        return true
    }

    /// A prompt hook already on disk can arrive after the terminal closes.
    /// Keep the expectation for that event without masking input after reopening.
    @discardableResult
    public mutating func endExpectedLaunches(in sessions: Set<String>, at date: Date) -> Bool {
        guard var pending = launchExpectations else { return false }
        var ended: [LaunchExpectation] = []
        pending.removeAll {
            guard let session = $0.paneSessionName, sessions.contains(session),
                  $0.endedAt == nil else { return false }
            var expectation = $0
            expectation.endedAt = date.timeIntervalSinceReferenceDate
            ended.append(expectation)
            return true
        }
        guard !ended.isEmpty else { return false }
        pending.append(contentsOf: ended)
        if pending.count > 128 {
            var excess = pending.count(where: { $0.endedAt != nil }) - 128
            pending.removeAll {
                guard excess > 0, $0.endedAt != nil else { return false }
                excess -= 1
                return true
            }
        }
        launchExpectations = pending
        return true
    }

    public func suppressedLaunchInput(_ id: UUID) -> Bool {
        consumedLaunchInputIDs?.contains(id) == true
    }

    /// When the turn an agent was in at `timestamp` began. Nil when the host never saw its prompt.
    public func turnStart(agentID: String?, sessionID: String?, at timestamp: Double) -> Double? {
        func isAgent(_ agent: String?, _ session: String?) -> Bool {
            (agentID != nil && agent == agentID) || (sessionID != nil && session == sessionID)
        }
        // An answer found only in the transcript has no agent. It arrives during a turn.
        let prompts = inputs.filter { $0.agentID != nil && isAgent($0.agentID, $0.sessionID) }.map(\.timestamp)
        let launches = (launchTurns ?? []).filter { isAgent($0.agentID, $0.sessionID) }.map(\.timestamp)
        return (prompts + launches).filter { $0 <= timestamp }.max()
    }

    /// Whether this history contains any viewer-visible timeline data once
    /// host-internal deduplication/baseline fields are excluded.
    public var hasVisibleContent: Bool {
        origin != nil
            || !inputs.isEmpty
            || !responses.isEmpty
            || (forgeEvents?.isEmpty == false)
    }

    /// Removes host-internal launch deduplication and forge baseline state
    /// before serializing history onto the wire.
    public func strippingHostInternalState() -> WorktreeHistory {
        var copy = self
        copy.consumedLaunchInputIDs = nil
        copy.launchExpectations = nil
        copy.launchTurns = nil
        copy.forgeBaseline = nil
        copy.forgeSawNoPullRequest = nil
        return copy
    }

    @discardableResult
    public mutating func record(_ input: UserInput, paneSessionName: String? = nil) -> Bool {
        guard !suppressedLaunchInput(input.id),
              !inputs.contains(where: { $0.id == input.id }) else { return false }
        var consumedExpectation = false
        if var pending = launchExpectations,
           let index = pending.firstIndex(where: { $0.paneSessionName == paneSessionName })
                ?? pending.firstIndex(where: { $0.paneSessionName == nil }),
           pending[index].prompt.runtime == input.runtime,
           pending[index].endedAt.map({ input.timestamp <= $0 }) ?? true {
            let launch = pending.remove(at: index)
            launchExpectations = pending.isEmpty ? nil : pending
            consumedExpectation = true
            // Later human repetitions are separate events, including after a restart.
            if input.promptDigest == launch.prompt.digest {
                consumedLaunchInputIDs = Array(((consumedLaunchInputIDs ?? []) + [input.id]).suffix(128))
                let turn = LaunchTurn(agentID: input.agentID, sessionID: input.sessionID, timestamp: input.timestamp)
                launchTurns = Array(((launchTurns ?? []) + [turn]).suffix(128))
                return true
            }
        }
        if let last = inputs.last, input.timestamp < last.timestamp {
            if inputs.count == 128, inputs.allSatisfy({ $0.timestamp > input.timestamp }) { return consumedExpectation }
            inputs.append(input)
            inputs.sort { $0.timestamp < $1.timestamp }
        } else {
            inputs.append(input)
        }
        // Match the bounded checkpoint model without letting prompt text grow
        // every persisted state and paired-device snapshot indefinitely.
        if inputs.count > 128 { inputs.removeFirst(inputs.count - 128) }
        return true
    }
}

/// One chronological projection drives both native clients and all expansion modes.
public struct WorktreeTimeline: Sendable {
    public struct Event: Identifiable, Equatable, Sendable {
        public enum Kind: Sendable { case creation, user, agentMessage, agentResponse, checkpoint, system }
        /// How a message from a named agent reached the agent it was sent to.
        public struct Delivery: Codable, Equatable, Sendable {
            /// Messages queued by one sender can arrive together, as one input.
            public let inputID: UUID
            /// The address the message was sent from, as its envelope gives it.
            public let sender: String
            /// The agent that received the message. Absent in older history.
            public let recipientAgentID: String?
        }
        public let id: String
        public let kind: Kind
        public let timestamp: Double?
        public let title: String
        public let completed: String
        public let decisions: [String]
        public var isExplicitEntry: Bool = false
        public var sourceWorktreePath: String? = nil
        public var delivery: Delivery? = nil
        public var responseSessionID: String? = nil
        public var isFinalResponse: Bool? = nil
        public var presentation: HarnessTimelinePresentation? = nil
        public var wasTruncated: Bool = false

        public var sourceWorktreeName: String? {
            sourceWorktreePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        }
    }

    /// @spec CONTEXT-25
    /// A row is one event, a fold of older checkpoints, a run of peer messages
    /// from one sender, an agent turn, or a run of nearby human inputs.
    public struct Row: Identifiable, Sendable {
        public enum Kind: Sendable { case event, folded, peerMessages, inputs, agentTurn }
        public struct Entry: Identifiable, Equatable, Sendable {
            public var id: String { event.id }
            public let event: Event
            public let count: Int
        }
        public var id: String { events[0].id }
        public let kind: Kind
        public let events: [Event]
        /// Peer runs collapse consecutive exact duplicates; other rows keep every event.
        public let entries: [Entry]
        public var isGroup: Bool { kind == .folded }
        public let isComplete: Bool

        /// Intermediate updates stay available on expansion, but do not enter the model prompt.
        public var summaryInput: String {
            guard let last = events.last, events.count > 1 else { return events[0].completed }
            return "First agent message:\n\(events[0].completed)\n\nLast agent message:\n\(last.completed)"
        }

        public var fullText: String { events.map(\.completed).joined(separator: "\n\n") }

        init(kind: Kind, events: [Event], isComplete: Bool = true) {
            self.kind = kind
            self.events = events
            self.isComplete = isComplete
            var entries: [Entry] = []
            for event in events {
                if kind == .peerMessages, let last = entries.last, last.event.completed == event.completed {
                    entries[entries.count - 1] = Entry(event: last.event, count: last.count + 1)
                } else {
                    entries.append(Entry(event: event, count: 1))
                }
            }
            self.entries = entries
        }

        init(_ event: Event) {
            switch event.kind {
            case .user: self.init(kind: .inputs, events: [event])
            case .agentMessage: self.init(kind: .peerMessages, events: [event])
            case .agentResponse: self.init(kind: .agentTurn, events: [event], isComplete: event.isFinalResponse != false)
            case .creation, .checkpoint, .system: self.init(kind: .event, events: [event])
            }
        }

        func merging(_ event: Event) -> Row? {
            guard let last = events.last, last.kind == event.kind else { return nil }
            switch kind {
            case .inputs where (event.timestamp ?? 0) - (last.timestamp ?? 0) <= 600,
                 .peerMessages where (event.sourceWorktreePath ?? event.title) == (last.sourceWorktreePath ?? last.title):
                return Row(kind: kind, events: events + [event])
            default: return nil
            }
        }
    }

    public let events: [Event]
    /// The agent whose terminal the messages are looked for in. Nil when that is not known.
    public var terminalAgentID: String? = nil

    /// A worktree's history holds the messages of all its agents, and each terminal shows only its own.
    func reachedTerminal(_ delivery: Event.Delivery) -> Bool {
        guard let terminalAgentID, let recipient = delivery.recipientAgentID else { return true }
        return recipient == terminalAgentID
    }

    public init(history: WorktreeHistory?, brief: WorktreeBrief?) {
        var previousDecisions: Set<String> = []
        var result = (brief?.history ?? []).map { checkpoint in
            let isExplicit = checkpoint.isExplicitEntry == true
            let introduced = isExplicit ? [] : checkpoint.decisions.filter { !previousDecisions.contains($0) }
            if !isExplicit { previousDecisions = Set(checkpoint.decisions) }
            return Event(id: checkpoint.id.uuidString, kind: .checkpoint, timestamp: checkpoint.timestamp,
                         title: checkpoint.title, completed: checkpoint.completed, decisions: introduced,
                         isExplicitEntry: isExplicit)
        }
        result += (history?.inputs ?? []).flatMap { input -> [Event] in
            let parts: [WorktreePromptContent.Part]
            if let captured = input.parts {
                parts = captured
            } else if let source = input.source, source != .user {
                parts = [.init(source: source, text: input.text)]
            } else if input.text.hasPrefix(WorktreePromptContent.bootstrapPrompt) {
                // Saved before launch identity was recognised as part of the startup prompt.
                parts = []
            } else {
                // Older captures classified some provider envelopes as user
                // input. Reclassify their envelopes when projecting saved history.
                parts = WorktreePromptContent.parts(in: input.text, runtime: input.runtime)
            }
            return parts.enumerated().compactMap { index, part in
                let kind: Event.Kind
                let title: String
                var sourcePath: String? = nil
                var delivery: Event.Delivery? = nil
                switch part.source {
                case .user: kind = .user; title = "You sent a message"
                case .agent(let sender):
                    kind = .agentMessage
                    title = sender.map { "Message from \($0)" } ?? "Agent sent a message"
                    sourcePath = Self.worktreePath(from: sender)
                    delivery = sender.map { .init(inputID: input.id, sender: $0, recipientAgentID: input.agentID) }
                case .generated:
                    guard let presentation = part.presentation else { return nil }
                    kind = .system; title = presentation.kind.title
                }
                let truncated = part.wasTruncated ?? (input.wasTruncated && index == parts.count - 1)
                return Event(id: input.id.uuidString + (parts.count > 1 ? ":\(index)" : ""),
                    kind: kind, timestamp: input.timestamp, title: title,
                    completed: part.text + (truncated ? "…" : ""),
                    decisions: [], sourceWorktreePath: sourcePath, delivery: delivery, presentation: part.presentation,
                    wasTruncated: truncated)
            }
        }
        result += (history?.responses ?? []).map { response in
            let title: String
            switch response.runtime {
            case "claude": title = "Claude"
            case "antigravity": title = "Antigravity"
            default: title = "Codex"
            }
            return Event(id: response.id, kind: .agentResponse, timestamp: response.timestamp,
                  title: title,
                  completed: response.text + (response.wasTruncated ? "…" : ""), decisions: [],
                  responseSessionID: response.runtime + ":" + (response.sessionID ?? "legacy"),
                  isFinalResponse: response.isFinal)
        }
        result = result.enumerated().sorted {
            let left = $0.element.timestamp ?? 0, right = $1.element.timestamp ?? 0
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
        if let origin = history?.origin {
            let title: String
            switch origin.source {
            case .user: title = "Created by you"
            case .worktree:
                let name = origin.worktreeName ?? origin.worktreePath.map { URL(fileURLWithPath: $0).lastPathComponent }
                title = name.map { "Created from \($0)" } ?? "Worktree created"
            case .unknown: title = "Worktree created"
            }
            result.insert(Event(id: "creation", kind: .creation, timestamp: origin.timestamp, title: title,
                completed: origin.source == .unknown ? "Creation source unavailable" : "",
                decisions: [], sourceWorktreePath: origin.worktreePath), at: 0)
        }
        events = result
    }

    private static func worktreePath(from sender: String?) -> String? {
        guard let sender, sender.hasPrefix("/"),
              !sender.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if let separator = sender.lastIndex(of: "#") {
            let agent = sender[sender.index(after: separator)...]
            if agent == "codex" || agent == "claude" || agent == "antigravity"
                || agent.hasPrefix("codex-") || agent.hasPrefix("claude-") || agent.hasPrefix("antigravity-") {
                return String(sender[..<separator])
            }
        }
        return sender
    }

    public func rows(showAll: Bool) -> [Row] {
        let folds = !showAll && events.count > 8
        let recent = Set(events.filter { $0.kind == .checkpoint }.suffix(2).map(\.id))
        var rows: [Row] = []
        var turns: [String: Int] = [:]
        var run: [Event] = []
        func flush() {
            guard !run.isEmpty else { return }
            rows.append(run.count > 1 ? Row(kind: .folded, events: run) : Row(run[0]))
            run.removeAll(keepingCapacity: true)
        }
        for (index, event) in events.enumerated() {
            if event.kind == .user || event.kind == .agentMessage || event.presentation?.kind == .interruption {
                // An interrupted turn still gets a summary once the next input arrives.
                for rowIndex in turns.values {
                    rows[rowIndex] = Row(kind: .agentTurn, events: rows[rowIndex].events)
                }
                turns.removeAll()
            }
            if folds, index > 0, event.kind == .checkpoint, !event.isExplicitEntry, !recent.contains(event.id) {
                run.append(event)
            } else {
                flush()
                if event.kind == .agentResponse, let session = event.responseSessionID {
                    if let rowIndex = turns[session] {
                        rows[rowIndex] = Row(kind: .agentTurn, events: rows[rowIndex].events + [event],
                                             isComplete: event.isFinalResponse != false)
                    } else {
                        turns[session] = rows.count
                        rows.append(Row(event))
                    }
                    if event.isFinalResponse == true { turns[session] = nil }
                } else if let merged = rows.last?.merging(event) {
                    rows[rows.count - 1] = merged
                } else {
                    rows.append(Row(event))
                }
            }
        }
        flush()
        return rows
    }
}
