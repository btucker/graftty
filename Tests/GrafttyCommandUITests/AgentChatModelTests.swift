import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentChatModelTests {
    @Test func cloudChatCanSendAReplyDuringAnActiveTurn() async {
        let host = Host(AgentChatSnapshot(binding: binding, turnState: .active))
        let (model, task) = await attached(host, cloud: true)
        defer { task.cancel() }
        model.draft = "Continue"
        #expect(model.canSend)
        #expect(!model.canQueue)
        await model.send()
        #expect(host.submissions.map(\.text) == ["Continue"])
        #expect(host.submissions.first?.mode == nil)
    }

    private let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "T")

    /// A connection whose replies and live updates the test controls.
    private final class Host: @unchecked Sendable {
        var snapshot: AgentChatSnapshot
        var result: AgentChatSubmissionResult = .accepted
        var submissions: [AgentChatSubmission] = []
        var answers: [String] = []
        var questions: [AgentChatWhy] = []
        var answerAccepted = true
        var queuedCancellations: [String] = []
        /// Runs while a submission is in flight, before its result returns.
        var whileSubmitting: (@Sendable () async -> Void)?
        let updates: AsyncStream<AgentChatUpdate>
        let push: AsyncStream<AgentChatUpdate>.Continuation

        init(_ snapshot: AgentChatSnapshot) {
            self.snapshot = snapshot
            (updates, push) = AsyncStream<AgentChatUpdate>.makeStream()
        }

        var connection: AgentChatConnection {
            AgentChatConnection(
                open: { .attached(self.snapshot, self.updates) },
                submit: { submission in
                    self.submissions.append(submission)
                    await self.whileSubmitting?()
                    return self.result
                },
                answer: { _, requestID, _ in
                    self.answers.append(requestID)
                    return self.answerAccepted
                },
                cancelQueued: { _, id in
                    self.queuedCancellations.append(id)
                    return self.snapshot.queuedMessages?.contains { $0.id == id } == true
                },
                explain: { question in
                    self.questions.append(question)
                    return .answer("Level " + String(question.depth))
                }
            )
        }
    }

    private func attached(_ host: Host, cloud: Bool = false) async -> (AgentChatModel, Task<Void, Never>) {
        let model = AgentChatModel(allowsSteering: cloud, retryDelays: [])
        let task = Task { await model.run(host.connection) }
        while model.snapshot == nil { await Task.yield() }
        return (model, task)
    }

    @Test func terminalWhyRequiresAMatchingAssignmentAndOnlyAsksOnce() async throws {
        let model = AgentChatModel(retryDelays: [])
        let host = idleHost()
        let stale = try #require(TerminalWhyRequest(
            selection: "A warning", agentID: binding.agentID, assignmentID: "older", model: model,
            connection: host.connection))
        host.push.finish()
        await stale.run()
        #expect(stale.failed)
        #expect(host.questions.isEmpty)

        let rebound = try #require(TerminalWhyRequest(
            selection: "A warning", agentID: binding.agentID, assignmentID: binding.assignmentID,
            conversationID: "previous", model: model, connection: host.connection))
        await rebound.run()
        #expect(rebound.failed)
        #expect(host.questions.isEmpty)

        let active = idleHost()
        let request = try #require(TerminalWhyRequest(
            selection: "A warning", agentID: binding.agentID, assignmentID: binding.assignmentID,
            model: model, connection: active.connection))
        #expect(active.questions.isEmpty)
        let task = Task { await request.run() }
        defer { task.cancel() }
        for _ in 0..<100 where request.trail?.answers.isEmpty != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(request.trail?.answers == ["Level 1"])
        active.push.finish()
        await task.value
        await request.run()
        #expect(active.questions.map(\.passage) == ["A warning"])
        #expect(active.submissions.isEmpty)
    }

    @Test func eachWhyUsesTheAttachedSessionAndPreservesTheDraft() async throws {
        let host = idleHost()
        let reply = AgentChatItem(id: "response", turnID: "t", kind: .agent, text: "Changed the layout", isComplete: true)
        host.snapshot.items = [reply]
        let (model, task) = await attached(host)
        defer { task.cancel() }
        model.draft = "Next request"
        let context = try #require(FiveWhysContext(reply: reply, passage: "layout", items: host.snapshot.items))
        let trail = model.explanations.open(context, binding: binding)
        #expect(host.questions.isEmpty)
        for _ in 0..<6 { await trail.advance() }
        #expect(host.questions.count == 6)
        #expect(host.questions.last?.previous == ["Level 1", "Level 2", "Level 3", "Level 4", "Level 5"])
        #expect(host.questions.allSatisfy { $0.binding == binding && $0.passage == "layout" })
        #expect(host.submissions.isEmpty)
        #expect(model.draft == "Next request")
    }

    @Test("@spec AGENT-6.292: While the user types in the Agent Chat composer, draft edits shall update composer state without re-evaluating transcript presentation row computation or Markdown block parsing.")
    func draftEditsReuseThePresentedTranscript() async throws {
        let (model, task) = await attached(idleHost())
        defer { task.cancel() }
        let initial = try #require(model.presentation(worktreePath: "/repo"))
        model.draft = "continued"
        #expect(model.presentation(worktreePath: "/repo") === initial)
        #expect(model.presentation(worktreePath: "/other") !== initial)
    }

    @Test("@spec AGENT-6.298: When a viewer pastes images in the chat composer, the application shall keep them in the draft until submission, allow an image-only message, and retain the images if the host rejects the message.")
    func pastedImagesArePartOfTheSubmittedDraft() async {
        let host = idleHost()
        host.snapshot.supportsImages = true
        let (model, task) = await attached(host)
        defer { task.cancel() }
        let image = Data([1, 2, 3])
        model.draftImages = [image]
        #expect(model.canSend)
        #expect(host.submissions.isEmpty)
        host.result = .rejected(.busy)
        await model.send()
        #expect(host.submissions.first?.images == [image])
        #expect(model.draftImages == [image])
        host.result = .accepted
        await model.send()
        #expect(model.draftImages.isEmpty)
    }

    @Test func aLateConfirmationPreservesARepastedImage() async throws {
        let host = idleHost()
        host.snapshot.supportsImages = true
        host.result = .uncertain
        let (model, task) = await attached(host)
        defer { task.cancel() }
        let image = Data([1])
        model.draftImages = [image]
        await model.send()
        model.draftImages.removeAll()
        model.draftImages = [image]
        let submission = try #require(host.submissions.first)
        host.push.yield(.init(sequence: 1, event: .item(.init(id: "echo", turnID: nil,
            kind: .user, text: "[image]", submissionID: submission.submissionID, isComplete: true))))
        while model.snapshot?.sequence != 1 { await Task.yield() }
        #expect(model.draftImages == [image])
    }

    private func idleHost(commands: [AgentChatCommand] = []) -> Host {
        Host(AgentChatSnapshot(binding: binding, commands: commands))
    }

    @Test(arguments: [false, true])
    func activeTurnCannotSendOverAPendingQuestion(cloud: Bool) async {
        let request = AgentChatPendingRequest(id: "7", questions: [.init(id: "goal", text: "What should change?")])
        let host = Host(AgentChatSnapshot(binding: binding, turnState: .active, requests: [request],
                                          queuedMessages: cloud ? nil : []))
        let (model, task) = await attached(host, cloud: cloud)
        defer { task.cancel() }
        model.draft = "Keep this draft"
        #expect(!model.canSend)
        await model.send()
        #expect(host.submissions.isEmpty)
        #expect(model.draft == "Keep this draft")
        host.push.yield(.init(sequence: 1, event: .requestResolved(id: request.id)))
        while model.snapshot?.requests.isEmpty == false { await Task.yield() }
        #expect(model.canSend)
    }

    @Test func providerAnswersRemainSeparateFromMessagesAndIgnoreResolvedRequests() async throws {
        let question = AgentChatQuestion(id: "goal", text: "What should change?")
        let request = AgentChatPendingRequest(id: "7", questions: [question])
        // The request can beat the provider's turn status update.
        let host = Host(AgentChatSnapshot(binding: binding, requests: [request]))
        let (model, task) = await attached(host)
        defer { task.cancel() }
        model.draft = "Keep this draft"
        #expect(!model.canSend)
        let selection = try #require(FiveWhysContext(selection: "A warning"))
        await model.explanations.open(selection, binding: binding).advance()
        #expect(host.questions.isEmpty)
        let form = AgentQuestionForm(request: request, snapshot: host.snapshot)
        form.edit("More contrast", for: question)
        host.answerAccepted = false
        await model.answer(form)
        #expect(form.editable)
        #expect(form.decision == .answers(["goal": ["More contrast"]]))
        host.answerAccepted = true
        await model.answer(form)
        await model.answer(form)
        #expect(form.state == .sent)
        #expect(host.answers == ["7", "7"])
        #expect(model.draft == "Keep this draft")
        #expect(host.submissions.isEmpty)

        let other = AgentQuestionForm(request: request, snapshot: host.snapshot)
        other.edit("Too late", for: question)
        host.push.yield(.init(sequence: 1, event: .requestResolved(id: request.id)))
        while model.snapshot?.requests.isEmpty == false { await Task.yield() }
        #expect(model.canSend)
        await model.answer(other)
        #expect(host.answers.count == 2)
    }

    @Test("@spec AGENT-6.181: When the user chooses a slash command in the graphical composer, the application shall insert its invocation into the editable draft and wait for the user to send it.")
    func choosingACommandEditsTheDraftAndSendsNothing() async {
        let host = idleHost(commands: [AgentChatCommand(name: "review", description: "Review changes")])
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "/rev"
        #expect(model.slashMatches.map(\.name) == ["review"])
        model.choose(model.slashMatches[0])

        #expect(model.draft == "/review ")
        #expect(model.slashMatches.isEmpty)
        #expect(host.submissions.isEmpty)
    }

    @Test("@spec AGENT-6.188: When the user chooses a command from the command list of an agent tab's Chat view, the application shall insert its invocation into the editable draft, close the list, and wait for the user to send it.")
    func choosingFromTheCommandListClosesItAndSendsNothing() async {
        let review = AgentChatCommand(name: "review", description: "Review changes")
        let host = idleHost(commands: [review])
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "half a thought"
        model.isBrowsingCommands = true
        model.choose(review)

        #expect(model.draft == "/review ")
        #expect(!model.isBrowsingCommands)
        #expect(host.submissions.isEmpty)
    }

    @Test("@spec AGENT-6.189: While a draft is expanded in an agent tab's Chat view, the application shall keep it expanded until the user collapses it or the whole draft is sent.")
    func anExpandedDraftCollapsesOnlyWhenAllOfItIsSent() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.isDraftExpanded = true
        model.draft = "a long task"
        host.result = .rejected(.busy)
        await model.send()
        #expect(model.isDraftExpanded)

        host.result = .accepted
        host.whileSubmitting = { await MainActor.run { model.draft += "\nand one more thing" } }
        await model.send()
        #expect(model.draft == "\nand one more thing")
        #expect(model.isDraftExpanded)

        host.whileSubmitting = nil
        await model.send()
        #expect(model.draft.isEmpty)
        #expect(!model.isDraftExpanded)
    }

    @Test func sendingDeliversTheExactDraftOnceAndClearsIt() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "/review the last two commits"
        await model.send()

        #expect(host.submissions.map(\.text) == ["/review the last two commits"])
        #expect(host.submissions.first?.binding == binding)
        #expect(model.draft.isEmpty)
        #expect(model.notice == nil)
    }

    @Test func textTypedWhileAMessageIsSendingStaysInTheDraft() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "first message"
        host.whileSubmitting = { await MainActor.run { model.draft += " and a second thought" } }
        await model.send()

        #expect(host.submissions.map(\.text) == ["first message"])
        #expect(model.draft == " and a second thought")
    }

    @Test func aRejectedDraftIsKeptWithAReason() async {
        let host = idleHost()
        host.result = .rejected(.notController)
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "keep me"
        await model.send()

        #expect(model.draft == "keep me")
        #expect(model.notice != nil)
    }

    @Test func anUncertainDeliveryIsResentOnlyWhenTheUserSendsAgain() async {
        let host = idleHost()
        host.result = .uncertain
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "maybe delivered"
        await model.send()
        #expect(host.submissions.count == 1)
        #expect(model.draft == "maybe delivered")
        #expect(model.notice != nil)

        host.result = .accepted
        await model.send()
        #expect(host.submissions.count == 2)
        #expect(host.submissions[0].submissionID != host.submissions[1].submissionID)
        #expect(model.draft.isEmpty)
    }

    @Test("@spec AGENT-6.201: When a user row in the same conversation confirms the current uncertain submission ID, the application shall dismiss its delivery warning, clear an untouched draft, and preserve the entire draft if edited.", arguments: [false, true], [false, true])
    func uncertainSubmissionIsConfirmed(echoBeforeResult: Bool, editDraft: Bool) async throws {
        let host = Host(.init(binding: binding, queuedMessages: []))
        host.result = .uncertain
        let (model, task) = await attached(host)
        defer { task.cancel() }
        let original = "Hold the Friday export."
        let edited = original + " Next: review Bay."
        model.draft = original
        model.isDraftExpanded = true

        @MainActor @Sendable func publishEcho() async {
            guard let submission = host.submissions.first else { Issue.record("Missing submission"); return }
            if editDraft { model.draft = edited }
            let echo = AgentChatItem(id: "echo", turnID: "turn", kind: .user, text: submission.text,
                submissionID: submission.submissionID, isComplete: true)
            host.push.yield(.init(sequence: 1, event: .turnState(.active)))
            host.push.yield(.init(sequence: 2, event: .item(echo)))
            while model.snapshot?.sequence != 2 { await Task.yield() }
            #expect(model.canSend == (editDraft && !echoBeforeResult))
        }
        if echoBeforeResult { host.whileSubmitting = { await publishEcho() } }
        await model.send()
        if !echoBeforeResult {
            #expect(model.notice != nil)
            #expect(model.draft == original)
            await publishEcho()
        }
        host.push.yield(.init(sequence: 3, event: .turnState(.idle)))
        while model.snapshot?.sequence != 3 { await Task.yield() }

        #expect(model.notice == nil)
        #expect(model.draft == (editDraft ? edited : ""))
        #expect(model.isDraftExpanded == editDraft)
        #expect(model.canSend == editDraft)
        #expect(host.submissions.map(\.text) == [original])
        #expect(model.snapshot?.items.map(\.id) == ["echo"])
    }

    @Test func onlyTheCurrentUserSubmissionCanConfirmDelivery() async throws {
        let host = idleHost()
        host.result = .uncertain
        let (model, task) = await attached(host)
        defer { task.cancel() }
        model.draft = "same text"
        await model.send()
        await model.send()
        let prior = try #require(host.submissions.first)
        let current = try #require(host.submissions.last)
        #expect(prior.submissionID != current.submissionID)
        for (index, item) in [
            AgentChatItem(id: "previous", turnID: nil, kind: .user, text: prior.text,
                          submissionID: prior.submissionID, isComplete: true),
            AgentChatItem(id: "reply", turnID: nil, kind: .agent, text: current.text,
                          submissionID: current.submissionID, isComplete: true)
        ].enumerated() {
            host.push.yield(.init(sequence: index + 1, event: .item(item)))
        }
        while model.snapshot?.sequence != 2 { await Task.yield() }
        #expect(model.notice != nil)
        #expect(model.draft == current.text)
    }

    @Test(arguments: [false, true])
    func reattachedSnapshotCanConfirmOnlyTheSameConversation(sameBinding: Bool) async throws {
        let host = idleHost()
        host.result = .uncertain
        let (model, first) = await attached(host)
        model.draft = "hold"
        await model.send()
        let submission = try #require(host.submissions.first)
        first.cancel()
        await first.value

        let next = sameBinding ? binding : AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "other")
        let echo = AgentChatItem(id: "echo", turnID: nil, kind: .user, text: submission.text,
            submissionID: submission.submissionID, isComplete: true)
        let reattached = Host(.init(binding: next, items: [echo], endedReason: "done"))
        reattached.push.finish()
        await model.run(reattached.connection)
        #expect(model.draft == (sameBinding ? "" : submission.text))
        #expect(model.notice == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func confirmingDeliveryKeepsANewerAnswerErrorAndAnyRetypedDraft(retyped: Bool, answerBeforeResult: Bool) async throws {
        let host = idleHost()
        host.result = .uncertain
        host.answerAccepted = false
        let (model, task) = await attached(host)
        defer { task.cancel() }
        let original = "hold"
        let request = AgentChatPendingRequest(id: "question", kind: .other, summary: "Continue?", canAnswerInChat: true)
        @MainActor @Sendable func answerRequest() async {
            if retyped {
                model.draft = ""
                model.draft = original
            }
            await model.answer(request, .accept)
        }
        if answerBeforeResult { host.whileSubmitting = { await answerRequest() } }
        model.draft = original
        await model.send()
        let submission = try #require(host.submissions.first)
        if !answerBeforeResult { await answerRequest() }
        let answerError = try #require(model.notice)
        #expect(answerError.contains("already answered"))
        let echo = AgentChatItem(id: "echo", turnID: nil, kind: .user, text: submission.text,
            submissionID: submission.submissionID, isComplete: true)
        host.push.yield(.init(sequence: 1, event: .item(echo)))
        while model.snapshot?.sequence != 1 { await Task.yield() }
        #expect(model.draft == (retyped ? submission.text : ""))
        #expect(model.notice == answerError)
    }

    @Test func confirmationPreservesAUnicodeEditWithTheSameAppearance() async throws {
        let host = idleHost()
        host.result = .uncertain
        let (model, task) = await attached(host)
        defer { task.cancel() }
        model.draft = "caf\u{e9}"
        await model.send()
        let submission = try #require(host.submissions.first)
        let edited = "cafe\u{301}"
        model.draft = edited
        let echo = AgentChatItem(id: "echo", turnID: nil, kind: .user, text: submission.text,
            submissionID: submission.submissionID, isComplete: true)
        host.push.yield(.init(sequence: 1, event: .item(echo)))
        while model.snapshot?.sequence != 1 { await Task.yield() }
        #expect(model.draft.utf8.elementsEqual(edited.utf8))
    }

    @Test("@spec AGENT-6.287: While a Chat turn is active, AgentChatModel shall keep sending enabled, clear the draft optimistically on Send now or Queue, restore it on rejection, pull the last queued message into an empty draft on edit, and show echoed mid-turn messages in the conversation as user messages.")
    func workingComposerClearsImmediatelyAndRestoresARejectedDraft() async {
        let queued = ["first", "last"].map {
            AgentChatQueuedMessage(submissionID: $0, text: "Queued " + $0, createdAt: Date())
        }
        let host = Host(.init(binding: binding, turnState: .active, queuedMessages: queued))
        let (model, task) = await attached(host)
        defer { task.cancel() }

        model.draft = "next"
        #expect(model.canSend)
        host.whileSubmitting = { await MainActor.run { #expect(model.draft.isEmpty) } }
        host.result = .rejected(.busy)
        await model.send()
        #expect(model.draft == "next")
        #expect(host.submissions.first?.mode == .steer)

        host.result = .accepted
        await model.queue()
        #expect(model.draft.isEmpty)
        #expect(host.submissions.last?.mode == .queue)

        if let last = model.queuedMessages.last { await model.editQueued(last.id) }
        #expect(host.queuedCancellations == ["last"])
        #expect(model.draft == "Queued last")

        await model.editQueued("first")
        #expect(host.queuedCancellations == ["last", "first"])
        #expect(model.draft == "Queued first\n\nQueued last")

        let echo = AgentChatItem(id: "echo", turnID: "t", kind: .user, text: "Redirect",
                                 isComplete: true, isSteer: true)
        host.push.yield(.init(sequence: 1, event: .item(echo)))
        while model.snapshot?.sequence != 1 { await Task.yield() }
        #expect(model.snapshot?.items.last?.kind == .user)
    }

    @Test func aStaleAnswerLeavesNoActionBehind() async {
        let request = AgentChatPendingRequest(id: "7", kind: .commandApproval, summary: "touch f", canAnswerInChat: true)
        let host = Host(AgentChatSnapshot(binding: binding, turnState: .waitingOnRequest, requests: [request]))
        host.answerAccepted = false
        let (model, task) = await attached(host)
        defer { task.cancel() }

        await model.answer(request, .accept)
        #expect(host.answers == ["7"])
        #expect(model.notice != nil)

        host.push.yield(AgentChatUpdate(sequence: 1, event: .requestResolved(id: "7")))
        while model.snapshot?.requests.isEmpty == false { await Task.yield() }
        #expect(model.snapshot?.requests.isEmpty == true)
    }

    @Test("@spec AGENT-6.301: When a live Chat feed drops, the viewer shall keep the transcript and draft visible, suspend sends, and automatically resume from the last sequence without resending a message.")
    func reconnectsWithoutClearingTheDraft() async throws {
        let host = idleHost()
        host.snapshot.sessionToken = "live"
        let model = AgentChatModel(retryDelays: [.zero, .zero])
        model.draft = "unfinished"
        let bound = binding
        var connection = host.connection
        let (updates, push) = AsyncStream<AgentChatUpdate>.makeStream()
        let first = host.updates
        let initial = host.snapshot
        connection.openResuming = { cursor in
            guard let cursor else { return .attached(initial, first) }
            #expect(cursor.sinceSequence == 1)
            #expect(cursor.sessionToken == "live")
            await MainActor.run {
                #expect(model.snapshot?.sequence == 1)
                #expect(model.isReconnecting)
                #expect(!model.canSend)
            }
            let missed = AgentChatUpdate(sequence: 2, event: .turnState(.idle))
            return .resumed(bound, sequence: 2, [missed], updates, sessionToken: "live")
        }
        host.push.yield(.init(sequence: 1, event: .turnState(.active)))
        host.push.finish()
        push.yield(.init(sequence: 3, event: .ended(reason: "Finished")))
        push.finish()
        await model.run(connection)
        #expect(model.snapshot?.sequence == 3)
        #expect(model.draft == "unfinished")
        #expect(!model.isReconnecting)
        #expect(model.unavailable == nil)
        #expect(host.submissions.isEmpty)
    }

    @Test("@spec AGENT-6.275: When a viewer pastes documents into Chat, the composer shall preserve attachments on rejection, support a document-only message, and remove sent attachments on acceptance.")
    func documentDraftSurvivesRejection() async throws {
        let host = idleHost()
        host.snapshot.supportsDocuments = true
        let (model, task) = await attached(host)
        defer { task.cancel() }
        let file = AgentChatDocument(name: "notes.txt", data: Data("hello".utf8))
        model.draftDocuments = [file]
        #expect(model.canSend)
        host.result = .rejected(.busy)
        await model.send()
        #expect(model.draftDocuments == [file])
        host.result = .accepted
        await model.send()
        #expect(host.submissions.last?.documents == [file])
        #expect(model.draftDocuments.isEmpty)
    }

    @Test func aFeedThatStopsWithoutTheConversationEndingSaysSo() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        host.push.finish()
        await task.value
        #expect(model.snapshot != nil)
        #expect(!model.canSend)
        #expect(model.unavailable == "Chat lost its connection to the agent.")
    }

    @Test("@spec AGENT-6.310: When a cloud conversation ends, Chat shall retain preview and inbox review access while disabling new turns.")
    func endedCloudSessionRetainsFileAndInboxAccess() async throws {
        let binding = AgentChatBinding(agentID: "cloud-demo", assignmentID: "A", conversationID: "T")
        var snapshot = AgentChatSnapshot(binding: binding)
        snapshot.endedReason = "The cloud session ended."
        let host = Host(snapshot)
        host.push.finish()
        var connection = host.connection
        let offer = RemoteOpenOffer(id: UUID(), filename: "final.txt", byteCount: 1)
        connection.preview = { _ in .offers([offer]) }
        connection.teamInbox = { _ in .notes([]) }
        let model = AgentChatModel(allowsSteering: true, retryDelays: [])
        await model.run(connection)
        model.draft = "Another turn"
        #expect(!model.canSend)
        #expect(await model.reviewTeamInbox(.list) == .notes([]))
        #expect(try await model.preparePreview(itemID: "final") == [offer])
    }

    @Test func aFeedThatStopsAfterTheConversationEndedKeepsTheTranscript() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        host.push.yield(AgentChatUpdate(sequence: 1, event: .ended(reason: "The agent exited.")))
        host.push.finish()
        await task.value
        #expect(model.snapshot?.endedReason == "The agent exited.")
        #expect(model.unavailable == nil)
    }

    /// An `open` that waits until the test answers it.
    @MainActor
    private final class PendingOpen {
        private var continuation: CheckedContinuation<AgentChatFeed, Never>?
        var isWaiting: Bool { continuation != nil }
        func wait() async -> AgentChatFeed { await withCheckedContinuation { continuation = $0 } }
        func answer(_ feed: AgentChatFeed) {
            continuation?.resume(returning: feed)
            continuation = nil
        }
    }

    @Test func anOpenAnsweredAfterTheViewLeftChangesNothing() async {
        let host = idleHost()
        let (model, first) = await attached(host)
        first.cancel()
        await first.value

        let pending = PendingOpen()
        let connection = AgentChatConnection(
            open: { await pending.wait() },
            submit: { _ in .rejected(.unavailable) }, answer: { _, _, _ in false }
        )
        let task = Task { await model.run(connection) }
        while !pending.isWaiting { await Task.yield() }
        task.cancel()
        pending.answer(.unavailable("Chat could not reach the host that runs this agent. The terminal is still available."))
        await task.value

        #expect(model.unavailable == nil)
        #expect(model.snapshot?.binding == binding)
    }

    @Test func anUnavailableSessionExplainsWhy() async {
        let model = AgentChatModel()
        let connection = AgentChatConnection(
            open: { .unavailable("Chat is not available for this agent yet. Use Terminal.") },
            submit: { _ in .rejected(.unavailable) }, answer: { _, _, _ in false }
        )
        await model.run(connection)
        #expect(model.unavailable == "Chat is not available for this agent yet. Use Terminal.")
        #expect(model.canSend == false)
    }

    // MARK: - Terminal draft mirroring

    /// Pushes a mirrored terminal draft and waits for the model to see it.
    private func mirror(_ draft: String?, _ host: Host, _ model: AgentChatModel, sequence: Int) async {
        host.push.yield(.init(sequence: sequence, event: .terminalDraft(draft)))
        while model.snapshot?.sequence != sequence { await Task.yield() }
    }

    @Test("@spec AGENT-6.233: While a Chat composer is untouched, the application shall follow the mirrored terminal draft; once the user edits it, the application shall keep the user's text and show that the terminal draft changed.")
    func anUntouchedComposerFollowsTheTerminalDraft() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }

        await mirror("draft one", host, model, sequence: 1)
        #expect(model.draft == "draft one")
        await mirror("draft two", host, model, sequence: 2)
        #expect(model.draft == "draft two")
        #expect(!model.terminalDraftDiverged)

        model.draft = "my words"
        await mirror("draft three", host, model, sequence: 3)
        #expect(model.draft == "my words")
        #expect(model.terminalDraftDiverged)

        host.result = .rejected(.busy)
        await model.send()
        #expect(host.submissions.last?.expectedDraft == "draft two")
    }

    @Test func aChangedTerminalDraftRebasesTheNextSend() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }
        await mirror("a", host, model, sequence: 1)
        model.draft = "mine"
        await mirror("b", host, model, sequence: 2)

        host.result = .rejected(.draftChanged)
        await model.send()
        // An iPhone has no hover, so the notice itself shows what will be replaced.
        #expect(model.notice == "The terminal now holds “b”. Send again to replace it.")
        #expect(model.draft == "mine")
        #expect(!model.terminalDraftDiverged)
        host.result = .accepted
        await model.send()
        #expect(host.submissions.map(\.expectedDraft) == ["a", "b"])
    }

    @Test func anUntouchedTerminalDraftFollowsAChangeDuringSubmit() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }
        await mirror("before", host, model, sequence: 1)
        host.result = .rejected(.draftChanged)
        host.whileSubmitting = {
            host.push.yield(.init(sequence: 2, event: .terminalDraft("after")))
            while await model.snapshot?.sequence != 2 { await Task.yield() }
        }
        await model.send()
        #expect(model.draft == "after")
        #expect(!model.terminalDraftDiverged)
    }

    @Test func anAcceptedSendFollowsTheTerminalAgain() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }
        await mirror("", host, model, sequence: 1)
        model.draft = "hello"
        await model.send()
        #expect(model.draft == "")
        await mirror("typed in the terminal", host, model, sequence: 2)
        #expect(model.draft == "typed in the terminal")
    }

    @Test func anOlderHostOffersOnlyIdleSubmissions() async {
        let host = Host(.init(binding: binding, turnState: .active))
        let (model, task) = await attached(host)
        defer { task.cancel() }
        model.draft = "follow up"
        #expect(!model.canSend)
        await model.send()
        #expect(host.submissions.isEmpty)
        host.push.yield(.init(sequence: 1, event: .turnState(.idle)))
        while model.snapshot?.sequence != 1 { await Task.yield() }
        await model.send()
        #expect(host.submissions.map(\.text) == ["follow up"])
        #expect(host.submissions.first?.mode == nil)
    }

    @Test func aWaitingRequestOffersOnlyQueue() async {
        let host = Host(.init(binding: binding, turnState: .waitingOnRequest, queuedMessages: []))
        let (model, task) = await attached(host)
        defer { task.cancel() }
        model.draft = "after the question"
        await model.send()
        #expect(host.submissions.isEmpty)
        await model.queue()
        #expect(host.submissions.map(\.mode) == [.queue])
    }

    @Test(arguments: [false, true])
    func aQueueEchoConfirmsDeliveryEvenIfTheReplyIsLost(echoBeforeReply: Bool) async {
        let host = Host(.init(binding: binding, turnState: .active, queuedMessages: []))
        let (model, task) = await attached(host)
        defer { task.cancel() }
        host.result = .uncertain
        @MainActor @Sendable func confirmQueue() async {
            guard let sent = host.submissions.first else { Issue.record("Missing queue submission"); return }
            let message = AgentChatQueuedMessage(submissionID: sent.submissionID, text: sent.text, createdAt: Date())
            host.push.yield(.init(sequence: 1, event: .queuedMessages([message])))
            while model.snapshot?.sequence != 1 { await Task.yield() }
        }
        if echoBeforeReply { host.whileSubmitting = { await confirmQueue() } }
        model.draft = "follow up"
        await model.queue()
        if !echoBeforeReply { await confirmQueue() }
        #expect(model.draft.isEmpty)
        #expect(model.notice == nil)
    }

    @Test func aResumedQueueConfirmsAnUncertainSubmissionEvenIfItWasRemovedWhileOffline() async throws {
        let host = Host(.init(binding: binding, turnState: .active, queuedMessages: []))
        host.snapshot.sessionToken = "session"
        let (model, first) = await attached(host)
        host.result = .uncertain
        model.draft = "follow up"
        await model.queue()
        host.push.finish()
        await first.value
        let sent = try #require(host.submissions.first)
        let message = AgentChatQueuedMessage(submissionID: sent.submissionID, text: sent.text, createdAt: Date())
        let missed: [AgentChatUpdate] = [
            .init(sequence: 1, event: .queuedMessages([message])),
            .init(sequence: 2, event: .queuedMessages([]))
        ]
        var connection = host.connection
        let bound = binding
        let (updates, push) = AsyncStream<AgentChatUpdate>.makeStream()
        connection.openResuming = { cursor in
            #expect(cursor?.supportsSteering == true)
            return .resumed(bound, sequence: 2, missed, updates, sessionToken: "session")
        }
        let second = Task { await model.run(connection) }
        while model.snapshot?.sequence != 2 { await Task.yield() }
        #expect(model.notice == nil)
        #expect(model.draft.isEmpty)
        #expect(model.queuedMessages.isEmpty)
        push.finish()
        await second.value
    }

    @Test func acceptedReplyCanPrecedeTheTerminalClear() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }
        await mirror("terminal text", host, model, sequence: 1)
        await model.send()
        #expect(model.draft.isEmpty)
        await mirror("", host, model, sequence: 2)
        #expect(!model.terminalDraftDiverged)
        await mirror("new terminal draft", host, model, sequence: 3)
        #expect(model.draft == "new terminal draft")
    }

    @Test func aConfirmedUncertainSendFollowsTheEmptiedTerminal() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }
        await mirror("draft one", host, model, sequence: 1)
        #expect(model.draft == "draft one")

        host.result = .uncertain
        await model.send()
        let sent = host.submissions[0]
        let echo = AgentChatItem(id: "echo", turnID: nil, kind: .user, text: sent.text,
                                 submissionID: sent.submissionID, isComplete: true)
        host.push.yield(.init(sequence: 2, event: .item(echo)))
        while model.snapshot?.sequence != 2 { await Task.yield() }
        #expect(model.draft == "")

        // Sending emptied the terminal's box.
        await mirror("", host, model, sequence: 3)
        #expect(!model.terminalDraftDiverged)
        model.draft = "next"
        host.result = .accepted
        await model.send()
        #expect((host.submissions.last?.expectedDraft ?? "") == "")
    }

    @Test func terminalBackedRejectionsExplainWhatToDo() async {
        let host = idleHost()
        let (model, task) = await attached(host)
        defer { task.cancel() }
        await mirror("", host, model, sequence: 1)
        host.result = .rejected(.unavailable)

        model.draft = "/compact"
        await model.send()
        #expect(model.notice == "Slash commands and shell mode aren't supported from Chat.")
        model.draft = "!ls"
        await model.send()
        #expect(model.notice == "Slash commands and shell mode aren't supported from Chat.")
        model.draft = "hello"
        await model.send()
        #expect(model.notice == "Clear the terminal's draft to send from Chat.")

        // A conversation with no terminal draft keeps the general copy.
        let codex = idleHost()
        codex.result = .rejected(.unavailable)
        let (other, otherTask) = await attached(codex)
        defer { otherTask.cancel() }
        other.draft = "/review"
        await other.send()
        #expect(other.notice == "The agent could not be reached. Your message was not sent.")
    }
}
