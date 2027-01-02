import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@Suite("Attention file handoff")
struct AttentionFileHandoffTests {
    @Test("@spec AGENT-3.55: When the application reads an Attention event, report, or context snapshot, it shall accept only a bounded regular file opened beneath its private handoff directory.")
    func rejectsLinkedAndOversizedHandoffFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Review", completed: "Ready", next: "Check", emoji: "🔒")
        try handoff.publish(recap, worktree: "/repo", agentID: "agent")
        #expect(handoff.publishedReport(worktree: "/repo", agentID: "agent")?.recap == recap)

        let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let report = try #require(entries.first { $0.lastPathComponent.hasPrefix("report-") })
        let original = root.appendingPathComponent("saved-report")
        try files.moveItem(at: report, to: original)
        try files.createSymbolicLink(at: report, withDestinationURL: original)
        #expect(handoff.publishedReport(worktree: "/repo", agentID: "agent") == nil)

        let oversized = root.appendingPathComponent("recap-oversized.json")
        try Data(count: 131_073).write(to: oversized)
        let unrelatedDirectory = root.appendingPathComponent("recap-directory.json")
        try files.createDirectory(at: unrelatedDirectory, withIntermediateDirectories: false)
        #expect(try handoff.consumeActivities { _ in } == 1)
        #expect(!handoff.hasPendingEventFiles())

        try handoff.publishContext(nil, worktree: "/repo", emoji: "🔒")
        let context = handoff.contextURL(worktree: "/repo")
        let savedContext = root.appendingPathComponent("saved-context")
        try files.moveItem(at: context, to: savedContext)
        try files.createSymbolicLink(at: context, withDestinationURL: savedContext)
        #expect(throws: AttentionFileHandoffError.self) {
            try handoff.context(worktree: "/repo")
        }
    }

    @Test func completionSurvivesAcknowledgingAnOlderResponse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let response = WorktreeHistory.AgentResponse(id: "reply", text: "Done.", at: .now,
            runtime: "codex", sessionID: "session", isFinal: false)
        var history = WorktreeHistory()
        try handoff.response(response, worktree: "/task")
        let pending = try handoff.takeActivities {
            if case .response(let event) = $0 { history.record(event.response) }
        }
        var completed = response
        completed.isFinal = true
        try handoff.response(completed, worktree: "/task")
        try handoff.remove(pending)
        #expect(try handoff.consumeActivities {
            if case .response(let event) = $0 { history.record(event.response) }
        } == 1)
        history.record(response)
        history.record(.init(id: response.id, text: "Stale partial result.", at: .now, runtime: "codex"))
        #expect(history.responses.count == 1)
        #expect(history.responses.first?.isFinal == true, "A late nonfinal delivery cannot undo completion")
        #expect(history.responses == [completed], "A stale delivery cannot replace the final text or session metadata")
    }

    @Test("@spec AGENT-3.29: When a registered agent reports its recap, the CLI shall publish its brief immediately through the private file handoff before Stop runs.")
    func reportPublishesBeforeStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Quiet completion", completed: "Published", next: "Review", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "codex-1")
        #expect(try handoff.consumeActivities { _ in } == 1)
        #expect(try handoff.consumeStops { _ in } == 0)
    }

    @Test("Published report survives tool progress and duplicate completion without a second publication", arguments: [TeamHookRuntime.codex, .claude])
    func publishedReportCompletesOnce(runtime: TeamHookRuntime) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Quiet completion", completed: "Published", next: "Review", need: "Approve?", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "agent")
        var reports: [AttentionFileRecapEvent] = []
        #expect(try handoff.consumeActivities { if case .recap(let report) = $0 { reports.append(report) } } == 1)
        try handoff.progress(worktree: "/repo", agentID: "agent", runtime: runtime, sessionID: "s")
        for _ in 0..<2 {
            #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: runtime,
                sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "turn") == .queued)
        }
        var stops: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { stops.append($0) } == 1)
        #expect(stops.first?.recap == recap)
        #expect(stops.first?.recapReportedAt == reports.first?.reportedAt)
        // Completion markers preserve duplicate handling after the report receipt is consumed.
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: runtime,
            sessionID: "s", paneSessionName: nil, stopHookActive: true, turnID: "turn") == .queued)
        #expect(try handoff.consumeStops { _ in } == 0)
    }

    @Test("A missing-report correction can report and complete using the original provider turn ID")
    func correctiveReportIsNotMistakenForDuplicateStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        for _ in 0..<2 {
            #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
                sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "turn") == .requestRecap)
        }
        #expect(try handoff.consumeStops { _ in } == 0)
        let recap = AttentionRecap(title: "Correction", completed: "Reported", next: "Review", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "agent")
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: true, turnID: "turn") == .queued)
        var stops: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { stops.append($0) } == 1)
        #expect(stops.first?.recap == recap)
    }

    @Test("A distinct native peer turn cannot reuse the previous turn's report without UserPromptSubmit")
    func peerTurnDoesNotReuseCompletedReport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.publish(AttentionRecap(title: "First", completed: "Done", next: "Review", emoji: "🔇"), worktree: "/repo", agentID: "agent")
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "first") == .queued)
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "second") == .requestRecap)
    }

    @Test("A resumed turn's Stop after a background subagent wait is not fenced as a duplicate when no turn ID is available")
    func subagentWaitDoesNotFenceTheResumedStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        for subagentsRunning in [true, false] {
            #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .claude, sessionID: "s",
                paneSessionName: nil, stopHookActive: true, subagentsRunning: subagentsRunning) == .queued)
        }
        var stops: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { stops.append($0) } == 2, "The final Stop is what ends Running")
        #expect(stops.compactMap(\.subagentsRunning) == [true])

        try handoff.acknowledgeSocketStop(worktree: "/repo", agentID: "agent", sessionID: "s", turnID: nil,
                                          reportedAt: nil, subagentsRunning: true)
        _ = try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .claude, sessionID: "s",
                             paneSessionName: nil, stopHookActive: true)
        #expect(try handoff.consumeStops { _ in } == 1, "A socket-recorded wait does not fence the final file Stop")
    }

    @Test("A Stop that leaves a teammate or workflow running does not fence the one that clears its prompt")
    func agentsInFlightDoNotFenceTheFinalStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        for agentsInFlight in [true, false] {
            _ = try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .claude, sessionID: "s",
                paneSessionName: nil, stopHookActive: true, agentsInFlight: agentsInFlight)
        }
        var stops: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { stops.append($0) } == 2)
        #expect(stops.compactMap(\.agentsInFlight) == [true, false])
    }

    @Test func lastSubagentEndingWhileTeammateRemainsChangesLiveness() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        for busy in [true, false, false] {
            _ = try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .claude,
                sessionID: "s", paneSessionName: nil, stopHookActive: true,
                subagentsRunning: busy, agentsInFlight: true)
        }
        var states: [Bool] = []
        try handoff.consumeStops { states.append($0.subagentsRunning == true) }
        #expect(states == [true, false])
    }

    @Test("Socket completion retires only its report and fences duplicate file Stops")
    func socketCompletionAcknowledgesMatchingReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Report", completed: "Done", next: "Review", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "agent")
        let report = try #require(handoff.publishedReport(worktree: "/repo", agentID: "agent"))
        try handoff.acknowledgeSocketStop(worktree: "/repo", agentID: "agent", sessionID: "s", turnID: "first", reportedAt: report.reportedAt)
        #expect(handoff.publishedReport(worktree: "/repo", agentID: "agent") == nil)
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "first") == .queued)
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "second") == .requestRecap)
        try handoff.publish(recap, worktree: "/repo", agentID: "agent")
        let newer = try #require(handoff.publishedReport(worktree: "/repo", agentID: "agent"))
        try handoff.acknowledgeSocketStop(worktree: "/repo", agentID: "agent", sessionID: "s", turnID: "first", reportedAt: report.reportedAt)
        #expect(handoff.publishedReport(worktree: "/repo", agentID: "agent") == newer)
    }

    @Test("A marker-write failure does not retry an already queued completion through another transport")
    func committedStopSurvivesMarkerFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        _ = try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: true, turnID: "first")
        _ = try handoff.consumeStops { _ in }
        let marker = try #require(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("turn-") })
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let recap = AttentionRecap(title: "Report", completed: "Done", next: "Review", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "agent")
        #expect(try handoff.stop(worktree: "/repo", agentID: "agent", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "second") == .queued)
        #expect(try handoff.consumeStops { _ in } == 1)
    }

    @Test("@spec REMOTE-23.9: When a host consumes Attention events, the application shall retain events for worktrees owned by another host.")
    func retainsOtherHostsEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        for index in 0..<105 {
            try handoff.progress(worktree: "/other", agentID: "codex-\(index)", runtime: .codex, sessionID: nil)
        }
        try handoff.progress(worktree: "/mine", agentID: "codex-mine", runtime: .codex, sessionID: nil)
        #expect(try handoff.consumeActivities(acceptingWorktree: { $0 == "/mine" }) { _ in } == 1)
        #expect(try handoff.consumeActivities { _ in } == 100)
        #expect(try handoff.consumeActivities { _ in } == 5)
    }

    @Test("@spec REMOTE-23.10: If an Attention event handler cannot persist its result, then the application shall retain the event for retry.")
    func failedHandlerRetainsEvent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.progress(worktree: "/mine", agentID: "codex-mine", runtime: .codex, sessionID: nil)
        #expect(throws: CocoaError.self) {
            try handoff.consumeActivities { _ in throw CocoaError(.fileWriteNoPermission) }
        }
        #expect(try handoff.consumeActivities { _ in } == 1)
    }

    @Test(arguments: [
        (POSIXErrorCode.EMFILE, false), (.ENFILE, false), (.ENOMEM, false), (.EINTR, false), (.EAGAIN, false),
        (.ENOENT, false), (.EACCES, false), (.ENXIO, true), (.EOPNOTSUPP, true), (.EIO, true),
    ])
    func onlyALastingReadErrorNeedsRepair(code: POSIXErrorCode, needsRepair: Bool) {
        #expect(AttentionFileHandoff.needsRepair(POSIXError(code)) == needsRepair)
    }

    /// The CLI deletes its queued prompt as soon as the socket confirms it.
    @Test func anEventFileItsWriterAlreadyDeletedIsHandled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let request = TeamHookRequest(callerWorktree: "/mine", runtime: .claude, event: .permissionRequest,
                                      sessionID: "session", paneSessionName: nil, attentionReason: .permission)
        let confirmed = try handoff.prompt(request)
        let taken = try handoff.takeActivities { _ in }
        try FileManager.default.removeItem(at: confirmed)
        #expect(throws: Never.self) { try handoff.remove(taken) }

        let start = Date()
        let first = try handoff.prompt(request, at: start)
        try handoff.prompt(request, at: start.addingTimeInterval(1))
        #expect(try handoff.consumeActivities { _ in try? FileManager.default.removeItem(at: first) } == 2)
    }

    @Test func removeReportsAnEventFileItCannotDeleteAndStillDeletesTheRest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.progress(worktree: "/mine", agentID: "codex-mine", runtime: .codex, sessionID: nil)
        let handled = try handoff.takeActivities { _ in }
        // A path below a regular file cannot be removed, even by root.
        let undeletable = try #require(handled.first).appendingPathComponent("child.json")

        #expect(throws: (any Error).self, "an undeletable event would be replayed every scan with no log") {
            try handoff.remove([undeletable] + handled)
        }
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    @Test("@spec AGENT-3.23: When a staged recap lacks an emoji, the Stop hook shall preserve the legacy recap without requesting a correction turn.")
    func legacyRecapStopsQuietly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let legacy = AttentionRecap(title: "Push notifications", completed: "Wired the client.", next: "Test delivery.")
        try handoff.stage(legacy, worktree: "/repo/one", agentID: "codex-1")
        #expect(try handoff.stop(worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
            sessionID: "one", paneSessionName: nil, stopHookActive: false) == .queued)
        var events: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { events.append($0) } == 1)
        #expect(events.first?.recap == legacy)
    }

    @Test("@spec AGENT-3.21: When an agent resumes in a sandbox after a stopped turn, the application shall consume its durable progress event and clear only an older stopped card from that session.")
    func resumedAgentProgressFollowsStopInTimestampOrder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let first = Date(timeIntervalSince1970: 100)
        let second = Date(timeIntervalSince1970: 200)

        try handoff.progress(worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
                             sessionID: "thread-1", progressedAt: second)
        _ = try handoff.stop(worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
                             sessionID: "thread-1", paneSessionName: nil,
                             stopHookActive: true, stoppedAt: first)

        var events: [AttentionFileActivityEvent] = []
        #expect(try handoff.consumeActivities { events.append($0) } == 2)
        guard events.count == 2 else {
            Issue.record("expected stop and progress events")
            return
        }
        guard case .stop = events[0], case .progress = events[1] else {
            Issue.record("stop must be applied before later progress")
            return
        }
    }

    @Test("@spec AGENT-3.19: When a tracked agent has no Graftty wrapper identity, its recap shall publish immediately under its native identity, and its matching Stop hook shall create completion attention once.")
    func nativeAgentPublishesBeforeStop() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-unmanaged-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Copy wrapped prose", completed: "Fixed mid-line copy.",
                                   next: "Verify in the installed app.", emoji: "📋")

        try handoff.publish(recap, worktree: "/repo/copy-new-lines", agentID: "codex-session")
        var events: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { events.append($0) } == 0)
        #expect(try handoff.consumeActivities { _ in } == 1)
        #expect(try handoff.stop(worktree: "/repo/copy-new-lines",
                                 agentID: "codex-session", runtime: .codex,
                                 sessionID: "thread-1", paneSessionName: nil,
                                 stopHookActive: false, turnID: "turn-1") == .queued)
        #expect(try handoff.consumeStops { events.append($0) } == 1)
        #expect(events.first?.recap == recap)
    }

    @Test("@spec AGENT-3.13: When a sandboxed agent reports a recap and then stops, the application shall consume one durable stopped-turn file containing that recap without requiring control-socket access.")
    func stagedRecapBecomesOneStoppedTurn() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Posting eval", context: "Testing a smaller extraction model.",
                                   completed: "Ran the holdout.", next: "Review the results.",
                                   emoji: "🧪", emojiAlternatives: ["🔬", "📊"])

        try handoff.stage(recap, worktree: "/repo/one", agentID: "codex-1")
        #expect(try handoff.stop(
            worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
            sessionID: "thread-1", paneSessionName: "pane-1", stopHookActive: false
        ) == .queued)

        var events: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { events.append($0) } == 1)
        #expect(events.count == 1)
        #expect(events.first?.recap == recap)
        #expect(events.first?.worktree == "/repo/one")
        #expect(events.first?.agentID == "codex-1")
        #expect(events.first?.paneSessionName == "pane-1")
        #expect(try handoff.consumeStops { events.append($0) } == 0)
    }

    @Test("@spec AGENT-3.14: When a sandboxed agent stops without a required recap, the Stop hook shall request a recap as a fallback and allow completion if that correction turn also fails.")
    func missingRecapRequestsOneFallback() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)

        #expect(try handoff.stop(
            worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
            sessionID: nil, paneSessionName: nil, stopHookActive: false
        ) == .requestRecap)

        #expect(try handoff.consumeStops { _ in } == 0)
        #expect(try handoff.stop(
            worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
            sessionID: nil, paneSessionName: nil, stopHookActive: true
        ) == .queued)

        var events: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { events.append($0) } == 1)
        #expect(events.first?.recap == nil)
    }

    @Test("@spec AGENT-3.27: When a new user turn starts, the application shall discard that agent's report and completion receipts so a later Stop cannot reuse an earlier turn's report.")
    func newTurnDiscardsUnconsumedReport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Old turn", completed: "Old progress", next: "Review", emoji: "🧪")
        try handoff.publish(recap, worktree: "/repo", agentID: "codex-1")
        try handoff.progress(worktree: "/repo", agentID: "codex-1", runtime: .codex,
            sessionID: "thread", startsTurn: true)
        #expect(try handoff.stop(worktree: "/repo", agentID: "codex-1", runtime: .codex,
            sessionID: "thread", paneSessionName: nil, stopHookActive: false, turnID: "new") == .requestRecap)
        #expect(try handoff.stop(worktree: "/repo", agentID: "codex-1", runtime: .codex,
            sessionID: "thread", paneSessionName: nil, stopHookActive: true, turnID: "new") == .queued)
        var events: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { events.append($0) } == 1)
        #expect(events.first?.recap == nil)
    }

    @Test("@spec AGENT-3.15: When stopped-turn files exist before or arrive after the Attention watcher starts, the application shall process both through directory events with a periodic scan as backup.")
    func observerReplaysAndDetectsNewStops() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-observer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let observed = DispatchSemaphore(value: 0)
        let observer = AttentionFileHandoffObserver(handoff: handoff)
        defer { observer.stop() }

        _ = try handoff.stop(worktree: "/repo/one", agentID: nil, runtime: .codex,
                             sessionID: nil, paneSessionName: nil, stopHookActive: false)
        try observer.start {
            _ = try? handoff.consumeStops { _ in observed.signal() }
        }
        #expect(observed.wait(timeout: .now() + 5) == .success)

        _ = try handoff.stop(worktree: "/repo/two", agentID: nil, runtime: .claude,
                             sessionID: nil, paneSessionName: nil, stopHookActive: false)
        #expect(observed.wait(timeout: .now() + 5) == .success)
    }

    @Test func observerDoesNotSelfTriggerOnContextPublishOrEventRemoval() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-no-self-trigger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let triggers = Counter()
        let observer = AttentionFileHandoffObserver(handoff: handoff, debounceDelay: .milliseconds(30))
        defer { observer.stop() }

        // Drain on the observer's queue. While an event is still pending, a
        // late directory change may rightly report it again.
        try observer.start {
            triggers.increment()
            if let files = try? handoff.takeActivities({ _ in }) { try? handoff.remove(files) }
        }
        // Initial start() check runs once (or zero if no files exist); record baseline.
        try await Task.sleep(for: .milliseconds(80))
        let baseline = triggers.value

        // Publishing context snapshots lives outside the watched event directory.
        try handoff.publishContext(nil, worktree: "/repo/one", emoji: "🔧")
        try handoff.publishContext(.init(recap: .init(title: "T", completed: "C", next: "N"), at: Date()),
                                   worktree: "/repo/one", emoji: "🔧")
        try await Task.sleep(for: .milliseconds(120))
        #expect(triggers.value == baseline, "publishContext should not wake the event directory watcher")

        // Writing an incoming event triggers the observer once, and removing it does not self-trigger a second drain.
        try handoff.progress(worktree: "/repo/one", agentID: "codex-1", runtime: .codex, sessionID: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        while triggers.value == baseline, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(!handoff.hasPendingEventFiles())
        #expect(triggers.value == baseline + 1, "handoff.remove should not self-trigger another callback when no events remain")
    }

    @Test("Duplicate Claude Stop handlers share the current user turn receipt")
    func duplicateStopsWithoutProviderTurnID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let transcript = root.appendingPathComponent("claude-transcript.jsonl")
        try handoff.progress(worktree: "/repo", agentID: "claude-1", runtime: .claude,
            sessionID: "session", startsTurn: true)
        for turn in 0..<2 {
            try Data(String(repeating: "reply\n", count: turn + 1).utf8).write(to: transcript)
            for _ in 0..<2 {
                _ = try handoff.stop(worktree: "/repo", agentID: "claude-1", runtime: .claude,
                    sessionID: "session", paneSessionName: nil, stopHookActive: true,
                    turnID: AgentStopHookFilter.turnID(stdinJSON: ["transcript_path": transcript.path]))
            }
            #expect(try handoff.consumeStops { _ in } == 1)
        }
    }

    @Test("Concurrent duplicate Stop hooks consume a report exactly once")
    func concurrentStopHooksAreSerialized() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.stage(AttentionRecap(title: "Recap", completed: "Done", next: "Review", emoji: "🧪"),
            worktree: "/repo", agentID: "codex-1")
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            do {
                _ = try handoff.stop(worktree: "/repo", agentID: "codex-1", runtime: .codex,
                    sessionID: "session", paneSessionName: nil, stopHookActive: false, turnID: "same-turn")
            } catch { Issue.record(error) }
        }
        #expect(try handoff.consumeStops { _ in } == 1)
    }

    @Test("@spec AGENT-3.16: When duplicate Stop hooks run for the same provider turn, the application shall queue one stopped card and shall not request another recap after the first hook consumes it.")
    func duplicateStopForTurnDoesNotRequestAgain() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-duplicate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let recap = AttentionRecap(title: "Posting eval", completed: "Ran holdout.", next: "Review results.", emoji: "🧪")
        try handoff.stage(recap, worktree: "/repo/one", agentID: "codex-1")

        for _ in 0..<2 {
            #expect(try handoff.stop(
                worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
                sessionID: "session-1", paneSessionName: nil,
                stopHookActive: false, turnID: "turn-1"
            ) == .queued)
        }
        #expect(try handoff.consumeStops { _ in } == 1)

        try handoff.stage(recap, worktree: "/repo/one", agentID: "codex-1")
        #expect(try handoff.stop(
            worktree: "/repo/one", agentID: "codex-1", runtime: .codex,
            sessionID: "session-1", paneSessionName: nil,
            stopHookActive: false, turnID: "turn-2"
        ) == .queued)
        #expect(try handoff.consumeStops { _ in } == 1)
    }

    @Test("@spec AGENT-3.38: When an agent reports a recap carrying a valid drawing of up to 16384 bytes, the application shall deliver that recap and its stopped turn through the file handoff.")
    func largestDrawingSurvivesHandoff() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-attention-drawing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let element = "<path d='M8 8h48' stroke='ink'/>"
        let open = "<svg viewBox='0 0 64 64'>", close = "</svg>"
        let padding = WorktreeDrawingSVG.maxBytes - (open + element + close).utf8.count
        let icon = open + element + String(repeating: " ", count: padding) + close
        #expect(icon.utf8.count == WorktreeDrawingSVG.maxBytes)
        #expect(try WorktreeDrawingSVG.validate(icon) == icon)
        var recap = AttentionRecap(title: "Parser cache", context: "Parsing dominates cold starts.",
                                   completed: "Cached parsed pages.", next: "Measure the warm path.", emoji: "🗃️")
        recap.icon = icon

        try handoff.publish(recap, worktree: "/repo/one", agentID: "codex-1")
        var published: [AttentionRecap] = []
        #expect(try handoff.consumeActivities { if case .recap(let event) = $0 { published.append(event.recap) } } == 1)
        #expect(published.first?.icon == icon)

        try handoff.stage(recap, worktree: "/repo/two", agentID: "codex-2")
        #expect(try handoff.stop(worktree: "/repo/two", agentID: "codex-2", runtime: .codex,
                                 sessionID: "thread-2", paneSessionName: nil, stopHookActive: false) == .queued)
        var stops: [AttentionFileStopEvent] = []
        #expect(try handoff.consumeStops { stops.append($0) } == 1)
        #expect(stops.first?.recap?.icon == icon)
    }
}
