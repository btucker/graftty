import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct QuestionPreviewTests {
    /// A temporary worktree and an in-memory library shared by one test.
    private final class Fixture {
        let root: URL
        let store = RemoteOpenStore()
        let turnStart: Date
        let stop = Date() // Stored previews expire by the real clock.

        init() throws {
            turnStart = stop.addingTimeInterval(-800)
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func write(_ text: String, to name: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
        }

        func message(_ text: String, secondsBeforeStop: Double = 1) -> AgentFinalMessage {
            .init(text: text, timestamp: stop.timeIntervalSinceReferenceDate - secondsBeforeStop)
        }

        func publish(files: [String] = [], message: AgentFinalMessage? = nil, turnStartedAt: Date?? = nil,
                     pane: String = "pane") async throws -> QuestionPreview.Result? {
            try await QuestionPreview.publish(.init(worktree: root.path, paneSessionName: pane, files: files,
                turnStartedAt: turnStartedAt ?? turnStart, stoppedAt: stop, finalMessage: message),
                scope: .init(worktree: root.path), store: store, now: stop)
        }

        func preview(_ text: String, name: String, at date: Date, pane: String = "pane",
                     owner: RemoteDeviceID? = nil) async throws -> UUID? {
            try await store.publishPreviews([.init(filename: name, bytes: Data(text.utf8))], worktree: root.path,
                paneSessionName: pane, ownerDeviceID: owner, now: date).first?.previewGroupID
        }

        func offers(in group: UUID?) async -> [RemoteOpenOffer] {
            await store.list(worktree: root.path, now: stop).filter { $0.previewGroupID == group }
        }

        func text(of group: UUID?) async throws -> String {
            let offer = try #require(await offers(in: group).first)
            return String(decoding: try await store.read(id: offer.id, worktree: root.path, offset: 0, now: stop), as: UTF8.self)
        }
    }

    @Test("@spec CONTEXT-129: When an agent stops with a question that names files, the host shall publish the readable files as a worktree preview, reuse an identical preview from the same turn, and link that preview to the question.")
    func publishesNamedFiles() async throws {
        let fixture = try Fixture()
        try fixture.write("design", to: "design.md")
        try fixture.write("<p>mockup</p>", to: "mockup.html")
        let result = try #require(try await fixture.publish(files: ["design.md", "mockup.html"], message: fixture.message("Hi")))
        #expect(await fixture.offers(in: result.id).map(\.filename) == ["design.md", "mockup.html"])
        #expect(result.followed.map(\.url.lastPathComponent) == ["design.md", "mockup.html"])

        var worktree = WorktreeEntry(path: fixture.root.path, branch: "feature")
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: fixture.stop,
            recap: AttentionRecap(title: "Design", completed: "Ready.", next: "Decide.", need: "Approve?"))
        worktree.recordAgentStop(stop)
        var other = stop.occurrence
        other.text = "Another question"
        let linkedOther = worktree.setQuestionPreview(result.id, for: other)
        #expect(!linkedOther)
        let linked = worktree.setQuestionPreview(result.id, for: stop.occurrence)
        #expect(linked)
        #expect(worktree.unseenAgentStop?.questionPreviewID == result.id)
        #expect(worktree.lastAgentStop?.questionPreviewID == result.id)
        #expect(worktree.unseenAgentStop?.occurrence == stop.occurrence, "The link must not make an answer stale")
    }

    @Test func oneUnreadableFileKeepsTheRest() async throws {
        let fixture = try Fixture()
        try fixture.write("design", to: "design.md")
        try fixture.write("secret", to: "../outside-\(fixture.root.lastPathComponent).md")
        defer { try? FileManager.default.removeItem(at: fixture.root.appendingPathComponent("../outside-\(fixture.root.lastPathComponent).md")) }
        let result = try await fixture.publish(files: ["design.md", "missing.md", "../outside-\(fixture.root.lastPathComponent).md"])
        #expect(await fixture.offers(in: result?.id).map(\.filename) == ["design.md"])
        #expect(result?.followed.count == 1)
    }

    @Test func reusesAnIdenticalPreviewFromThisTurnOnly() async throws {
        let fixture = try Fixture()
        try fixture.write("design", to: "design.md")
        let existing = try await fixture.preview("design", name: "design.md", at: fixture.stop.addingTimeInterval(-20))
        _ = try await fixture.preview("later", name: "chart.md", at: fixture.stop.addingTimeInterval(-10))
        let reused = try await fixture.publish(files: ["design.md"])
        #expect(reused?.id == existing)
        #expect(reused?.followed.isEmpty == true, "The original preview already follows its files")
        #expect(await fixture.store.list(worktree: fixture.root.path, now: fixture.stop).count == 2)

        try fixture.write("changed", to: "design.md")
        let changed = try await fixture.publish(files: ["design.md"])
        #expect(changed?.id != existing)
        #expect(try await fixture.text(of: changed?.id) == "changed")
    }

    @Test("@spec CONTEXT-130: When an agent stops with a question and no named file is readable, the host shall link the preview opened during that turn, or else publish the agent's last message from that turn as the question's document, keeping its earlier reply when the last one is a shorter response to a context update request.")
    func fallsBackToThisTurnsPreviewThenMessage() async throws {
        let fixture = try Fixture()
        _ = try await fixture.preview("old", name: "old.md", at: fixture.turnStart.addingTimeInterval(-10))
        let message = fixture.message("The whole explanation")
        let first = try await fixture.publish(files: ["missing.md"], message: message)
        #expect(await fixture.offers(in: first?.id).map(\.filename) == ["Last message.md"])
        #expect(try await fixture.text(of: first?.id) == "The whole explanation")

        _ = try await fixture.preview("other pane", name: "other.md", at: fixture.stop.addingTimeInterval(-5), pane: "other")
        #expect(await fixture.offers(in: try await fixture.publish(message: message)?.id).first?.filename == "Last message.md")
        let opened = try await fixture.preview("new", name: "new.md", at: fixture.stop.addingTimeInterval(-10))
        #expect(try await fixture.publish(message: message)?.id == opened)
        // Without a known turn start, an older preview could be mistaken for this turn's.
        #expect(await fixture.offers(in: try await fixture.publish(message: message, turnStartedAt: .some(nil))?.id).first?.filename == "Last message.md")
    }

    @Test func anOlderTurnsMessageIsNotTheDocument() async throws {
        let fixture = try Fixture()
        #expect(try await fixture.publish(message: fixture.message("Last turn", secondsBeforeStop: 900)) == nil)
        #expect(try await fixture.publish() == nil)
        #expect(await fixture.store.list(worktree: fixture.root.path, now: fixture.stop).isEmpty)
    }

    @Test func lastMessagesDoNotCrowdOutPreviews() async throws {
        let fixture = try Fixture()
        let real = try await fixture.preview("real", name: "real.md", at: fixture.turnStart.addingTimeInterval(-10))
        // A person's own file with the same name is not a stored message.
        let own = try await fixture.preview("own", name: "Last message.md", at: fixture.turnStart.addingTimeInterval(-9))
        var latest: UUID?
        for index in 0..<3 { latest = try await fixture.publish(message: fixture.message("Message \(index)"))?.id }
        _ = try await fixture.publish(message: fixture.message("Reviewer"), pane: "reviewer")
        let groups = await fixture.store.list(worktree: fixture.root.path, now: fixture.stop).filter { $0.paneSessionName == "pane" }.map(\.previewGroupID)
        #expect(groups == [real, own, latest])
        #expect(try await fixture.text(of: latest) == "Message 2")
    }

    /// A question must not cancel or create an automatic opening on a phone.
    @Test func leavesPendingMobileDeliveriesAlone() async throws {
        let fixture = try Fixture()
        let phone = RemoteDeviceID(value: "phone")
        _ = try await fixture.store.publishPreviews([.init(filename: "chart.png", bytes: Data([1]))], worktree: fixture.root.path,
            paneSessionName: "pane", ownerDeviceID: phone, now: fixture.stop.addingTimeInterval(-10))
        try fixture.write("design", to: "design.md")
        _ = try await fixture.publish(files: ["design.md"])
        let owners = await fixture.store.list(worktree: fixture.root.path, now: fixture.stop).map(\.previewOwnerDeviceID)
        #expect(owners == [phone, nil])
    }

    /// While a preview waits for the phone that leads its pane, other devices cannot list it (REMOTE-13.83).
    @Test(arguments: [["design.md"], []])
    func everyDeviceCanOpenTheDocument(files: [String]) async throws {
        let fixture = try Fixture()
        try fixture.write("design", to: "design.md")
        let phone = RemoteDeviceID(value: "phone"), tablet = RemoteDeviceID(value: "tablet")
        let addressed = try await fixture.preview("design", name: "design.md", at: fixture.stop.addingTimeInterval(-10), owner: phone)
        let linked = try #require(try await fixture.publish(files: files, message: fixture.message("Ready.")))
        for device in [phone, tablet] {
            let offers = await fixture.store.list(worktree: fixture.root.path, deviceID: device, now: fixture.stop)
            let offer = try #require(offers.first { $0.previewGroupID == linked.id }, "\(device) cannot list the document")
            let bytes = try await fixture.store.read(id: offer.id, worktree: fixture.root.path, offset: 0, deviceID: device, now: fixture.stop)
            #expect(offer.filename == "design.md" && bytes == Data("design".utf8))
        }
        let pending = await fixture.store.list(worktree: fixture.root.path, now: fixture.stop).filter { $0.previewOwnerDeviceID == phone }
        #expect(pending.map(\.previewGroupID) == [addressed], "The phone still opens its own delivery")
    }

    @Test func stopsFromOlderHostsDecodeWithoutALink() throws {
        let stop = try JSONDecoder().decode(SidebarAgentStop.self, from: Data(#"{"agentName":"Claude","timestamp":1}"#.utf8))
        #expect(stop.questionPreviewID == nil)
    }

    @Test func requestUsesTheAskingAgentsTurn() throws {
        var worktree = WorktreeEntry(path: "/task", branch: "feature")
        func input(_ text: String, at seconds: Double, agent: String) {
            worktree.recordTurnProgress(input: .init(text: text, at: Date(timeIntervalSinceReferenceDate: seconds), runtime: "claude"),
                                        agentID: agent, sessionID: agent, hookEvent: .userPromptSubmit)
        }
        input("Build it", at: 100, agent: "asker")
        input("Review it", at: 150, agent: "reviewer")
        var recap = AttentionRecap(title: "Design", completed: "Ready.", next: "Decide.", need: "Approve?")
        recap.files = ["design.md"]
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 200), recap: recap)
        #expect(QuestionPreview.request(in: worktree, stoppedAt: stop.stoppedAt, paneSessionName: "pane", agentID: "asker",
                                        sessionID: "asker", finalMessage: nil) == nil, "No question is waiting yet")
        worktree.recordAgentStop(stop)
        let request = try #require(QuestionPreview.request(in: worktree, stoppedAt: stop.stoppedAt, paneSessionName: "pane",
                                                           agentID: "asker", sessionID: "asker", finalMessage: nil))
        #expect(request.files == ["design.md"])
        #expect(request.turnStartedAt == Date(timeIntervalSinceReferenceDate: 100))
        #expect(QuestionPreview.request(in: worktree, stoppedAt: .distantPast, paneSessionName: "pane", agentID: "asker",
                                        sessionID: "asker", finalMessage: nil) == nil, "Another stop owns the question")
    }

    /// When the turn that asked at 200 began, as the host's request reports it.
    private func turnStart(in worktree: WorktreeEntry) throws -> Double? {
        var worktree = worktree
        let recap = AttentionRecap(title: "Design", completed: "Ready.", next: "Decide.", need: "Approve?")
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 200), recap: recap)
        worktree.recordAgentStop(stop)
        return try #require(QuestionPreview.request(in: worktree, stoppedAt: stop.stoppedAt, paneSessionName: "pane", agentID: "asker",
                                                    sessionID: "asker", finalMessage: nil)).turnStartedAt?.timeIntervalSinceReferenceDate
    }

    /// The task an agent is launched with stays out of the history, but it starts the first turn.
    @Test func aLaunchPromptStartsTheFirstTurn() throws {
        var worktree = WorktreeEntry(path: "/task", branch: "feature")
        worktree.expectLaunchPrompt("Design it", runtime: .claude)
        worktree.recordTurnProgress(input: .init(text: "Design it", at: Date(timeIntervalSinceReferenceDate: 100), runtime: "claude"),
                                    agentID: "asker", sessionID: "asker", hookEvent: .userPromptSubmit)
        #expect(worktree.history?.inputs.isEmpty == true)
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        #expect(try turnStart(in: restored) == 100)
        let wire = try JSONEncoder().encode(try #require(restored.history).strippingHostInternalState())
        #expect(!String(decoding: wire, as: UTF8.self).contains("asker"), "Clients do not need it")
        worktree.recordTurnProgress(input: .init(text: "Shorter", at: Date(timeIntervalSinceReferenceDate: 150), runtime: "claude"),
                                    agentID: "asker", sessionID: "asker", hookEvent: .userPromptSubmit)
        #expect(try turnStart(in: worktree) == 150)
    }

    /// An answer to a question the agent's own tool asked arrives in the middle of a turn.
    @Test func anAnswerDuringTheTurnDoesNotRestartIt() throws {
        var worktree = WorktreeEntry(path: "/task", branch: "feature")
        worktree.recordTurnProgress(input: .init(text: "Design it", at: Date(timeIntervalSinceReferenceDate: 100), runtime: "claude"),
                                    agentID: "asker", sessionID: "asker", hookEvent: .userPromptSubmit)
        // `AttentionFileHandoff.input` queues transcript answers without an agent or a hook event.
        worktree.recordTurnProgress(input: .init(text: "Use tabs", at: Date(timeIntervalSinceReferenceDate: 150), runtime: "claude"),
                                    agentID: nil, sessionID: "asker", hookEvent: nil)
        #expect(worktree.history?.inputs.count == 2)
        #expect(try turnStart(in: worktree) == 100)
    }
}
