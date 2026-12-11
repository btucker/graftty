import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct WorktreeHistoryPersistenceTests {
    @Test("@spec PERSIST-1.3: When saving state that contains inline worktree history, the application shall move the history out of state.json, preserve it across relaunch and paired snapshots, and reuse it on unrelated saves.")
    func migratesInlineHistoryAndKeepsWireHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        let input = WorktreeHistory.UserInput(text: "Original prompt", at: .now)
        row.recordUserInput(input)
        let response = WorktreeHistory.AgentResponse(id: "reply", text: "Timeline response", at: .now, runtime: "codex")
        row.recordAgentResponse(response)
        let legacy = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        try JSONEncoder().encode(legacy).write(to: url)
        var state = AppState.loadOrFreshBackingUpCorruption(from: directory)
        try state.save(to: directory)
        let first = try String(contentsOf: url, encoding: .utf8)
        #expect(!first.contains(input.text))
        #expect(!first.contains(response.text))
        let historyDirectory = directory.appendingPathComponent("worktree-history")
        let files = try FileManager.default.contentsOfDirectory(at: historyDirectory, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let sidecar = try #require(files.first)
        let original = try FileManager.default.attributesOfItem(atPath: sidecar.path)
        state.sidebarWidth += 1
        try state.save(to: directory)
        let unchanged = try FileManager.default.attributesOfItem(atPath: sidecar.path)
        #expect(original[.systemFileNumber] as? NSNumber == unchanged[.systemFileNumber] as? NSNumber)
        #expect(try FileManager.default.contentsOfDirectory(atPath: historyDirectory.path) == [sidecar.lastPathComponent])
        let restored = try #require(AppState.load(from: directory).worktree(forPath: row.path))
        #expect(restored.history == row.history)
        let metadata = SidebarHostNavigation.metadata(for: restored, projectID: "repo", folders: [])
        let wire = try JSONDecoder().decode(SidebarWorktreeMetadata.self, from: JSONEncoder().encode(metadata))
        #expect(WorktreeTimeline(history: wire.history, brief: nil).events.map(\.completed) == [input.text, response.text])
    }

    @Test func fullResponseHistoryKeepsTheManifestSmall() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        let text = String(repeating: "x", count: 4_000)
        for index in 0..<128 {
            row.recordAgentResponse(.init(id: String(index), text: text, at: Date(timeIntervalSince1970: Double(index)), runtime: "codex"))
        }
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        #expect(try JSONEncoder().encode(state).count > 512_000)
        try state.save(to: directory)
        #expect(try Data(contentsOf: directory.appendingPathComponent("state.json")).count < 4_096)
        #expect(try AppState.load(from: directory) == state)
    }

    @Test("@spec PERSIST-2.16: While referenced worktree history revisions are unchanged since the previous successful save, the application shall skip scanning and synchronizing `worktree-history` while still performing a full orphan sweep on the first save after launch or after a save failure.")
    func persisterSkipsHistoryDirectoryScanWhenRevisionsUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordUserInput(.init(text: "Initial prompt", at: .now))
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])

        // Plant an orphan history file before launch to verify the first save sweeps it.
        let historyDir = directory.appendingPathComponent("worktree-history", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        let orphan = historyDir.appendingPathComponent("\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: orphan)

        let cache = WorktreeHistorySyncCache()
        try state.save(to: directory, historySync: cache)
        #expect(!FileManager.default.fileExists(atPath: orphan.path), "first save must sweep pre-existing orphans")
        #expect(cache.directoryScanCount == 1)
        #expect(cache.directoryFsyncCount <= 1)

        // Second save with unchanged history revisions skips both directory scan and history fsync.
        state.sidebarWidth += 10
        try state.save(to: directory, historySync: cache)
        #expect(cache.directoryScanCount == 1, "unchanged history revisions should skip scanning worktree-history")
        #expect(cache.directoryFsyncCount == 0, "unchanged history revisions should skip fsync on worktree-history")

        // Mutating history writes the new sidecar and removes the superseded one without scanning.
        state.repos[0].worktrees[0].recordUserInput(.init(text: "Second prompt", at: .now))
        try state.save(to: directory, historySync: cache)
        #expect(cache.directoryScanCount == 1, "incremental history update should not rescan worktree-history")
        #expect(try FileManager.default.contentsOfDirectory(atPath: historyDir.path).count == 1)
        #expect(try AppState.load(from: directory) == state)

        // After a failed save, cache invalidates and the next save performs a full orphan sweep.
        let orphan2 = historyDir.appendingPathComponent("\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: orphan2)
        cache.invalidate()
        state.sidebarWidth += 5
        try state.save(to: directory, historySync: cache)
        #expect(!FileManager.default.fileExists(atPath: orphan2.path), "invalidated cache must trigger a full orphan sweep")
        #expect(cache.directoryScanCount == 2)

        // External deletion of worktree-history/ recovers in-place on the next save.
        try FileManager.default.removeItem(at: historyDir)
        state.repos[0].worktrees[0].recordUserInput(.init(text: "After dir deletion", at: .now))
        try state.save(to: directory, historySync: cache)
        #expect(try AppState.load(from: directory) == state)
    }

    @Test func failureToStageHistoryLeavesLegacyStateIntact() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordUserInput(.init(text: "Retain this event", at: .now))
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        let bytes = try JSONEncoder().encode(state)
        try bytes.write(to: url)
        let blocker = directory.appendingPathComponent("worktree-history")
        try Data().write(to: blocker)
        #expect(throws: (any Error).self) { try state.save(to: directory) }
        #expect(try Data(contentsOf: url) == bytes)
        try FileManager.default.removeItem(at: blocker)
        try state.save(to: directory)
        #expect(try AppState.load(from: directory) == state)
    }

    @Test func failedManifestPublicationDiscardsNewSidecars() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("state.json"), withIntermediateDirectories: true)
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordUserInput(.init(text: "Pending", at: .now))
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        #expect(throws: (any Error).self) { try state.save(to: directory) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("worktree-history").path).isEmpty)
    }

    @Test func unreadableSidecarPreservesTheManifestAndHealthyRows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordUserInput(.init(text: "Recoverable event", at: .now))
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        try state.save(to: directory)
        let manifest = directory.appendingPathComponent("state.json")
        let bytes = try Data(contentsOf: manifest)
        let folder = directory.appendingPathComponent("worktree-history")
        let sidecar = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let history = try Data(contentsOf: sidecar)
        for corrupt in [false, true] {
            if corrupt { try Data("{".utf8).write(to: sidecar) }
            else { try FileManager.default.removeItem(at: sidecar) }
            #expect(throws: (any Error).self) { try AppState.load(from: directory) }
            let lookup = try AppState.loadForLookup(from: directory)
            #expect(lookup.worktree(forPath: row.path)?.id == row.id)
            #expect(throws: (any Error).self) { try lookup.save(to: directory) }
            let fallback = AppState.loadOrFreshBackingUpCorruption(from: directory)
            #expect(fallback.worktree(forPath: row.path)?.branch == row.branch)
            #expect(throws: (any Error).self) { try fallback.save(to: directory) }
            #expect(try Data(contentsOf: manifest) == bytes)
        }
        try history.write(to: sidecar)
        #expect(try AppState.load(from: directory) == state)
    }

    @Test func recoveryPreservesHistoriesReferencedByABrokenManifest() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordUserInput(.init(text: "Survives recovery", at: .now))
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        try state.save(to: directory)
        let manifest = directory.appendingPathComponent("state.json")
        var broken = try Data(contentsOf: manifest)
        broken.removeLast()
        try broken.write(to: manifest)
        let fresh = AppState.loadOrFreshBackingUpCorruption(from: directory, now: { Date(timeIntervalSince1970: 10) })
        try fresh.save(to: directory)
        let archive = directory.appendingPathComponent("worktree-history.corrupt.10000")
        let file = try #require(FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil).first)
        #expect(try JSONDecoder().decode(WorktreeHistory.self, from: Data(contentsOf: file)) == row.history)
    }

    @Test func independentSnapshotsCanBeSavedAndPrunedInEitherOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let export = directory.appendingPathComponent("export")
        defer { try? FileManager.default.removeItem(at: directory) }
        var first = WorktreeEntry(path: "/repo/a", branch: "a")
        first.recordUserInput(.init(text: "First", at: .now))
        var second = WorktreeEntry(path: "/repo/b", branch: "b")
        second.recordUserInput(.init(text: "Second", at: .now))
        let original = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [first, second])])
        try original.save(to: directory)
        var updated = original
        updated.repos[0].worktrees[0].recordUserInput(.init(text: "Another turn", at: .now))
        try updated.save(to: export)
        try updated.save(to: directory)
        #expect(try AppState.load(from: directory) == updated)
        updated.removeWorktree(atPath: first.path)
        try updated.save(to: directory)
        let folder = directory.appendingPathComponent("worktree-history")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
        #expect(try AppState.load(from: directory).worktree(forPath: second.path)?.history == second.history)
        #expect(try AppState.load(from: export).worktree(forPath: first.path)?.history?.inputs.count == 2)
        try original.save(to: directory)
        #expect(try AppState.load(from: directory).worktree(forPath: first.path)?.history?.inputs.count == 1)
    }

    @Test func agentResponsesSurviveAcknowledgementAndPairedDeviceProjection() throws {
        var worktree = WorktreeEntry(path: "/repo/task", branch: "task")
        let response = WorktreeHistory.AgentResponse(id: "response", text: "Implementing the quiet rail on both platforms.",
                                                    at: .now, runtime: "codex")
        worktree.recordAgentResponse(response)
        worktree.recordAgentResponse(response)
        worktree.acknowledgeAttention()
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        #expect(restored.history?.responses == [response])
        let metadata = SidebarHostNavigation.metadata(for: restored, projectID: "repo", folders: [])
        let wire = try JSONDecoder().decode(SidebarWorktreeMetadata.self, from: JSONEncoder().encode(metadata))
        #expect(wire.history?.responses == [response])
    }

    @Test func humanInputPreventsMergingAcrossTheReply() {
        let date = Date(timeIntervalSince1970: 100)
        var worktree = WorktreeEntry(path: "/task", branch: "task")
        let recap = AttentionRecap(title: "Context", completed: "Before reply", next: "Review", checkpoint: "Layout")
        worktree.recordAgentStop(.init(agentName: "Codex", stoppedAt: date, recap: recap))
        worktree.recordUserInput(.init(text: "yes", at: date.addingTimeInterval(10)))
        var after = recap
        after.completed = "After reply"
        worktree.recordAgentStop(.init(agentName: "Codex", stoppedAt: date.addingTimeInterval(20), recap: after))
        #expect(worktree.brief?.history.map(\.completed) == ["Before reply", "After reply"])
        #expect(WorktreeTimeline(history: worktree.history, brief: worktree.brief).events.map(\.kind) == [.checkpoint, .user, .checkpoint])
    }

    @Test("@spec CONTEXT-13: When a provider emits a user-prompt hook, the application shall retain the actual user input once through the durable handoff, persist it independently of unread attention, and project creation and input history to paired devices before or after the first agent report.")
    func inputSurvivesReplayAcknowledgementAndProjection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handoff = AttentionFileHandoff(rootDirectory: directory)
        let date = Date(timeIntervalSince1970: 100)
        try handoff.progress(worktree: "/repo/task", agentID: "agent", runtime: .codex,
            sessionID: "session", progressedAt: date, userPrompt: "Keep the user involved.")
        var worktree = WorktreeEntry(path: "/repo/task", branch: "task", createdAt: date,
            creationOrigin: .init(date: date, source: .user))
        try handoff.consumeActivities { activity in
            if case .progress(let event) = activity, let input = event.userInput {
                worktree.recordUserInput(input)
                worktree.recordUserInput(input)
            }
        }
        worktree.acknowledgeAttention()
        #expect(worktree.history?.inputs.count == 1)
        #expect(worktree.brief == nil)
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        #expect(restored.history == worktree.history)
        let metadata = SidebarHostNavigation.metadata(for: restored, projectID: "repo", folders: [])
        let wire = try JSONDecoder().decode(SidebarWorktreeMetadata.self, from: JSONEncoder().encode(metadata))
        #expect(wire.history == restored.history)
        #expect(wire.history?.inputs.first?.text == "Keep the user involved.")
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(worktree)) as? [String: Any])
        legacy.removeValue(forKey: "history")
        let old = try JSONDecoder().decode(WorktreeEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.history?.origin?.source == .unknown)
    }
}

struct WorktreeHistoryReviewTests {
    @Test func providerHookHandoffsPreserveMixedHumanAndPeerProvenance() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handoff = AttentionFileHandoff(rootDirectory: directory)
        var worktree = WorktreeEntry(path: "/repo/task", branch: "task")
        for runtime in [TeamHookRuntime.codex, .claude] {
            let peer = "<graftty-peer-message agent=\"/parent#\(runtime.rawValue)\" id=\"42\">Review completed.</graftty-peer-message>"
            let delivered = runtime == .claude
                ? "Another Claude session sent a message:\n<cross-session-message from-name=\"Graftty bridge\">\n\(peer)\n</cross-session-message>" : peer
            // These providers deliver peer content using a user role. The hook
            // payload's prompt, not that role, supplies the delivery provenance.
            let payload: [String: Any] = ["session_id": "fixture", "hook_event_name": "UserPromptSubmit",
                "prompt": "Keep my request.\n\n\(delivered)\n\n<system-reminder>Hook context</system-reminder>"]
            try handoff.progress(worktree: worktree.path, agentID: "fixture", runtime: runtime,
                sessionID: "fixture", userPrompt: WorktreeUserPrompt.text(from: payload))
        }
        try handoff.consumeActivities { event in
            if case .progress(let progress) = event, let input = progress.userInput {
                worktree.recordUserInput(input)
                worktree.recordUserInput(input)
            }
        }
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        let events = WorktreeTimeline(history: restored.history, brief: nil).events
        #expect(events.filter { $0.kind == .user }.map(\.completed) == ["Keep my request.", "Keep my request."])
        #expect(events.filter { $0.kind == .agentMessage }.map(\.completed) == ["Review completed.", "Review completed."])
        #expect(events.contains { $0.title == "Message from /parent#codex" })
        #expect(events.contains { $0.title == "Message from /parent#claude" })
    }

    @Test("@spec CONTEXT-16: When a provider submits generated startup or Graftty context, the application shall exclude it from human involvement, retain peer messages with agent provenance and later genuine user messages, and keep suppressed event replays idempotent.")
    func generatedPromptsAreNotHumanInput() throws {
        for prompt in [WorktreeAgentLaunchCommand.bootstrapPrompt,
                       // Launch appends the agent's identity to the startup prompt.
                       WorktreeAgentLaunchCommand.bootstrapPrompt + "\n\nManaged agent claude-1, assignment A. You are the primary agent for this worktree.",
                       "<graftty-system-message>Ready</graftty-system-message>",
                       "<graftty-forge-message provider=\"github\">CI passed</graftty-forge-message>",
                       "<system-reminder>Hook context</system-reminder>", "", "  "] {
            #expect(WorktreeUserPrompt.text(from: ["prompt": prompt]) == nil)
        }
        #expect(WorktreeUserPrompt.text(from: [:]) == nil)
        let peer = "<graftty-peer-message agent=\"/parent#claude\">Task</graftty-peer-message>"
        #expect(WorktreeUserPrompt.text(from: ["prompt": peer]) == peer)
        #expect(WorktreeUserPrompt.text(from: ["prompt": "Keep <graftty-peer-message> out of my history."]) != nil)
        var worktree = WorktreeEntry(path: "/task", branch: "task")
        let task = String(repeating: "a", count: 2000) + " delegated task"
        worktree.expectLaunchPrompt(task, runtime: .codex)
        let launched = WorktreeHistory.UserInput(text: task, at: .now, runtime: "codex")
        worktree.recordUserInput(launched)
        worktree = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        worktree.recordUserInput(launched)
        #expect(worktree.history?.inputs.isEmpty == true)
        // The same words typed later by a human must remain visible.
        worktree.recordUserInput(.init(text: task, at: .now, runtime: "codex"))
        #expect(worktree.history?.inputs.count == 1)
    }

    @Test func queuedLaunchPromptSurvivesPaneTeardownAndReopen() throws {
        var row = WorktreeEntry(path: "/task", branch: "task")
        let pane = PaneSlotID()
        let session = PaneSessionID()
        let name = ZmxLauncher.sessionName(for: session)
        let task = "Review the change"
        let launch = WorktreeHistory.UserInput(text: task, at: .now.addingTimeInterval(-1), runtime: "codex")
        row.recordPaneSession(session, for: pane)
        row.expectLaunchPrompt(.init(task, runtime: "codex"), in: session)
        row.clearPaneSession(for: pane)
        row.recordPaneSession(session, for: pane)
        row = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(row))

        let human = WorktreeHistory.UserInput(text: task, at: .now.addingTimeInterval(1), runtime: "codex")
        let recordedHuman = row.recordTurnProgress(input: human, agentID: "new", sessionID: "s2",
            hookEvent: .userPromptSubmit, paneSessionName: name)
        let recordedLaunchAsHuman = row.recordTurnProgress(input: launch, agentID: "old", sessionID: "s1",
            hookEvent: .userPromptSubmit, paneSessionName: name)
        #expect(recordedHuman)
        #expect(!recordedLaunchAsHuman)
        #expect(row.history?.inputs.map(\.id) == [human.id])
    }

    @Test func failedLaunchDoesNotHideAManuallyEnteredTask() {
        var worktree = WorktreeEntry(path: "/task", branch: "task")
        worktree.expectLaunchPrompt("fix this", runtime: .codex)
        worktree.cancelExpectedLaunch()
        worktree.recordUserInput(.init(text: "fix this", at: .now, runtime: "codex"))
        #expect(worktree.history?.inputs.count == 1)
    }

    @Test func launchMatchingUsesTheFullPromptAndSurvivesRelaunch() throws {
        var worktree = WorktreeEntry(path: "/task", branch: "task")
        let prefix = String(repeating: "a", count: 2000)
        worktree.expectLaunchPrompt(prefix + " automatic", runtime: .codex)
        worktree = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        worktree.recordUserInput(.init(text: prefix + " human", at: .now, runtime: "codex"))
        #expect(worktree.history?.inputs.count == 1)
        worktree.recordUserInput(.init(text: prefix + " automatic", at: .now, runtime: "codex"))
        #expect(worktree.history?.inputs.count == 2)
    }

    @Test("@spec CONTEXT-17: When a worktree is created on another device, the application shall retain the remote source worktree name separately from the destination repository used for dispatch and shall not treat the remote source path as a local navigation target.")
    func remoteCreationKeepsItsSourceName() {
        let request = RemoteWorktreeCreation(callerWorktree: "/source/.worktrees/actual-parent", project: "destination",
            worktreeName: "child", branchName: "child", existing: false, base: nil, command: nil,
            agentRuntime: nil, agentPrompt: nil, operationID: "id")
        let origin = request.historyOrigin(at: Date(timeIntervalSince1970: 100))
        #expect(origin.source == .worktree)
        #expect(origin.worktreeName == "actual-parent")
        #expect(origin.worktreePath == nil)
    }
}
