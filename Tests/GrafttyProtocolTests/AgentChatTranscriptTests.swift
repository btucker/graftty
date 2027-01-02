import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("AgentChatTranscript")
struct AgentChatTranscriptTests {
    private let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "T")

    private func transcript(_ items: [AgentChatItem] = [], sequence: Int = 0) -> AgentChatTranscript {
        AgentChatTranscript(snapshot: AgentChatSnapshot(binding: binding, items: items, sequence: sequence))
    }

    private func user(_ id: String, _ text: String) -> AgentChatItem {
        AgentChatItem(id: id, turnID: "t1", kind: .user, text: text, isComplete: true)
    }

    @Test func replayedUpdatesLeaveOneRowPerMessage() {
        var transcript = transcript([user("u1", "hello")], sequence: 2)
        let replayed = AgentChatUpdate(sequence: 2, event: .item(user("u1", "hello")))
        let fresh = AgentChatUpdate(sequence: 3, event: .item(user("u2", "again")))

        let applied = [transcript.apply(replayed), transcript.apply(fresh), transcript.apply(fresh)]
        #expect(applied == [false, true, false])

        #expect(transcript.snapshot.items.map(\.id) == ["u1", "u2"])
        #expect(transcript.snapshot.sequence == 3)
    }

    @Test func historyAndLiveEventsForTheSameItemMergeInOrder() {
        var transcript = transcript([user("u1", "hello")])
        transcript.apply(.textDelta(itemID: "a1", turnID: "t1", kind: .agent, delta: "Hi "))
        transcript.apply(.textDelta(itemID: "a1", turnID: "t1", kind: .agent, delta: "there"))
        #expect(transcript.snapshot.items.last?.text == "Hi there")
        #expect(transcript.snapshot.items.last?.isComplete == false)

        let done = AgentChatItem(id: "a1", turnID: "t1", kind: .agent, text: "Hi there.", isComplete: true)
        transcript.apply(.item(done))
        // Stale live events that overlap the completed history row.
        transcript.apply(.item(AgentChatItem(id: "a1", turnID: "t1", kind: .agent, text: "", isComplete: false)))
        transcript.apply(.textDelta(itemID: "a1", turnID: "t1", kind: .agent, delta: "Hi "))

        #expect(transcript.snapshot.items.map(\.id) == ["u1", "a1"])
        #expect(transcript.snapshot.items.last == done)
    }

    @Test func aResolvedRequestLeavesNoAction() {
        var transcript = transcript()
        let request = AgentChatPendingRequest(
            id: "0", kind: .commandApproval, summary: "touch file", canAnswerInChat: true
        )
        transcript.apply(.requestOpened(request))
        transcript.apply(.requestOpened(request))
        #expect(transcript.snapshot.requests == [request])

        transcript.apply(.requestResolved(id: "0"))
        #expect(transcript.snapshot.requests.isEmpty)
    }

    @Test("@spec AGENT-6.180: When the running agent advertises a new command list, the application shall replace the slash menu in that tab's Chat view with the advertised names, descriptions, and argument hints.")
    func aCommandUpdateReplacesTheWholeList() {
        var transcript = transcript()
        transcript.apply(.commands([
            AgentChatCommand(name: "review", description: "Review changes"),
            AgentChatCommand(name: "compact", description: "Compact"),
        ]))
        transcript.apply(.commands([AgentChatCommand(name: "plan", description: "Plan", argumentHint: "<goal>")]))
        #expect(transcript.snapshot.commands.map(\.name) == ["plan"])

        transcript.apply(.commands([]))
        #expect(transcript.snapshot.commands.isEmpty)
    }

    @Test func endingTheConversationDropsPendingRequests() {
        var transcript = transcript()
        transcript.apply(.turnState(.waitingOnRequest))
        transcript.apply(.requestOpened(AgentChatPendingRequest(
            id: "0", kind: .other, summary: "question", canAnswerInChat: false
        )))
        transcript.apply(.ended(reason: "The agent switched conversations."))

        #expect(transcript.snapshot.requests.isEmpty)
        #expect(transcript.snapshot.turnState == .idle)
        #expect(transcript.snapshot.endedReason == "The agent switched conversations.")
    }

    @Test func aLeadingSlashOpensTheMenuUntilTheNameEnds() {
        let commands = [
            AgentChatCommand(name: "review", description: "Review", invocation: "$review"),
            AgentChatCommand(name: "preview", description: "Preview"),
            AgentChatCommand(name: "compact", description: "Compact"),
        ]
        #expect(AgentChatSlashQuery(draft: "/", commands: commands)?.matches.count == 3)
        #expect(AgentChatSlashQuery(draft: "/rev", commands: commands)?.matches.map(\.name) == ["review", "preview"])
        #expect(AgentChatSlashQuery(draft: "/review ", commands: commands) == nil)
        #expect(AgentChatSlashQuery(draft: "open src/main.swift", commands: commands) == nil)
        #expect(AgentChatSlashQuery(draft: " /review", commands: commands) == nil)
        #expect(AgentChatSlashQuery(draft: "/zzz", commands: commands) == nil)
        #expect(AgentChatSlashQuery(draft: "/", commands: []) == nil)

        #expect(AgentChatSlashQuery.draft(choosing: commands[0]) == "$review ")
        #expect(AgentChatSlashQuery.draft(choosing: commands[1]) == "/preview ")
    }

    @Test func questionsRoundTripWithoutOfferingOlderPeersApprovalButtons() throws {
        let request = AgentChatPendingRequest(id: "q", questions: [.init(id: "color", text: "Color?")])
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(AgentChatPendingRequest.self, from: data) == request)
        let legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(legacy["canAnswerInChat"] as? Bool == false)
        #expect(legacy["kind"] as? String == "other")
        let answer = AgentChatClientMessage.answer(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"),
                                                   requestID: "q", decision: .answers(["color": ["Gold"]]))
        #expect(try JSONDecoder().decode(AgentChatClientMessage.self, from: JSONEncoder().encode(answer)) == answer)
        #expect(try JSONEncoder().encode(AgentChatDecision.accept) == Data(#""accept""#.utf8))
    }

    @Test func updatesSurviveTheWire() throws {
        let updates = [
            AgentChatUpdate(sequence: 1, event: .textDelta(itemID: "a", turnID: nil, kind: .agent, delta: "x")),
            AgentChatUpdate(sequence: 2, event: .requestResolved(id: "7")),
            AgentChatUpdate(sequence: 3, event: .commands([AgentChatCommand(name: "n", description: "d")])),
        ]
        let data = try JSONEncoder().encode(updates)
        #expect(try JSONDecoder().decode([AgentChatUpdate].self, from: data) == updates)
    }

    @Test func olderAppsShowAnOptionalQuestionAndOlderHostsAskForEachAnswer() throws {
        /// `AgentChatQuestion` before it had `isOptional`.
        struct Older: Decodable, Equatable {
            let id: String, text: String, header: String?, options: [AgentChatQuestion.Option], multiSelect: Bool, allowsText: Bool
        }
        let optional = AgentChatQuestion(id: "team", text: "Team?", isOptional: true), needed = AgentChatQuestion(id: "team", text: "Team?")
        let data = try JSONEncoder().encode(optional)
        #expect(try JSONDecoder().decode(Older.self, from: data) == .init(id: "team", text: "Team?", header: nil, options: [], multiSelect: false, allowsText: true))
        #expect(try JSONDecoder().decode(AgentChatQuestion.self, from: data).isOptional)
        let older = #"{"id":"team","text":"Team?","options":[],"multiSelect":false,"allowsText":true}"#
        #expect(try JSONDecoder().decode(AgentChatQuestion.self, from: Data(older.utf8)) == needed)
        #expect(!needed.isOptional)
        #expect(AgentChatQuestion.accepts([:], for: [optional]))
        #expect(!AgentChatQuestion.accepts([:], for: [needed]))
        #expect(!AgentChatQuestion.accepts(["team": [" "]], for: [optional]))
    }

    @Test func olderMessagesWithoutTerminalDraftFieldsStillDecode() throws {
        let decoder = JSONDecoder()
        let open = try decoder.decode(AgentChatClientMessage.self, from: Data(
            #"{"open":{"worktreePath":"/repo/wt","agentID":"a1"}}"#.utf8))
        #expect(open == .open(worktreePath: "/repo/wt", agentID: "a1", features: nil))
        let submission = try decoder.decode(AgentChatSubmission.self, from: Data(
            #"{"binding":{"agentID":"a","assignmentID":"A","conversationID":"c"},"submissionID":"s","text":"hi"}"#.utf8))
        #expect(submission.expectedDraft == nil)
        #expect(submission.mode == nil)
        let request = try decoder.decode(AgentChatPendingRequest.self, from: Data(
            #"{"id":"r","kind":"commandApproval","summary":"ls","canAnswerInChat":true}"#.utf8))
        #expect(request.decisions == nil)
        let snapshot = try decoder.decode(AgentChatSnapshot.self, from: JSONEncoder().encode(
            AgentChatSnapshot(binding: AgentChatBinding(agentID: "a", assignmentID: "A", conversationID: "c"))))
        #expect(snapshot.terminalDraft == nil)
        #expect(snapshot.queuedMessages == nil)
    }

    @Test func queueUpdatesReplaceTheSnapshotQueueAndEndClearsIt() throws {
        var transcript = transcript()
        let message = AgentChatQueuedMessage(submissionID: "q", text: "Later", createdAt: Date())
        let update = AgentChatUpdate(sequence: 1, event: .queuedMessages([message]))
        let data = try JSONEncoder().encode(update)
        let decoded = try JSONDecoder().decode(AgentChatUpdate.self, from: data)
        transcript.apply(decoded)
        #expect(transcript.snapshot.queuedMessages == [message])
        transcript.apply(.queuedMessages([]))
        #expect(transcript.snapshot.queuedMessages == [])
        transcript.apply(.ended(reason: "Done"))
        #expect(transcript.snapshot.queuedMessages == nil)
    }

    @Test func terminalDraftEventsSetTheSnapshotDraft() {
        var transcript = AgentChatTranscript(snapshot: AgentChatSnapshot(
            binding: AgentChatBinding(agentID: "a", assignmentID: "A", conversationID: "c")))
        transcript.apply(AgentChatUpdate(sequence: 1, event: .terminalDraft("fix the")))
        #expect(transcript.snapshot.terminalDraft == "fix the")
        transcript.apply(AgentChatUpdate(sequence: 2, event: .terminalDraft(nil)))
        #expect(transcript.snapshot.terminalDraft == nil)
    }

    @Test func featureNamesRoundTrip() {
        #expect(AgentChatFeatures(names: ["terminalDraft", "fromTheFuture"]) == .terminalDraft)
        #expect(AgentChatFeatures(names: nil) == [])
        #expect(AgentChatFeatures.terminalDraft.names == ["terminalDraft"])
        let modern: AgentChatFeatures = [.terminalDraft, .midTurnSteering]
        #expect(AgentChatFeatures(names: modern.names) == modern)
    }
}
