import Foundation
import GrafttyProtocol
import Testing

/// The web client mirrors these types by hand in TypeScript and reads the same
/// fixtures (`paneTypes.wireFixture.test.ts`, `chat/transcript.test.ts`). A
/// round trip drops any key Swift does not know, so a renamed or reshaped
/// field fails here before the browser misreads it.
struct WebClientWireFixtureTests {
    private struct Chat: Codable {
        var client: [AgentChatClientMessage]
        var server: [AgentChatServerMessage]
    }

    private func expectRoundTrip<T: Codable>(_ type: T.Type, _ name: String) throws {
        let data = try WireFixture.data(name)
        let encoded = try JSONEncoder().encode(JSONDecoder().decode(type, from: data))
        let actual = try JSONSerialization.jsonObject(with: encoded) as? NSObject
        let expected = try JSONSerialization.jsonObject(with: data) as? NSObject
        #expect(actual == expected)
    }

    @Test func worktreeRowsMatchTheWebClient() throws { try expectRoundTrip([WorktreePanes].self, "worktree-panes-web") }
    @Test func projectsMatchTheWebClient() throws { try expectRoundTrip([WebProject].self, "web-projects") }
    @Test func agentChatMatchesTheWebClient() throws { try expectRoundTrip(Chat.self, "agent-chat-wire") }

    @Test func previewsMatchTheWebClient() throws {
        struct Previews: Codable { var list: WebPreviewListRequest; var read: WebPreviewReadRequest; var files: [RemoteOpenOffer] }
        try expectRoundTrip(Previews.self, "web-previews")
    }

    /// Every command the web client sends, spelled as `web-client/src/host.ts` spells it.
    @Test func hostCommandsDecodeAsTheWebClientSendsThem() throws {
        struct Commands: Decodable { var worktree: [WorktreeManagementRequest]; var pane: [PaneControlRequest] }
        let commands = try JSONDecoder().decode(Commands.self, from: WireFixture.data("web-host-commands"))
        let id = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let occurrence = SidebarAttentionOccurrence(
            timestamp: Date(timeIntervalSinceReferenceDate: 700000001.5), text: "Claude stopped", source: .agentStop)
        #expect(commands.worktree == [
            .open(worktreeID: "/w"), .rename(worktreeID: "/w", name: "n"), .delete(worktreeID: "/w", force: true),
            .acknowledgeOccurrence(worktreeID: "/w", paneID: nil, occurrence: occurrence),
            .answerRequest(worktreeID: "/w", paneID: "s", occurrence: occurrence, text: "Yes"),
            .explainRequest(worktreeID: "/w", paneID: "s"),
            .setWorktreePinned(repositoryID: "/r", worktreeID: "/w", isPinned: true),
            .setWorktreeQueue(repositoryID: "/r", worktreeID: "/w", entryID: id, action: .archive(blockerID: nil)),
            .setWorktreeQueue(repositoryID: "/r", worktreeID: "/w", entryID: id, action: .restore),
            .setWorktreeQueue(repositoryID: "/r", worktreeID: "/w", entryID: id, action: .block(reason: nil, interval: nil, checked: nil)),
            .setWorktreeQueue(repositoryID: "/r", worktreeID: "/w", entryID: id, action: .unblock(id: id, reason: nil)),
            .addAgent(worktreeID: "/w", provider: "codex", operationID: id),
            .worktreeIcon(worktreeID: "/w", revision: "abc:1", preferSVG: true),
            .worktreeDetail(worktreeID: "/w"),
            .projectIcon(repositoryID: "/r", revision: "abc"),
        ])
        #expect(commands.pane == [
            .split(target: "s", direction: .down), .close(target: "s", confirmIfRunning: true), .close(target: "s"),
        ])
    }

    /// Web Chat separates a person's words from Graftty's own text as native Chat does.
    /// A reworded instruction fails here until the fixture and `chat/prompt.ts` follow.
    @Test("@spec AGENT-6.388: When an agent's input holds a Graftty system message, a forge message or a background task notification, the application shall show each one in Chat as a quiet line with its source and first line, reveal any further text on request, leave out task IDs, file paths and usage figures, and keep examples quoted in a code block as the person's text.")
    func userPromptsReadAsInNativeChat() throws {
        struct Prompt: Decodable {
            struct Part: Decodable { var from: String?; var notice: ChatNotice?; var text: String }
            var text: String
            var parts: [Part]
        }
        let prompts = try JSONDecoder().decode([Prompt].self, from: WireFixture.data("chat-user-prompts"))
        for prompt in prompts {
            let parts = WorktreePromptContent.chatParts(in: ManagedAgentPrompt.userText(prompt.text))
            #expect(parts.map(\.text) == prompt.parts.map(\.text))
            #expect(parts.map { $0.source == .user } == prompt.parts.map { $0.from == nil && $0.notice == nil })
            #expect(parts.map(\.notice) == prompt.parts.map(\.notice))
            // History shows people and agents only.
            #expect(WorktreePromptContent.parts(in: prompt.text).allSatisfy { $0.notice == nil })
        }
        let id = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let current = ManagedAgentPrompt.allCases.map { $0.footer(id: "claude-1", assignmentID: id.uuidString) } + [AgentChatWhy.invocation(id)]
        for text in current { #expect(prompts.contains { $0.text.contains(text) }, "\(text)") }
    }
}
