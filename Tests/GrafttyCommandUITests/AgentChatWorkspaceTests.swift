import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct AgentChatWorkspaceTests {
    let reply = AgentChatItem(id: "answer", turnID: "this", kind: .agent, text: "Two changes", isComplete: true)
    let file = AgentChatItem(id: "edit", turnID: "this", kind: .fileChange, text: "Sources/Widgets.swift", detail: "+updated", isComplete: true)

    @Test("@spec AGENT-6.262: When a worktree preview includes web URLs and files, the application shall display both in one collection and route paired localhost views through the host.")
    func mixedCollection() throws {
        let group = UUID()
        let url = try #require(URL(string: "http://localhost:3000/demo"))
        let web = RemoteOpenOffer(id: UUID(), filename: "localhost", byteCount: 0, url: url, previewKind: "web", previewGroupID: group)
        let file = RemoteOpenOffer(id: UUID(), filename: "demo.html", byteCount: 4, previewKind: "file", previewGroupID: group)
        #expect(RemoteOpenOffer.previewCollections(in: [web, file]).first?.offers == [web, file])
    }

    @Test("@spec AGENT-6.263: When the user opens Preview or Changes from Terminal or Chat, the application shall show one resizable worktree panel at widths of at least 900 points on Mac and iPad, a sheet on smaller panes, and a full-screen view on iPhone.")
    func dock() {
        #expect(WorktreePanel.layout(width: 1200, isPhone: false, selection: nil) == .closed)
        #expect(WorktreePanel.layout(width: 900, isPhone: false, selection: .changes) == .split)
        #expect(WorktreePanel.layout(width: 899, isPhone: false, selection: .preview) == .sheet)
        #expect(WorktreePanel.layout(width: 920, isPhone: true, selection: .preview) == .sheet)
    }

    @Test("A later catalog listing cannot change the open document while looking back")
    func retainSelection() {
        let original = UUID(), other = UUID()
        let opened = PreviewTimeline.selection(in: [original], preferred: nil)
        #expect(opened == original)
        #expect(PreviewTimeline.selection(in: [other, original], preferred: opened) == original)
        #expect(PreviewTimeline.selection(in: [other], preferred: opened) == other)
        #expect(PreviewTimeline.selection(in: [], preferred: opened) == nil)
    }

    @Test("Snapshot captions come from the saved document without guessing which worktree decision caused a save")
    func caption() {
        #expect(PreviewTimeline.title(in: "<html><head><TITLE> Split   preview &amp; chat </TITLE></head>") == "Split preview & chat")
        #expect(PreviewTimeline.title(in: "<body><svg><title>Component</title></svg>") == nil)
        #expect(PreviewTimeline.title(in: "<title>   </title>") == nil)
    }

    @Test("A saved revision stays selected when another save arrives or the history rolls over")
    func revisions() {
        #expect(PreviewTimeline.index(in: [3, 5, 7], pinned: nil) == 2)
        #expect(PreviewTimeline.index(in: [3, 5, 7, 8], pinned: 5) == 1)
        #expect(PreviewTimeline.index(in: [5, 7, 8], pinned: 5) == 0)
        #expect(PreviewTimeline.index(in: [7, 8], pinned: 5) == 0)
    }

    @Test("@spec AGENT-6.264: While agents share a worktree, the application shall place agent pins on touched files and mapped components, focus their conversation independently of Preview, and name off-stage approvals above the composer.")
    func touchedFiles() {
        #expect(ChatAgentPresence.paths(in: [file, reply]) == ["Sources/Widgets.swift"])
    }

    @Test("@spec AGENT-6.265: While Chat is narrow or on iPhone, the application shall show agent chips only when at least two worktree agents are working, asking or recently active.")
    func recent() {
        let now = Date()
        #expect(ChatAgentPresence.isRecent(active: false, updated: now.addingTimeInterval(-899), now: now))
        #expect(!ChatAgentPresence.isRecent(active: false, updated: now.addingTimeInterval(-901), now: now))
        #expect(ChatAgentPresence.isRecent(active: true, updated: nil, now: now))
    }

    @Test("@spec AGENT-6.266: When the user holds or secondary-clicks a completed passage, the application shall offer Select and Why in a menu and show explanations in a navigable Time Machine stack without persistent transcript buttons.")
    func passage() throws {
        let why = try #require(FiveWhysContext(reply: reply, passage: "changes", items: [file, reply]))
        #expect(why.passage == "changes")
        let toolOnly = try #require(FiveWhysContext(reply: file, passage: nil, items: [file]))
        #expect(toolOnly.evidence == [file])
        var partial = reply
        partial.isComplete = false
        #expect(FiveWhysContext(reply: partial, passage: nil, items: []) == nil)
    }

    @Test("@spec AGENT-6.267: When the user asks for a new depth, the application shall show loading progress, request one explanation from the bound session through the Why skill and CLI, and reuse completed levels when navigating or reopening.")
    func evidence() throws {
        let other = AgentChatItem(id: "another", turnID: "old", kind: .command, text: "unrelated", isComplete: true)
        let why = try #require(FiveWhysContext(reply: reply, passage: nil, items: [other, file, reply]))
        #expect(why.evidence == [file])
        let question = why.question(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), previous: ["First"])
        #expect(question.evidence == ["Sources/Widgets.swift\n+updated"])
        #expect(question.previous == ["First"])
    }

    @MainActor @Test("Opening evidence is free and reopening a passage reuses answers within its conversation")
    func explicitExplanations() async throws {
        let history = FiveWhysHistory { question in
            #expect(question.previous.isEmpty)
            return .answer("An answer")
        }
        let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")
        let context = try #require(FiveWhysContext(reply: reply, passage: nil, items: [file, reply]))
        let trail = history.open(context, binding: binding)
        #expect(trail.answers.isEmpty)
        #expect(!trail.querying)
        await trail.advance()
        let reopened = history.open(context, binding: binding)
        #expect(reopened.answers == ["An answer"])
        let other = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "d")
        #expect(history.open(context, binding: other).answers.isEmpty)
        let changed = try #require(FiveWhysContext(reply: reply, passage: nil, items: [reply]))
        #expect(history.open(changed, binding: binding).answers.isEmpty)
    }

    @Test("@spec AGENT-6.273: When a turn includes peer notes and a human request, the application shall fold the notes under their sender and show only the human request as the user’s message.")
    func peerNotes() {
        let input = """
        <graftty-peer-message agent="/work/reviewer#claude-123">
        Check the retry.
        </graftty-peer-message>
        <graftty-peer-message agent="/work/reviewer#claude-123">
        Check the timeout.
        </graftty-peer-message>
        Try again.
        """
        let named = input.replacingOccurrences(of: "claude-123", with: "editor")
        #expect(AgentChatPresentation.promptParts(named).first == .notes(sender: "editor", messages: ["Check the retry.", "Check the timeout."]))
        let parts = AgentChatPresentation.promptParts(input)
        #expect(parts == [.notes(sender: "reviewer", messages: ["Check the retry.", "Check the timeout."]), .user("Try again.")])
    }

    @MainActor @Test("Each requested depth uses the full path once, shows progress, and can be revisited")
    func navigateDepth() async throws {
        let context = try #require(FiveWhysContext(reply: reply, passage: nil, items: [file, reply]))
        weak var observing: FiveWhysHistory.Trail?
        var calls: [AgentChatWhy] = []
        let history = FiveWhysHistory { question in
            calls.append(question)
            #expect(observing?.querying == true)
            #expect(observing?.depth == question.previous.count + 1)
            if calls.count == 1 { await observing?.advance() }
            switch calls.count {
            case 1: return .answer("First cause")
            case 2: return .answer("Underlying constraint")
            default: return .timedOut
            }
        }
        let trail = history.open(context, binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"))
        observing = trail
        await trail.advance()
        await trail.advance()
        trail.select(1)
        #expect(trail.depth == 1)
        await trail.advance()
        #expect(trail.depth == 2)
        #expect(trail.answers == ["First cause", "Underlying constraint"])
        #expect(calls.map(\.previous) == [[], ["First cause"]])
        await trail.advance()
        #expect(trail.error != nil)
        #expect(trail.answers.count == 2)
        #expect(!trail.querying)
    }

    @Test("The skill turn stays in provider history and out of the visible transcript, including streamed updates")
    func whyTurn() throws {
        let initial = AgentChatSnapshot(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), items: [reply])
        var transcript = AgentChatTranscript(snapshot: initial)
        var presentation = AgentChatPresentation.Transcript(initial, worktreePath: nil)
        let events: [AgentChatEvent] = [
            .item(.init(id: "ask", turnID: "skill", kind: .user, text: AgentChatWhy.invocation(UUID()), isComplete: true)),
            .item(.init(id: "cli", turnID: "skill", kind: .command, text: "graftty why show", isComplete: true)),
            .textDelta(itemID: "ack", turnID: "skill", kind: .agent, delta: "Explanation"),
            .textDelta(itemID: "ack", turnID: "skill", kind: .agent, delta: " ready."),
            .item(.init(id: "next", turnID: nil, kind: .user, text: "Continue", isComplete: true))
        ]
        for (index, event) in events.enumerated() {
            let update = AgentChatUpdate(sequence: index + 1, event: event)
            transcript.apply(update)
            presentation = try #require(presentation.updating(update, snapshot: transcript.snapshot))
            #expect(presentation.rows == AgentChatPresentation.rows(transcript.snapshot.items))
        }
        #expect(presentation.rows.filter { !$0.isWhy }.map(\.id) == ["answer", "next"])
        #expect(transcript.snapshot.items.count == 5)
    }

    @Test("@spec AGENT-6.269: While Agent Chat is visible, the application shall use plain wording for mid-turn actions, status, tooltips and accessibility labels.")
    func plainWording() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/GrafttyCommandUI/AgentChat")
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            #expect(source.range(of: #"(?i)"[^"\n]*\bsteer(?:ing|ed|s)?\b[^"\n]*""#, options: .regularExpression) == nil)
        }
    }

    @Test("@spec AGENT-6.270: When a user opens a port chip or an agent publishes a web URL, the application shall open the worktree Preview and enforce the host browser tunnel policy for remote connections.")
    func webTargets() {
        #expect(WorktreePreviewItem.webURL("http://localhost:8010/a?q=1")?.port == 8010)
        #expect(WorktreePreviewItem.webURL("file:///etc/profile") == nil)
        #expect(WorktreePreviewItem.webURL("relative.html") == nil)
    }
}
