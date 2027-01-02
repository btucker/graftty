import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor struct SentStateTests {
    /// Answers each command when the test says so.
    private actor Host {
        private(set) var isConnected = false
        private(set) var commands: [ConversationCommand] = []
        private var waiting: [CheckedContinuation<ConversationOutcome, Never>] = []
        func take(_ command: ConversationCommand) async -> ConversationOutcome {
            commands.append(command)
            return await withCheckedContinuation { waiting.append($0) }
        }
        func connect() { isConnected = true }
        func answer(_ outcome: ConversationOutcome) async {
            guard await looks(until: { !waiting.isEmpty }) else { return }
            waiting.removeFirst().resume(returning: outcome)
        }
        func isAsked(times: Int) async -> Bool {
            await looks(until: { commands.count >= times })
        }
        /// Each look gives the main actor a turn, because the commands come from there.
        private func looks(until isTrue: () -> Bool) async -> Bool {
            for _ in 0 ..< 4_000 where !isTrue() {
                await MainActor.run {}
                try? await Task.sleep(for: .milliseconds(5))
            }
            return isTrue()
        }
    }

    private let host = Host(), sent = SentState()

    private func model(_ requests: [ConversationRequest] = [], perform: (@Sendable (ConversationCommand) async -> ConversationOutcome)? = nil) async -> ConversationModel {
        let page = ConversationPage(view: .init(requests: requests), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        let updates = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: .init(open: { _ in .attached(page, updates.stream) }, perform: perform ?? { [host] in await host.take($0) }))
        await model.open()
        return model
    }

    private func until(_ isTrue: @MainActor () -> Bool) async {
        _ = await looksUntil(isTrue)
    }

    @Test("""
    @spec CHAT-7.3: When the host refuses a message, the application shall put its text and attachments back into the message box before anything written since, and say why it was refused.
    """)
    func aRefusedMessageComesBack() async {
        let model = await model(), file = AgentChatDocument(name: "a.pdf", data: Data([1]))
        model.draft = .init(text: "First", files: [file], images: [Data([2])])
        sent.send(in: model)
        #expect(model.draft.isEmpty)
        model.draft.text = "Second"
        await host.answer(.refused("The agent is gone."))
        await until { sent.unsettled.isEmpty }
        #expect(model.draft == .init(text: "First\nSecond", files: [file], images: [Data([2])]))
        #expect(sent.refusal == "The agent is gone.")
        model.draft.text = "Third"
        sent.send(in: model)
        #expect(sent.refusal == nil)
    }

    /// Has lost its first answer, and never says more about an ID it knows.
    private actor ForgetfulHost {
        private(set) var ids: [String] = []
        func take(_ command: ConversationCommand) -> ConversationOutcome {
            guard case .send(let id, _, _, _, _) = command else { return .accepted }
            defer { ids.append(id) }
            return ids.isEmpty || ids.contains(id) ? .uncertain : .accepted
        }
    }

    @Test("""
    @spec CHAT-7.4: If it is not known whether a message arrived, then the application shall keep it, not send it again by itself, say that sending it again can deliver it twice, and send it again under a new ID when the user asks.
    """)
    func aMessageOfUnknownFateCanBeSentAgain() async throws {
        let forgetful = ForgetfulHost(), model = await model(perform: { await forgetful.take($0) })
        model.draft.text = "Ship it"
        sent.send(in: model)
        await until { sent.unsettled.first?.outcome == .uncertain }
        let message = try #require(sent.unsettled.first)
        #expect(message.outcome == .uncertain && message.draft.text == "Ship it")
        #expect(await forgetful.ids == [message.id])
        sent.sendAgain(message.id, in: model)
        await until { sent.unsettled.isEmpty || sent.unsettled.first?.outcome == .uncertain }
        #expect(sent.unsettled.isEmpty && model.draft.isEmpty)
        let ids = await forgetful.ids
        #expect(ids.count == 2 && Set(ids).count == 2)
    }

    @Test func refusedMessagesComeBackInTheirOrder() async {
        let model = await model()
        for text in ["One", "Two"] {
            model.draft.text = text
            sent.send(in: model)
        }
        model.draft.text = "Later"
        await host.answer(.refused("The agent is gone."))
        await host.answer(.refused("The agent is gone."))
        await until { sent.unsettled.isEmpty }
        #expect(model.draft.text == "One\nTwo\nLater")
    }

    @Test func aRefusedCommandOfAMenuStaysOutOfTheDraft() async {
        let model = await model()
        model.draft.text = "Half a thought"
        sent.send(.init(name: "compact", description: ""), in: model)
        await host.answer(.refused("Not now."))
        await until { sent.unsettled.isEmpty }
        #expect(model.draft.text == "Half a thought" && sent.refusal == "Not now.")
    }

    @Test func aCommandOfAMenuThatIsTakenBackStaysOutOfTheDraft() {
        let model = ConversationModel(client: SampleConversation.ordinary.client())
        model.draft.text = "Half a thought"
        sent.send(.init(name: "compact", description: ""), in: model)
        sent.takeBack(sent.unsettled[0].id, in: model)
        #expect(sent.unsettled.isEmpty && model.draft.text == "Half a thought")
    }

    private func keepMainThreadBusy(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    @Test func anAnswerBesideTheEndOfTheWaitIsKept() async {
        let model = await model()
        model.draft.text = "Ship it"
        sent.send(in: model)
        #expect(await host.isAsked(times: 1))
        Task.detached { [host] in await host.answer(.uncertain) }
        keepMainThreadBusy(for: 0.8)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(sent.unsettled.map(\.outcome) == [.uncertain])
    }

    @Test func aMessageThatTheListShowsIsSettled() async throws {
        let model = await model()
        model.draft.text = "Ship it"
        sent.send(in: model)
        await host.answer(.uncertain)
        await until { sent.unsettled.first?.outcome == .uncertain }
        let id = try #require(sent.unsettled.first?.id)
        let record = ConversationRecord(id: "r", actor: .user, body: .message(.init(text: "Ship it", submissionID: id, delivery: .uncertain)))
        let view = ConversationView(requests: [.init(id: "q", state: .working, origin: .user, rows: [.init(id: "r", content: .message(record))])])
        #expect(sent.missing(from: view).isEmpty)
        #expect(sent.missing(from: .init()).map(\.id) == [id])
    }

    @Test("""
    @spec CHAT-7.7: While the connection is lost, the application shall keep each sent message on the device, let the user take it back, and deliver it once, in order, when the connection returns.
    """)
    func messagesWaitForTheConnection() async {
        let page = ConversationPage(view: .init(), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        let updates = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: .init(open: { [host] _ in await host.isConnected ? .attached(page, updates.stream) : .unavailable("Gone") },
                                                    perform: { [host] in await host.take($0) }))
        await model.open()
        for text in ["One", "Two", "Three"] {
            model.draft.text = text
            sent.send(in: model)
        }
        #expect(model.draft.isEmpty && sent.unsettled.allSatisfy { $0.outcome == .waitingForConnection })
        model.draft.text = "Later"
        sent.takeBack(sent.unsettled[1].id, in: model)
        #expect(model.draft.text == "Two\nLater")
        #expect(await host.commands.isEmpty)
        await host.connect()
        await model.open()
        #expect(await host.isAsked(times: 1))
        await host.answer(.accepted)
        #expect(await host.isAsked(times: 2))
        await host.answer(.uncertain)
        await until { sent.unsettled.first?.outcome == .uncertain }
        await model.open()
        try? await Task.sleep(for: .milliseconds(20))
        let texts = await host.commands.compactMap { if case .send(_, let text, _, _, _) = $0 { text } else { nil } }
        #expect(texts == ["One", "Three"])
        if let id = sent.unsettled.first?.id { sent.dismiss(id) }
        #expect(sent.unsettled.isEmpty)
    }

    @Test func nothingIsSentWithoutWords() async {
        let model = await model()
        model.draft.text = "  \n"
        sent.send(in: model)
        #expect(sent.unsettled.isEmpty)
        #expect(await host.commands.isEmpty)
    }

    @Test func aMessageCanWaitForTheNextTurn() async {
        let model = await model()
        model.draft.text = "Then the docs"
        model.follow = .reading(rowID: "r", offset: 0)
        sent.send(in: model, afterThisTurn: true)
        #expect(model.follow == .latest)
        #expect(await host.isAsked(times: 1))
        guard case .send(_, let text, _, _, let afterThisTurn)? = await host.commands.first else { Issue.record("Nothing sent"); return }
        #expect(text == "Then the docs" && afterThisTurn)
        await host.answer(.accepted)
    }

    @Test func aStopBelongsToItsRequestAndARefusalEndsIt() async {
        let first = ConversationRequest(id: "q1", state: .working, origin: .user, rows: []), model = await model([first])
        sent.stop(model, at: .distantPast)
        #expect(sent.stopRequestedAt(in: model.view) == .distantPast)
        #expect(sent.stopRequestedAt(in: .init(requests: [.init(id: "q2", state: .working, origin: .user, rows: [])])) == nil)
        sent.forceStop(model)
        #expect(sent.isForcing)
        await host.answer(.accepted)
        await host.answer(.refused("Nothing runs."))
        await until { sent.refusal != nil }
        #expect(sent.refusal == "Nothing runs." && !sent.isForcing && sent.stopRequestedAt(in: model.view) == nil)
        #expect(await host.commands == [.stop, .forceStop])
    }

    @Test func aLateRefusalLeavesTheStopOfTheNextRequest() async {
        let first = ConversationRequest(id: "q1", state: .working, origin: .user, rows: [])
        let page = ConversationPage(view: .init(requests: [first]), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        let updates = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: .init(open: { _ in .attached(page, updates.stream) }, perform: { [host] in await host.take($0) }))
        await model.open()
        sent.stop(model)
        #expect(await host.isAsked(times: 1))
        updates.continuation.yield(.init(sequence: 1, change: .init(requests: [.init(id: "q1", state: .done, origin: .user), .init(id: "q2", state: .working, origin: .user)])))
        await until { model.view.requests.count == 2 }
        sent.stop(model, at: .distantPast)
        await host.answer(.refused("Nothing runs."))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(sent.stopRequestedAt(in: model.view) == .distantPast && sent.refusal == nil)
        await host.answer(.accepted)
    }

    @Test func aMessageSentAfterStopKeepsTheStop() async {
        let working = ConversationRequest(id: "q1", state: .working, origin: .user, rows: []), model = await model([working])
        sent.stop(model, at: .distantPast)
        let waiting = ConversationRequest(id: "q2", state: .waitingToStart, origin: .user, rows: [])
        #expect(sent.stopRequestedAt(in: .init(requests: [working, waiting])) == .distantPast)
        await host.answer(.accepted)
    }

    @Test func aStopEndsWithItsRequestAndLeavesAHiddenTurnAlone() async {
        let model = await model([.init(id: "q1", state: .working, origin: .user, rows: [])])
        sent.stop(model, at: .distantPast)
        let hidden = ConversationView(requests: [.init(id: "q1", state: .stopped, origin: .user, rows: [])], isTurnRunning: true)
        #expect(sent.stopRequestedAt(in: hidden) == nil)
        await host.answer(.accepted)
    }

    @Test func aStopRefusedAfterTheWorkEndedIsNoError() async {
        let model = await model()
        sent.stop(model)
        sent.workEnded()
        await host.answer(.refused("Nothing runs."))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(sent.refusal == nil)
    }

    @Test func aPickOfUnknownFateShowsWhatTheAgentReports() async {
        let model = await model()
        sent.choose(.mode, "plan", in: model)
        await host.answer(.uncertain)
        await until { sent.refusal != nil }
        #expect(sent.choices.isEmpty && sent.refusal == "It’s not known whether that worked.")
    }

    @Test func aMessageWhoseTurnComesOfflineWaitsAgain() async {
        let page = ConversationPage(view: .init(), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        let updates = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: .init(open: { _ in .attached(page, updates.stream) }, perform: { [host] in await host.take($0) }))
        await model.open()
        for text in ["One", "Two"] {
            model.draft.text = text
            sent.send(in: model)
        }
        #expect(await host.isAsked(times: 1))
        updates.continuation.finish()
        await until { model.connection == .lost }
        await host.answer(.uncertain)
        await until { sent.unsettled.last?.outcome == .waitingForConnection }
        #expect(sent.unsettled.map(\.outcome) == [.uncertain, .waitingForConnection])
        #expect(await host.commands.count == 1)
    }

    @Test func aPickShowsAtOnceAndGoesBackWhenRefused() async {
        let model = await model()
        sent.choose(.mode, "plan", in: model)
        #expect(sent.choices[.mode] == "plan")
        await host.answer(.refused("Not now."))
        await until { sent.refusal != nil }
        #expect(sent.choices.isEmpty && sent.refusal == "Not now.")
        sent.choose(.model, "large", in: model)
        #expect(await host.isAsked(times: 2))
        await host.answer(.accepted)
        #expect(await host.commands == [.setMode("plan"), .setModel("large")])
        await until { sent.settingsChanged(); return sent.choices.isEmpty }
        #expect(sent.choices.isEmpty)
    }
}
