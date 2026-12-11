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

    @Test("@spec AGENT-6.263: While Chat has preview content or changes, the application shall dock them at widths of at least 900 points on Mac and iPad and offer an inline switcher below that width and on iPhone.")
    func dock() {
        #expect(ChatWorkspaceLayout.docks(width: 900, isPhone: false))
        #expect(!ChatWorkspaceLayout.docks(width: 899, isPhone: false))
        #expect(!ChatWorkspaceLayout.docks(width: 920, isPhone: true))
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

    @Test("@spec AGENT-6.266: When the user selects a completed reply or passage, the application shall open its read-only Five Whys depth stack with peeking headers and a right-edge scrubber.")
    func passage() throws {
        let why = try #require(FiveWhysContext(reply: reply, passage: "changes", items: [file, reply]))
        #expect(why.passage == "changes")
        let toolOnly = try #require(FiveWhysContext(reply: file, passage: nil, items: [file]))
        #expect(toolOnly.evidence == [file])
        var partial = reply
        partial.isComplete = false
        #expect(FiveWhysContext(reply: partial, passage: nil, items: []) == nil)
    }

    @Test("@spec AGENT-6.267: When Five Whys opens, the application shall display retained turn evidence immediately and run deeper explanation queries in isolation from the conversation.")
    func evidence() throws {
        let other = AgentChatItem(id: "another", turnID: "old", kind: .command, text: "unrelated", isComplete: true)
        let why = try #require(FiveWhysContext(reply: reply, passage: nil, items: [other, file, reply]))
        #expect(why.evidence == [file])
        #expect(why.prompt(previous: []).contains("+updated"))
        #expect(!why.prompt(previous: []).contains("unrelated"))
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
