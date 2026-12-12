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

    @Test("@spec AGENT-6.266: When the user requests an explanation of a completed reply or passage, the application shall show read-only answers inline on Mac or in a sheet on mobile, with a single Why action per finished turn.")
    func passage() throws {
        let why = try #require(FiveWhysContext(reply: reply, passage: "changes", items: [file, reply]))
        #expect(why.passage == "changes")
        let toolOnly = try #require(FiveWhysContext(reply: file, passage: nil, items: [file]))
        #expect(toolOnly.evidence == [file])
        var partial = reply
        partial.isComplete = false
        #expect(FiveWhysContext(reply: partial, passage: nil, items: []) == nil)
    }

    @Test("@spec AGENT-6.267: When the user asks why, the application shall generate only the requested explanation in isolation and reuse it when the same passage and evidence reopen.")
    func evidence() throws {
        let other = AgentChatItem(id: "another", turnID: "old", kind: .command, text: "unrelated", isComplete: true)
        let why = try #require(FiveWhysContext(reply: reply, passage: nil, items: [other, file, reply]))
        #expect(why.evidence == [file])
        #expect(why.prompt(previous: []).contains("+updated"))
        #expect(!why.prompt(previous: []).contains("unrelated"))
    }

    @MainActor @Test("Opening evidence is free and reopening a passage reuses answers within its conversation")
    func explicitExplanations() async throws {
        let history = FiveWhysHistory()
        let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")
        let context = try #require(FiveWhysContext(reply: reply, passage: nil, items: [file, reply]))
        let trail = history.open(context, binding: binding)
        #expect(trail.answers.isEmpty)
        #expect(!trail.querying)
        await trail.ask { previous in
            #expect(previous.isEmpty)
            return "An answer"
        }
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

    @Test("Only a finished turn has a Why action, even when interim replies are complete")
    func finishedTurns() {
        let rows = AgentChatPresentation.rows([reply, file, reply])
        #expect(!AgentChatPresentation.endsTurn(rows, at: 0, idle: true))
        #expect(!AgentChatPresentation.endsTurn(rows, at: 1, idle: true))
        #expect(!AgentChatPresentation.endsTurn(rows, at: 2, idle: false))
        #expect(AgentChatPresentation.endsTurn(rows, at: 2, idle: true))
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
