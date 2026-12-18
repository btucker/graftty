import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct CloudTeamTests {
    @Test("@spec AGENT-6.307: When a user enables a cloud team inbox, the Mac shall advertise a review-only address in that worktree’s team and accept messages only from the same project.")
    func routing() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults, inboxRoot: platform.root)
        platform.cloudTeamRouting = library
        var config = CloudConnection()
        config.auth = .codex
        config.allowPaired = true
        try library.save(config, key: "", replacing: nil)
        let session = try library.linkCodexThread(UUID().uuidString, config: config, path: "/repo", name: "Reviewer")
        let viewer = library.chat(path: "/repo", id: session.id, paired: true)
        let local = library.chat(path: "/repo", id: session.id, paired: false)
        #expect(await viewer.teamInbox(.list) == .unavailable)
        try await library.setTeamInbox(true, for: session)
        let response = await ControlRequestCore.handleRequest(.teamList(callerWorktree: "/repo"), platform: platform)
        guard case .teamList(_, let members) = response else { Issue.record("Missing roster"); return }
        let entry = try #require(members.first?.agents.first)
        #expect(entry.delivery == "review")
        #expect(!entry.isReachable)
        #expect(!entry.address.contains(session.sessionID))
        func send(_ path: String) async -> ResponseMessage? {
            await ControlRequestCore.handleRequest(.teamSend(callerWorktree: path, recipient: entry.address,
                text: "Check the change", priority: .urgent), platform: platform)
        }
        platform.state.repos.append(RepoEntry(path: "/else", displayName: "else",
            worktrees: [WorktreeEntry(path: "/else", branch: "main", state: .running)]))
        let scoped = await ControlRequestCore.handleRequest(
            .teamMembers(callerWorktree: "/else", worktree: "/repo", repo: nil), platform: platform)
        guard case .teamList(_, let otherMembers) = scoped else { Issue.record("Missing diagnostic roster"); return }
        #expect(otherMembers.first?.agents.isEmpty == true)
        for path in ["/else", "/missing"] {
            if case .error = await send(path) {} else { Issue.record("Accepted a foreign sender") }
        }
        #expect(await send("/repo") == .ok)
        guard case .notes(let notes) = await viewer.teamInbox(.list) else { Issue.record("Missing inbox"); return }
        let note = try #require(notes.first)
        #expect(notes.count == 1)
        let shared = library.sharedSessions(path: "/repo")
        #expect(shared?.first?.teamInboxCount == 1)
        let metadata = try JSONEncoder().encode(shared)
        #expect(!String(decoding: metadata, as: UTF8.self).contains(note.body))
        #expect(note.urgent)
        #expect(note.body == "Check the change")
        let restored = CloudLibrary(defaults: defaults, inboxRoot: platform.root)
        let reopened = restored.chat(path: "/repo", id: session.id, paired: false)
        #expect(await reopened.teamInbox(.list) == .notes(notes))
        var privateConfig = config
        privateConfig.allowPaired = false
        try library.save(privateConfig, key: "", replacing: config)
        try library.save(config, key: "", replacing: privateConfig)
        #expect(await viewer.teamInbox(.dismiss(note.id)) == .unavailable)
        #expect(await local.teamInbox(.list) == .notes(notes))
        #expect(await local.teamInbox(.dismiss(note.id)) == .notes([]))
        #expect(library.sharedSessions(path: "/repo")?.first?.teamInboxCount == 0)
        let enabled = try #require(library.sessions.first)
        let oldID = try #require(enabled.teamInboxID)
        try await library.setTeamInbox(false, for: enabled)
        #expect(!FileManager.default.fileExists(atPath: platform.root.appendingPathComponent(oldID.uuidString + ".json").path))
        try await library.setTeamInbox(true, for: session)
        await #expect(throws: ProviderError.self) { try await library.setTeamInbox(false, for: enabled) }
        #expect(library.sessions.first?.teamInboxID != nil)
        if case .error = await send("/repo") {} else { Issue.record("Reused a retired address") }
        #expect(await local.teamInbox(.list) == .notes([]))
    }

    @Test("@spec AGENT-6.311: When removing a cloud connection, the Mac shall retire all its inboxes even if an earlier inbox file is already missing.")
    func removalCleansEveryInbox() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults, inboxRoot: platform.root)
        var config = CloudConnection()
        config.auth = .codex
        try library.save(config, key: "", replacing: nil)
        for name in ["First", "Second"] {
            let item = try library.linkCodexThread(UUID().uuidString, config: config, path: "/repo", name: name)
            try await library.setTeamInbox(true, for: item)
        }
        let first = try #require(library.sessions.first?.teamInboxID)
        let second = try #require(library.sessions.last?.teamInboxID)
        try await library.teamStore.erase(first)
        try await library.remove(config)
        #expect(library.cloudAgents(path: "/repo").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: platform.root.appendingPathComponent(second.uuidString + ".json").path))
    }

    @Test(arguments: [401, 403, 429, 500])
    func claudeDistinguishesRejectionFromUncertainSubmission(_ status: Int) async throws {
        var config = CloudConnection()
        config.auth = .direct
        let client = CloudClient(config, unsavedKey: "example") { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let session = CloudSession(connectionID: config.id, sessionID: "sesn_demo", path: "/repo", name: "Claude")
        let chat = CloudChat(session: session, aws: false, read: { _ in [] }, send: {
            try await client.send($0, to: session.sessionID)
        })
        let turn = AgentChatSubmission(binding: session.binding, submissionID: "test", text: "Review")
        let result = await chat.connection.submit(turn)
        #expect(result == (status == 500 ? .uncertain : .rejected(.unavailable)))
    }

    @Test func queueLimitsPreserveExistingNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CloudTeamStore(root: root)
        let inbox = UUID()
        try await store.create(inbox)
        for invalid in ["  ", String(repeating: "é", count: 8193)] {
            let note = CloudTeamNote(sender: "main", body: invalid, urgent: false)
            await #expect(throws: ProviderError.self) { try await store.enqueue(note, in: inbox) }
        }
        let notes = (0..<32).map { CloudTeamNote(sender: "main", body: "Task \($0)", urgent: false) }
        for note in notes { try await store.enqueue(note, in: inbox) }
        let extra = CloudTeamNote(sender: "main", body: "Too many", urgent: true)
        await #expect(throws: ProviderError.self) { try await store.enqueue(extra, in: inbox) }
        let stored = try await store.notes(inbox)
        #expect(stored.map(\.id) == notes.map(\.id))
    }

    @Test func onlyReviewedMessagesEnterClaude() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults, inboxRoot: platform.root)
        let config = CloudConnection()
        try library.save(config, key: "", replacing: nil)
        let session = CloudSession(connectionID: config.id, sessionID: "sesn_demo", path: "/repo", name: "Claude")
        try library.saveSessions([session])
        try await library.setTeamInbox(true, for: session)
        let address = try #require(library.cloudAgents(path: "/repo").first)
        #expect(address.runtime == .claude)
        let team = try #require(TeamLookup.team(for: "/repo", in: platform.state.repos))
        let message = TeamSendRequest(callerWorktree: "/repo", recipient: address.address, text: "Review", priority: .normal)
        #expect(await library.enqueue(message, from: team) == .ok)
        let inbox = try #require(library.sessions.first?.teamInboxID)
        actor Recorder {
            var inputs: [String] = []
            func append(_ text: String) { inputs.append(text) }
        }
        let recorder = Recorder()
        let chat = CloudChat(session: session, aws: false, read: { _ in [] }, send: { event in
            let content = try #require(event["content"] as? [[String: String]])
            await recorder.append(content.first?["text"] ?? "")
        })
        func review(_ request: CloudTeamRequest) async -> CloudTeamResponse {
            await library.review(request, inbox: inbox, binding: session.binding, submit: chat.connection.submit, allowed: { true })
        }
        guard case .notes(let notes) = await review(.list) else { Issue.record("Missing inbox"); return }
        #expect(await recorder.inputs.isEmpty)
        let note = try #require(notes.first)
        #expect(await review(.deliver(note.id)) == .notes([]))
        if case .failure = await review(.deliver(note.id)) {} else { Issue.record("Replayed a delivery") }
        let prompts = await recorder.inputs
        #expect(prompts.count == 1)
        #expect(prompts.first?.hasPrefix("Team message from main\n\nReview\n\n") == true)
        #expect(library.sessions.first?.teamInboxCount == 0)
    }

    @Test("@spec AGENT-6.308: When a reviewer sends a queued team message to a hosted agent, the host shall prevent duplicate submissions across viewers and restarts until the provider explicitly rejects the turn.")
    func review() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CloudTeamStore(root: root)
        let id = UUID()
        try await store.create(id)
        let note = CloudTeamNote(sender: "main", body: "Review this", urgent: false)
        try await store.enqueue(note, in: id)
        let claimed = try await store.claim(note.id, in: id)
        #expect(claimed.body == note.body)
        await #expect(throws: ProviderError.self) { try await store.claim(note.id, in: id) }
        let restarted = CloudTeamStore(root: root)
        await #expect(throws: ProviderError.self) { try await restarted.claim(note.id, in: id) }
        try await restarted.finish(note.id, in: id, result: .rejected(.busy))
        _ = try await restarted.claim(note.id, in: id)
        try await restarted.finish(note.id, in: id, result: .uncertain)
        await #expect(throws: ProviderError.self) { try await restarted.claim(note.id, in: id) }
        let second = CloudTeamNote(sender: "a", body: "New task", urgent: true)
        try await restarted.enqueue(second, in: id)
        _ = try await restarted.claim(second.id, in: id)
        try await restarted.finish(second.id, in: id, result: .accepted)
        let remaining = try await restarted.notes(id)
        #expect(remaining.map(\.id) == [note.id])
        #expect(remaining.first?.attempted == true)
        try await restarted.erase(id)
        await #expect(throws: (any Error).self) { try await restarted.notes(id) }
    }
}
