import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct AttentionExplainDeliveryTests {
    @Test("@spec AGENT-3.40: When a client asks a host to explain a stopped agent's question, the host shall type the catch-up prompt into that agent's pane and submit it, and shall refuse a pane it cannot find or one waiting at its harness's own prompt.")
    func typesTheCatchUpPromptIntoTheAskingPane() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let first = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        let second = PaneSlotID()
        var worktree = platform.state.repos[0].worktrees[0]
        worktree.splitTree = worktree.splitTree.inserting(second, at: first, direction: .horizontal)
        worktree.ensurePaneSession(for: second)
        platform.state.repos[0].worktrees[0] = worktree
        let session = ZmxLauncher.sessionName(for: try #require(worktree.paneSessions[second]))

        let response = await AttentionExplainDelivery.deliver(worktreeID: "/repo", paneID: session, platform: platform)
        #expect(response == .ok)
        #expect(platform.platformRequests == [.sendPane(path: "/repo", index: 2, text: AttentionExplainPrompt.text, pressEnter: true)])

        let missing = await AttentionExplainDelivery.deliver(worktreeID: "/repo", paneID: "gone", platform: platform)
        guard case .error = missing else { Issue.record("expected an error, got \(missing)"); return }
        #expect(platform.platformRequests.count == 1)

        // A stale card must not type into a permission or question prompt: Enter would answer it.
        platform.state.repos[0].worktrees[0].paneAttention[second] = Attention(
            text: "Claude needs your permission", timestamp: Date(), source: .agentStop)
        let prompting = await AttentionExplainDelivery.deliver(worktreeID: "/repo", paneID: session, platform: platform)
        guard case .error = prompting else { Issue.record("expected an error, got \(prompting)"); return }
        #expect(platform.platformRequests.count == 1)
    }

    @Test func readsTheProvidersPromptsBeforeTyping() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].unseenAgentStop = SidebarAgentStop(
            agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 500),
            recap: AttentionRecap(title: "Release", completed: "Found it.", next: "Decide.", need: "Hold or ship?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "codex:session:main")
        let occurrence = try #require(platform.state.repos[0].worktrees[0].unseenAgentStop?.occurrence)
        func deliveries() async -> [WorktreeManagementResponse] {
            [await AttentionExplainDelivery.deliver(worktreeID: "/repo", paneID: platform.paneSession, platform: platform),
             await AttentionAnswerDelivery.deliver(worktreeID: "/repo", paneID: platform.paneSession,
                                                   occurrence: occurrence, text: "Hold", platform: platform)]
        }

        platform.onRefreshPrompts = { $0 != platform.paneSession }
        for response in await deliveries() {
            guard case .error(let code, _, _, _) = response else { Issue.record("expected a refusal"); continue }
            #expect(code == "agent-prompting")
        }

        platform.onRefreshPrompts = { pane in
            platform.state.repos[0].worktrees[0].paneAttention[slot] = Attention(
                text: "Codex needs your permission", timestamp: Date(), source: .agentStop)
            return true
        }
        for response in await deliveries() {
            guard case .error(let code, _, _, _) = response else { Issue.record("expected a refusal"); continue }
            #expect(code == "agent-prompting")
        }
        #expect(platform.platformRequests.isEmpty)
    }

    @Test func readsTheProviderAfterTheWaitingEvents() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var asks = false
        platform.onDrainAttentionHandoff = { asks = true }
        platform.onRefreshPrompts = { _ in
            if asks {
                platform.state.repos[0].worktrees[0].paneAttention[slot] = Attention(
                    text: "Codex needs your permission", timestamp: Date(), source: .agentStop)
            }
            return true
        }

        let response = await AttentionExplainDelivery.deliver(
            worktreeID: "/repo", paneID: platform.paneSession, platform: platform)

        guard case .error("agent-prompting", _, _, _) = response else { Issue.record("expected a refusal, got \(response)"); return }
        #expect(platform.platformRequests.isEmpty)
    }

    @Test("@spec AGENT-3.50: When a client answers a stopped agent's question, the host shall type the answer as one line without control characters into that agent's pane and submit it, and shall refuse when the question has changed or cleared, the answer is empty, the pane is gone or belongs to another agent or shell, or the pane is waiting at its harness's own prompt.")
    func typesTheAnswerIntoTheAskingPane() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        func makeStop(at seconds: TimeInterval) -> SidebarAgentStop {
            SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: seconds),
                recap: AttentionRecap(title: "Release", completed: "Found it.", next: "Decide.", need: "Hold or ship?"),
                paneSlotID: slot.id.uuidString, providerSessionKey: "agent")
        }
        var stop = makeStop(at: 500)
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop
        func answer(_ text: String, occurrence: SidebarAttentionOccurrence? = nil, pane: String? = nil) async -> WorktreeManagementResponse {
            await AttentionAnswerDelivery.deliver(worktreeID: "/repo", paneID: pane ?? session,
                occurrence: occurrence ?? stop.occurrence, text: text, platform: platform)
        }

        #expect(await answer("Hold") == .ok)
        // A second answer for the same occurrence is refused before progress clears.
        #expect(await answer("Ship instead") == .error(code: "already-answered",
            message: "An answer was already submitted. Refresh the inbox.", forceAllowed: false, shortStatus: nil))
        stop = makeStop(at: 501)
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop
        #expect(await answer("Hold,\nthen ship\r\n") == .ok)
        // Tab, Escape and Ctrl-C would act on the agent's input rather than read as text.
        stop = makeStop(at: 502)
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop
        #expect(await answer("Hold\tthen\u{1B}ship\u{03} 👨‍👩‍👧") == .ok)
        #expect(platform.platformRequests == [
            .sendPane(path: "/repo", index: 1, text: "\u{1B}[200~Hold\u{1B}[201~", pressEnter: true),
            .sendPane(path: "/repo", index: 1, text: "\u{1B}[200~Hold, then ship\u{1B}[201~", pressEnter: true),
            .sendPane(path: "/repo", index: 1, text: "\u{1B}[200~Hold then ship 👨‍👩‍👧\u{1B}[201~", pressEnter: true),
        ])
        // Fresh unanswered occurrence for the remaining refusal assertions.
        stop = makeStop(at: 503)
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop

        // Another pane in the worktree may be a shell: the answer goes only to the agent that asked.
        let shell = PaneSlotID()
        platform.state.repos[0].worktrees[0].splitTree = platform.state.repos[0].worktrees[0].splitTree
            .inserting(shell, at: slot, direction: .horizontal)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: shell)
        let shellSession = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[shell]))
        guard case .error = await answer("rm -rf build", pane: shellSession) else {
            Issue.record("expected a refusal for a pane other than the asking agent's"); return
        }
        #expect(platform.platformRequests.count == 3)

        var stale = stop.occurrence
        stale.text = "An earlier question?"
        let changed = await answer("Hold", occurrence: stale)
        #expect(changed == .error(code: "occurrence-changed", message: "This request has changed or already cleared.",
                                  forceAllowed: false, shortStatus: nil))
        guard case .error = await answer("  \n "), case .error = await answer("Hold", pane: "gone") else {
            Issue.record("expected errors for an empty answer and a missing pane"); return
        }
        platform.state.repos[0].worktrees[0].paneAttention[slot] = Attention(
            text: "Claude needs your permission", timestamp: Date(), source: .agentStop)
        guard case .error = await answer("Hold") else { Issue.record("expected a harness-prompt refusal"); return }
        platform.state.repos[0].worktrees[0].paneAttention[slot] = nil
        platform.state.repos[0].worktrees[0].unseenAgentStop = nil
        #expect(await answer("Hold") == changed, "A cleared question refuses as a changed one")
        #expect(platform.platformRequests.count == 3)
    }

    @Test("@spec AGENT-3.58: When Needs Attention submits an answer or explanation request to a stopped Claude or Codex pane through the terminal, the host shall send the text as bracketed paste followed by one Return.", arguments: [TeamHookRuntime.claude, .codex])
    func attentionPaste(runtime: TeamHookRuntime) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let stop = SidebarAgentStop(agentName: runtime.displayName, stoppedAt: Date(),
            recap: AttentionRecap(title: "Release", completed: "Ready.", next: "Decide.", need: "Ship?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "\(runtime.rawValue):session:fixture")
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop

        #expect(await AttentionExplainDelivery.deliver(worktreeID: "/repo", paneID: session, platform: platform) == .ok)
        #expect(await AttentionAnswerDelivery.deliver(worktreeID: "/repo", paneID: session,
            occurrence: stop.occurrence, text: "Ship\nnow\u{1B}[201~", platform: platform) == .ok)
        #expect(platform.platformRequests == [
            .sendPane(path: "/repo", index: 1, text: "\u{1B}[200~\(AttentionExplainPrompt.text)\u{1B}[201~", pressEnter: true),
            .sendPane(path: "/repo", index: 1, text: "\u{1B}[200~Ship now [201~\u{1B}[201~", pressEnter: true),
        ])
    }

    /// Claude marks one paste over 800 UTF-16 units as pasted content, which would put
    /// `<pasted_content>` lines around a peer envelope and record them as the user's words.
    @Test("@spec AGENT-3.59: When Needs Attention submits text longer than 500 UTF-16 units or with more than two line breaks to a stopped Claude pane, the host shall split it between characters into consecutive bracketed pastes of at most 500 units and two line breaks each before the one Return, so that Claude does not mark the answer as pasted content.")
    func longClaudeAnswerStaysBelowThePastedContentLimit() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let answer = String(repeating: "Ship it 👨‍👩‍👧 ", count: 120) + "now"
        func pastes(for runtime: TeamHookRuntime, sender: String?) async throws -> [String] {
            let stop = SidebarAgentStop(agentName: runtime.displayName, stoppedAt: Date(),
                recap: AttentionRecap(title: "Release", completed: "Ready.", next: "Decide.", need: "Ship?"),
                paneSlotID: slot.id.uuidString, providerSessionKey: "\(runtime.rawValue):session:fixture")
            platform.state.repos[0].worktrees[0].unseenAgentStop = stop
            #expect(await AttentionAnswerDelivery.deliver(worktreeID: "/repo", paneID: session,
                occurrence: stop.occurrence, text: answer, sender: sender, platform: platform) == .ok)
            guard case let .sendPane(_, _, typed, true)? = platform.platformRequests.last else { return [] }
            #expect(typed.hasPrefix("\u{1B}[200~") && typed.hasSuffix("\u{1B}[201~"))
            return typed.dropFirst(6).dropLast(6).components(separatedBy: "\u{1B}[201~\u{1B}[200~")
        }

        for sender in [nil, "/repo/main#codex-1"] {
            let sent = try await pastes(for: .claude, sender: sender)
            #expect(sent.count > 1)
            #expect(sent.allSatisfy { !$0.isEmpty && $0.utf16.count <= 500 })
            #expect(sent.joined() == AttentionAnswerDelivery.formatAnswer(answer, sender: sender))
            #expect(sent.reduce(0) { $0 + $1.count } == sent.joined().count, "No character is split between pastes")
        }
        #expect(try await pastes(for: .codex, sender: nil) == [answer], "Codex expands a long paste verbatim")
    }

    /// Claude looks for an image when a paste, or a path inside it, ends in an image extension,
    /// and ignores the Return that arrives meanwhile.
    @Test("@spec AGENT-3.60: When text that Needs Attention submits to a stopped Claude pane contains a PNG, JPEG, GIF or WebP file extension, the host shall start a new bracketed paste before the extension's last letter, so that Claude submits the file name as text instead of looking for an image.", arguments: [
        ("Keep logo.png", ["Keep logo.pn", "g"]),
        ("LOGO.PNG", ["LOGO.PN", "G"]),
        ("hero.jpg or icon.jpeg", ["hero.jp", "g or icon.jpe", "g"]),
        ("/tmp/a.gif /tmp/b.webp", ["/tmp/a.gi", "f /tmp/b.web", "p"]),
        ("logo.svg, not a png", ["logo.svg, not a png"]),
    ])
    func claudeImageNameStaysText(answer: String, pastes: [String]) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(),
            recap: AttentionRecap(title: "Logo", completed: "Ready.", next: "Decide.", need: "Which file?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "claude:session:fixture")
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop
        #expect(await AttentionAnswerDelivery.deliver(worktreeID: "/repo", paneID: session,
            occurrence: stop.occurrence, text: answer, platform: platform) == .ok)
        #expect(platform.platformRequests == [
            .sendPane(path: "/repo", index: 1, text: pastes.map { "\u{1B}[200~\($0)\u{1B}[201~" }.joined(), pressEnter: true),
        ])
    }

    /// An agent outside any Graftty pane stops with no recorded pane; the worktree's
    /// only pane may then be a shell, which would run the answer as a command.
    @Test func answerRefusesWhenTheAskingPaneIsUnknown() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let shell = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 500),
            recap: AttentionRecap(title: "Release", completed: "Found it.", next: "Decide.", need: "Hold or ship?"),
            paneSlotID: nil, providerSessionKey: "agent")
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop
        let response = await AttentionAnswerDelivery.deliver(worktreeID: "/repo", paneID: shell,
            occurrence: stop.occurrence, text: "rm -rf build", platform: platform)
        guard case .error = response else { Issue.record("expected a refusal, got \(response)"); return }
        #expect(platform.platformRequests.isEmpty)
    }

    @Test func answerRequestRoundTripsOnTheWire() throws {
        let occurrence = SidebarAttentionOccurrence(timestamp: Date(timeIntervalSinceReferenceDate: 7), text: "Q?", source: .agentStop)
        let request = WorktreeManagementRequest.answerRequest(worktreeID: "/repo", paneID: "pane-1", occurrence: occurrence, text: "Hold")
        let data = try JSONEncoder().encode(request)
        #expect(String(decoding: data, as: UTF8.self).contains("\"answer_request\""))
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
    }

    @Test func requestRoundTripsOnTheWire() throws {
        let request = WorktreeManagementRequest.explainRequest(worktreeID: "/repo", paneID: "pane-1")
        let data = try JSONEncoder().encode(request)
        #expect(String(decoding: data, as: UTF8.self).contains("\"explain_request\""))
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
    }

    @Test func agentSenderWrapsSingleLineXMLEscapedAndTruncatesBeforeWrap() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 500),
            recap: AttentionRecap(title: "Release", completed: "Found it.", next: "Decide.", need: "Hold or ship?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "agent")
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop

        let response = await AttentionAnswerDelivery.deliver(
            worktreeID: "/repo", paneID: session, occurrence: stop.occurrence,
            text: "Use </graftty-peer-message>\n& \"quoted\" <tag>",
            sender: "/repo/R&D\"main\"#codex-1",
            platform: platform
        )
        #expect(response == .ok)
        guard case let .sendPane(_, _, typed, true)? = platform.platformRequests.first else {
            Issue.record("expected sendPane")
            return
        }
        // Claude consumes the paste framing, so only the envelope reaches its prompt.
        #expect(typed.hasPrefix("\u{1B}[200~") && typed.hasSuffix("\u{1B}[201~"))
        let sent = String(typed.dropFirst(6).dropLast(6))
        #expect(!sent.contains("\n"))
        #expect(sent.hasPrefix("<graftty-peer-message agent=\"/repo/R&amp;D&quot;main&quot;#codex-1\" graftty-history-encoding=\"xml-v1\">"))
        #expect(sent.hasSuffix("</graftty-peer-message>"))
        let recorded = WorktreeHistory.UserInput(text: sent, at: Date(timeIntervalSinceReferenceDate: 501))
        #expect(recorded.source == .agent("/repo/R&D\"main\"#codex-1"))
        #expect(!recorded.isFromUser)
        #expect(recorded.text == "Use </graftty-peer-message> & \"quoted\" <tag>")

        // Oversized answer with XML-escaped characters truncates before wrapping so closing tag is never clipped.
        let oversized = String(repeating: "<&\">", count: 800)
        let formatted = try #require(AttentionAnswerDelivery.formatAnswer(oversized, sender: "/repo/main#codex-1"))
        #expect(formatted.count <= AttentionAnswerDelivery.maxLength)
        #expect(formatted.hasSuffix("</graftty-peer-message>"))
        #expect(!formatted.contains("\n"))
        let recordedLong = WorktreeHistory.UserInput(text: formatted, at: Date(timeIntervalSinceReferenceDate: 502))
        #expect(recordedLong.source == .agent("/repo/main#codex-1"))
        #expect(!recordedLong.isFromUser)

        // Human click (sender == nil) stays plain text and records .user.
        let human = try #require(AttentionAnswerDelivery.formatAnswer("Ship now", sender: nil))
        #expect(human == "Ship now")
        #expect(WorktreeHistory.UserInput(text: human, at: Date(timeIntervalSinceReferenceDate: 503)).isFromUser)

        // Even if a human had an unsent draft in the PTY composer when PTY fallback ran,
        // the encoded agent answer still parses as `.agent` and never as `.user` (CONTEXT-115).
        let mergedWithDraft = "unsent human draft " + sent
        let parts = WorktreePromptContent.parts(in: mergedWithDraft)
        #expect(parts.count == 2)
        #expect(parts[0].source == .user)
        #expect(parts[1].source == .agent("/repo/R&D\"main\"#codex-1"))
        #expect(parts[1].text == "Use </graftty-peer-message> & \"quoted\" <tag>")
    }

    @Test func concurrentAnswersAreDeduplicatedAtDestination() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 600),
            recap: AttentionRecap(title: "Deploy", completed: "Ready", next: "Ship", need: "Deploy?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "codex-1")
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop

        var resumeFirst: CheckedContinuation<Void, Never>?
        var enteredFirst = false
        platform.beforePlatformRequest = { _ in
            if !enteredFirst {
                enteredFirst = true
                await withCheckedContinuation { continuation in
                    resumeFirst = continuation
                }
            }
        }

        let first = Task { @MainActor in
            await AttentionAnswerDelivery.deliver(
                worktreeID: "/repo", paneID: session, occurrence: stop.occurrence,
                text: "Deploy", sender: "/repo/main#codex-1", platform: platform
            )
        }
        while !enteredFirst { await Task.yield() }

        let second = await AttentionAnswerDelivery.deliver(
            worktreeID: "/repo", paneID: session, occurrence: stop.occurrence,
            text: "Hold", sender: "/repo/main#codex-2", platform: platform
        )
        #expect(second == .error(
            code: "already-answered",
            message: "An answer was already submitted. Refresh the inbox.",
            forceAllowed: false,
            shortStatus: nil
        ))

        resumeFirst?.resume()
        #expect(await first.value == .ok)
        #expect(platform.platformRequests.count == 1)
    }

    @Test func attributedAnswersPreferIsolatedNativeChannelWithoutTouchingPTY() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        platform.state.repos[0].worktrees[0].ensurePaneSession(for: slot)
        let session = ZmxLauncher.sessionName(for: try #require(platform.state.repos[0].worktrees[0].paneSessions[slot]))
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 700),
            recap: AttentionRecap(title: "Review", completed: "Ready", next: "Merge", need: "Merge?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "claude-1")
        platform.state.repos[0].worktrees[0].unseenAgentStop = stop

        var nativeDeliveries: [(worktreeID: String, paneID: String, sender: String, envelope: String, plainText: String)] = []
        platform.attributedAnswerHandler = { worktreeID, paneID, sender, envelope, plainText in
            nativeDeliveries.append((worktreeID, paneID, sender, envelope, plainText))
            return .delivered
        }

        let response = await AttentionAnswerDelivery.deliver(
            worktreeID: "/repo", paneID: session, occurrence: stop.occurrence,
            text: "Merge it", sender: "/repo/main#codex-1", platform: platform
        )
        #expect(response == .ok)
        #expect(platform.platformRequests.isEmpty, "isolated native delivery must bypass PTY sendPane")
        #expect(nativeDeliveries.count == 1)
        #expect(nativeDeliveries[0].sender == "/repo/main#codex-1")
        #expect(nativeDeliveries[0].plainText == "Merge it")
        #expect(nativeDeliveries[0].envelope.hasPrefix("<graftty-peer-message agent=\"/repo/main#codex-1\" graftty-history-encoding=\"xml-v1\">"))

        // If a bound native transport fails, fail closed without falling back to raw PTY.
        let secondStop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 701),
            recap: AttentionRecap(title: "Review", completed: "Ready", next: "Merge", need: "Merge?"),
            paneSlotID: slot.id.uuidString, providerSessionKey: "claude-1")
        platform.state.repos[0].worktrees[0].unseenAgentStop = secondStop
        platform.attributedAnswerHandler = { _, _, _, _, _ in .failed("socket busy") }
        let failed = await AttentionAnswerDelivery.deliver(
            worktreeID: "/repo", paneID: session, occurrence: secondStop.occurrence,
            text: "Merge it", sender: "/repo/main#codex-1", platform: platform
        )
        #expect(failed == .error(code: "explain-failed", message: "socket busy", forceAllowed: false, shortStatus: nil))
        #expect(platform.platformRequests.isEmpty)
    }
}
