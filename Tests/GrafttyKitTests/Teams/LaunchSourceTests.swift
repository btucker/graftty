import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
struct LaunchSourceTests {
    static let caller = "codex-123456789abc"

    /// A caller agent named Planner in `/repo`, with `stage` applied as a pending handoff the add must drain first.
    private func launch(launcherSource: AgentLaunchSource? = nil, drainSucceeds: Bool = true,
                        prepareOwner: (inout ManagedAgent) throws -> Void = { _ in },
                        stage: @escaping @MainActor (inout WorktreeEntry) -> Void) async throws -> (AgentLaunchSource?, Int) {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        platform.drainSucceeds = drainSucceeds
        var owner = ManagedAgent(name: "Planner", provider: .codex, parent: nil, status: .running)
        owner.nativeAgentID = Self.caller
        if let launcherSource { owner.bindLaunchSource(launcherSource) }
        try prepareOwner(&owner)
        platform.state.repos[0].worktrees[0].agents = [owner]
        platform.onDrainAttentionHandoff = { stage(&platform.state.repos[0].worktrees[0]) }
        let response = await ControlRequestCore.handleRequest(.agent(.init(action: .add, callerWorktree: "/repo",
            callerAgentID: Self.caller, name: "Uploader", worktree: "/repo", provider: .claude)), platform: platform)
        guard case .agents = response else {
            Issue.record("Expected agent launch, got \(String(describing: response))")
            return (nil, platform.drainCalls)
        }
        let child = try #require(platform.state.repos[0].worktrees[0].agents.first { $0.name == "Uploader" })
        return (child.launchSource, platform.drainCalls)
    }

    private static func userTurn(_ text: String, at date: Date = .now, sessionID: String? = "s1") -> (inout WorktreeEntry) -> Void {
        { $0.recordTurnProgress(input: .init(text: text, at: date), agentID: caller, sessionID: sessionID, hookEvent: .userPromptSubmit) }
    }

    /// The launcher's first turn: the prompt Graftty launched it with, delivered through its user-prompt hook.
    private static let launchPromptTurn: (inout WorktreeEntry) -> Void = { row in
        let owner = row.agents[0]
        let prompt = owner.launchPrompt(WorktreeAgentLaunchCommand.initialPrompt(owner.initialPrompt))
        let input = WorktreeHistory.UserInput(text: prompt, at: .now, runtime: "codex")
        row.recordTurnProgress(input: input, agentID: caller, sessionID: "s1", hookEvent: .userPromptSubmit)
    }

    @Suite("@spec CONTEXT-107: When an agent launches another agent, the host shall apply pending handoff events first and record the launch source, including the launching turn's user-typed words only when that turn's active input is from the user.")
    @MainActor
    struct Binding {
        let base = LaunchSourceTests()

        @Test func userStartedTurnRecordsWords() async throws {
            let (source, drains) = try await base.launch(stage: LaunchSourceTests.userTurn("keep it small"))
            let launch = try #require(source)
            #expect(drains == 1)
            #expect(launch.words == "keep it small")
            #expect(launch.wordsTruncated == false)
            #expect(launch.launcherName == "Planner")
            #expect(launch.launcherWorktreePath == "/repo")
            #expect(launch.inputID != nil)
            #expect(launch.answeredProposal == nil)
            #expect(launch.viaChain == nil)
        }

        @Test func peerStartedTurnRecordsNoWords() async throws {
            let (source, _) = try await base.launch { row in
                LaunchSourceTests.userTurn("keep it small")(&row)
                let peer = WorktreeHistory.UserInput(text: "<graftty-peer-message from=\"peer\">hello</graftty-peer-message>",
                                                     at: .now.addingTimeInterval(1), runtime: "codex")
                row.recordTurnProgress(input: peer, agentID: LaunchSourceTests.caller, sessionID: "s1", hookEvent: .userPromptSubmit)
            }
            let launch = try #require(source)
            #expect(launch.words == nil)
            #expect(launch.inputID == nil)
            #expect(launch.launcherName == "Planner")
        }

        @Test func mixedInputWithoutPartsFailsClosed() async throws {
            let text = "<graftty-peer-message agent=\"reviewer\">\nLooks good.\n</graftty-peer-message>\n\nkeep it small"
            let mixed = WorktreeHistory.UserInput(text: text, at: .now, runtime: "codex")
            try #require(mixed.source == nil && mixed.parts == nil && mixed.isFromUser)
            let (source, _) = try await base.launch {
                $0.recordTurnProgress(input: mixed, agentID: LaunchSourceTests.caller, sessionID: "s1", hookEvent: .userPromptSubmit)
            }
            let launch = try #require(source)
            #expect(launch.inputID == mixed.id)
            #expect(launch.words == nil)
            #expect(launch.answeredProposal == nil)
        }

        @Test func shortReplyRecordsTheProposalItAnswered() async throws {
            let asked = Date.now
            let (source, _) = try await base.launch { row in
                row.recordAgentResponse(.init(id: "r0", text: "Something older", at: asked.addingTimeInterval(-5), runtime: "codex", sessionID: "s1"))
                row.recordAgentResponse(.init(id: "r1", text: "I'll add an upload channel", at: asked, runtime: "codex", sessionID: "s1"))
                LaunchSourceTests.userTurn("yes, do that", at: asked.addingTimeInterval(2))(&row)
                row.recordAgentResponse(.init(id: "r2", text: "Later reply", at: asked.addingTimeInterval(3), runtime: "codex", sessionID: "s1"))
            }
            #expect(source?.answeredProposal == "I'll add an upload channel")
        }

        @Test("A short reply's proposal comes only from the launcher's own session")
        func proposalComesOnlyFromTheLauncherSession() async throws {
            let asked = Date.now
            let (source, _) = try await base.launch { row in
                row.recordAgentResponse(.init(id: "r1", text: "I'll add an upload channel", at: asked, runtime: "codex", sessionID: "s1"))
                row.recordAgentResponse(.init(id: "r2", text: "Shall I delete the cache?", at: asked.addingTimeInterval(1), runtime: "claude", sessionID: "other"))
                LaunchSourceTests.userTurn("yes, do that", at: asked.addingTimeInterval(2))(&row)
            }
            #expect(source?.answeredProposal == "I'll add an upload channel")

            let (unattributed, _) = try await base.launch { row in
                row.recordAgentResponse(.init(id: "r1", text: "I'll add an upload channel", at: asked, runtime: "codex", sessionID: "s1"))
                LaunchSourceTests.userTurn("yes, do that", at: asked.addingTimeInterval(2), sessionID: nil)(&row)
            }
            #expect(unattributed?.words == "yes, do that")
            #expect(unattributed?.answeredProposal == nil)
        }

        @Test("A launcher's own launch prompt is never quoted as the user's words", arguments: [
            "Investigate the flaky upload test",
            "  \nInvestigate the flaky upload test",
            "Investigate the flaky upload test  \t",
            String(repeating: "Investigate the flaky upload test. ", count: 80),
        ])
        func launcherLaunchPromptIsNeverUserWords(task: String) async throws {
            let (source, _) = try await base.launch(prepareOwner: { $0.initialPrompt = task }, stage: LaunchSourceTests.launchPromptTurn)
            let launch = try #require(source)
            #expect(launch.words == nil)
            #expect(launch.inputID == nil)
            #expect(launch.answeredProposal == nil)
            #expect(launch.launcherName == "Planner")
            #expect(launch.launcherWorktreePath == "/repo")
        }

        @Test("User words that only begin with the launcher's task are still the user's")
        func userWordsBeginningWithTheLaunchTaskAreKept() async throws {
            let (source, _) = try await base.launch(prepareOwner: { $0.initialPrompt = "Fix the tests" },
                                                    stage: LaunchSourceTests.userTurn("Fix the tests in Parser too, then add a reviewer"))
            #expect(try #require(source).words == "Fix the tests in Parser too, then add a reviewer")
        }

        @Test func launcherLaunchPromptWithImageReferencesIsNeverUserWords() async throws {
            let (source, _) = try await base.launch(prepareOwner: { $0.initialPrompt = "Investigate the flaky upload test" }) { row in
                let owner = row.agents[0]
                let task = WorktreeAgentLaunchCommand.initialPrompt(owner.initialPrompt)
                    + "\n\nRead the following attached images before working on this task:\n- /tmp/a.png"
                let input = WorktreeHistory.UserInput(text: owner.launchPrompt(task), at: .now, runtime: "codex")
                row.recordTurnProgress(input: input, agentID: LaunchSourceTests.caller, sessionID: "s1", hookEvent: .userPromptSubmit)
            }
            #expect(try #require(source).words == nil)
        }

        @Test func retriedLauncherLaunchPromptIsNeverUserWords() async throws {
            let (source, _) = try await base.launch(prepareOwner: { owner in
                owner.initialPrompt = "Investigate the flaky upload test"
                owner.launchFailed(reason: "boom")
                try owner.retryLaunch()
            }, stage: LaunchSourceTests.launchPromptTurn)
            #expect(try #require(source).words == nil)
        }

        @Test func unresolvedLauncherLaunchPromptIsNeverUserWords() async throws {
            // The caller's native identity is not yet bound to its managed agent, so no owner resolves.
            let (source, _) = try await base.launch(prepareOwner: { owner in
                owner.initialPrompt = "Investigate the flaky upload test"
                owner.nativeAgentID = nil
            }, stage: LaunchSourceTests.launchPromptTurn)
            let launch = try #require(source)
            #expect(launch.words == nil)
            #expect(launch.inputID == nil)
        }

        @Test func failedDrainBindsNoWords() async throws {
            let (source, drains) = try await base.launch(drainSucceeds: false, stage: LaunchSourceTests.userTurn("keep it small"))
            let launch = try #require(source)
            #expect(drains == 1)
            #expect(launch.words == nil)
            #expect(launch.inputID == nil)
            #expect(launch.launcherName == "Planner")
        }

        @Test func longReplyRecordsNoProposal() async throws {
            let asked = Date.now
            let (source, _) = try await base.launch { row in
                row.recordAgentResponse(.init(id: "r1", text: "I'll add an upload channel", at: asked, runtime: "codex"))
                LaunchSourceTests.userTurn("please add the upload channel and keep the old path working", at: asked.addingTimeInterval(2))(&row)
            }
            #expect(source?.answeredProposal == nil)
        }

        @Test func launcherWithItsOwnSourceExtendsTheChain() async throws {
            let lead = AgentLaunchSource(launcherName: "Lead", launcherWorktreePath: "/repo/main", launcherWorktreeName: "main",
                launchedAt: .now, viaChain: [.init(name: "Scout", worktreeName: "scouting")])
            let (source, _) = try await base.launch(launcherSource: lead, stage: LaunchSourceTests.userTurn("go"))
            #expect(source?.viaChain == [.init(name: "Scout", worktreeName: "scouting"), .init(name: "Lead", worktreeName: "main")])
        }
    }

    @Test("@spec CONTEXT-108: The application shall keep an agent's launch source unchanged across restart, retry and resume.")
    func launchSourceSurvivesRestartRetryAndResume() throws {
        let source = AgentLaunchSource(launcherName: "Planner", launcherWorktreePath: "/repo", launcherWorktreeName: "main",
            launchedAt: Date(timeIntervalSinceReferenceDate: 1000), inputID: UUID(),
            inputAt: Date(timeIntervalSinceReferenceDate: 990), words: "keep it small", wordsTruncated: false)

        var closed = ManagedAgent(name: "Uploader", provider: .claude, parent: nil, status: .closed)
        closed.bindLaunchSource(source)
        closed.providerSessionID = "conversation"
        try closed.restartConversation()
        #expect(closed.launchSource == source)

        var failed = ManagedAgent(name: "Uploader", provider: .claude, parent: nil, status: .starting)
        failed.bindLaunchSource(source)
        failed.launchFailed(reason: "boom")
        try failed.retryLaunch()
        #expect(failed.launchSource == source)

        var waiting = ManagedAgent(name: "Uploader", provider: .claude, parent: nil, status: .awaitingCleanup)
        waiting.bindLaunchSource(source)
        try waiting.resume()
        #expect(waiting.launchSource == source)

        let other = AgentLaunchSource(launcherName: "Other", launcherWorktreePath: "/x", launcherWorktreeName: "x", launchedAt: .now)
        waiting.bindLaunchSource(other)
        #expect(waiting.launchSource == source, "a launch source is set once")

        let restored = try JSONDecoder().decode(ManagedAgent.self, from: JSONEncoder().encode(waiting))
        #expect(restored.launchSource == source)
        let older = try JSONDecoder().decode(ManagedAgent.self, from: JSONEncoder().encode(
            ManagedAgent(name: "Old", provider: .codex, parent: nil)))
        #expect(older.launchSource == nil)
    }

    @Test("@spec CONTEXT-115: The application shall take launch-source words, which it renders in the user style, only from the user-typed parts of an input.")
    func userWordsKeepsOnlyUserParts() throws {
        let shown = HarnessTimelinePresentation(kind: .voiceInput, items: [.init(value: "a")])
        let input = WorktreeHistory.UserInput(text: "a b c", at: .now, parts: [
            .init(source: .user, text: "a", presentation: shown),
            .init(source: .agent("peer"), text: "b"),
            .init(source: .user, text: "c"),
        ])
        let words = try #require(AgentLaunchSource.userWords(from: input))
        #expect(words.text == "a\n…\nc")
        #expect(words.truncated == false)
    }

    @Test func overLongWordsAlwaysMarkTruncation() {
        let long = String(repeating: "a", count: AgentLaunchSource.maximumWordsLength + 1)
        for flag in [nil, false] as [Bool?] {
            let source = AgentLaunchSource(launcherName: "P", launcherWorktreePath: "/repo", launcherWorktreeName: "main",
                launchedAt: .now, words: long, wordsTruncated: flag)
            #expect(source.words?.count == AgentLaunchSource.maximumWordsLength)
            #expect(source.wordsTruncated == true)
        }
    }

    @Test func userWordsTrimsWholeTextAndRejectsBlank() throws {
        /// Stored history can hold text the current initializer would have trimmed.
        func stored(_ text: String) throws -> WorktreeHistory.UserInput {
            let input = WorktreeHistory.UserInput(text: "placeholder", at: .now)
            var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
            object["text"] = text
            let decoded = try JSONDecoder().decode(WorktreeHistory.UserInput.self, from: JSONSerialization.data(withJSONObject: object))
            try #require(decoded.source == .user && decoded.parts == nil)
            return decoded
        }
        #expect(AgentLaunchSource.userWords(from: try stored("  keep it small \n"))?.text == "keep it small")
        #expect(AgentLaunchSource.userWords(from: try stored(" \n\t ")) == nil)
    }

    @Test func projectionCarriesTheLaunchSource() throws {
        let source = AgentLaunchSource(launcherName: "Planner", launcherWorktreePath: "/repo", launcherWorktreeName: "main",
            launchedAt: Date(timeIntervalSinceReferenceDate: 1000), words: "keep it small", wordsTruncated: false)
        var agent = ManagedAgent(name: "Uploader", provider: .claude, parent: nil)
        agent.bindLaunchSource(source)
        var entry = WorktreeEntry(path: "/repo", branch: "main", state: .running)
        entry.agents = [agent]
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [entry])
        let info = WorktreePanes(entry: entry, repo: repo, inputs: .init(origin: nil, projectID: "/repo", displayName: "main"))
        #expect(info.agents?.first?.launchSource == source)
    }
}
