import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

/// The hooks arrive as JSON, as an installed CLI sends them.
@MainActor
@Suite("Permission prompts name the requested action")
struct PermissionActionAttentionTests {
    private func hook(_ event: String, _ fields: [String: Any] = [:],
                      on platform: ControlRequestCoreTests.RecordingPlatform) async throws {
        var body: [String: Any] = [
            "type": "team_hook", "caller_worktree": "/repo", "caller_agent_id": "claude-parent", "runtime": "claude",
            "event": event, "session_id": "session", "pane_session_name": platform.paneSession, "stop_hook_active": true,
        ]
        body.merge(fields) { $1 }
        let message = try JSONDecoder().decode(NotificationMessage.self, from: JSONSerialization.data(withJSONObject: body))
        _ = await ControlRequestCore.handleRequest(message, platform: platform)
    }

    private func shown(_ platform: ControlRequestCoreTests.RecordingPlatform) -> String? {
        platform.state.repos[0].worktrees[0].paneAttention.values.first?.text
    }

    @Test("@spec AGENT-3.65: When a provider asks permission for an action it names, the application shall show the provider and the requested command or action, on one line and shortened, as that pane's needs-input text in the sidebar, the banner, and the agent card on Mac and GrafttyMobile, and shall say only that the provider needs permission when no action is known.")
    func attentionNamesTheAction() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        try await hook("permission-request", ["attention_reason": "permission", "attention_action": "run git push origin main"],
                       on: platform)
        #expect(shown(platform) == "Claude wants to run git push origin main")

        let older = try ControlRequestCoreTests.RecordingPlatform()
        try await hook("permission-request", ["attention_reason": "permission"], on: older)
        #expect(shown(older) == "Claude needs permission")
    }

    @Test func hookPayloadsBecomeOneShortLine() {
        func phrase(_ tool: String, _ input: [String: Any]) -> String? {
            PermissionAction.phrase(stdinJSON: ["tool_name": tool, "tool_input": input])
        }
        #expect(phrase("Bash", ["command": "swift build \\\n  --quiet\t&& ls"]) == "run swift build \\ --quiet && ls")
        #expect(phrase("Edit", ["file_path": "/repo/Sources/Importer.swift"]) == "edit Importer.swift")
        #expect(phrase("Read", ["file_path": "/etc/hosts"]) == "read hosts")
        #expect(phrase("WebFetch", ["url": "https://example.com"]) == "use WebFetch: https://example.com")
        #expect(phrase("Bash", [:]) == nil)
        #expect(PermissionAction.phrase(stdinJSON: [:]) == nil)
        let long = phrase("Bash", ["command": String(repeating: "x", count: 500)])
        #expect(long?.count == 120)
        #expect(long?.hasSuffix("…") == true)
        #expect(phrase("Bash", ["command": "echo \u{202E}evil\u{1B}[31m"]) == "run echo evil [31m")
    }

    /// A socket client can send any text, so the host cleans it again.
    @Test func hostCleansWhatAHookSends() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        try await hook("permission-request", ["attention_reason": "permission",
            "attention_action": "run a\n" + String(repeating: "b", count: 400)], on: platform)
        let text = try #require(shown(platform))
        #expect(Attention.isValidText(text))
        #expect(text.hasPrefix("Claude wants to run a b"))
    }

    @Test func subagentPromptsNameTheirAction() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        try await hook("permission-request", ["subagent_id": "sub-a", "subagent_attention_reason": "permission",
                                              "attention_action": "edit Importer.swift"], on: platform)
        #expect(shown(platform) == "Claude wants to edit Importer.swift")
    }

    /// Declining runs no PostToolUse, so the next request can find the last one still showing.
    @Test func aLaterRequestReplacesTheActionWithoutASecondNotification() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        try await hook("permission-request", ["attention_reason": "permission", "attention_action": "run rm old.db"], on: platform)
        try await hook("permission-request", ["attention_reason": "permission", "attention_action": "run git push"], on: platform)
        #expect(shown(platform) == "Claude wants to run git push")
        #expect(platform.notifications.count == 1)
    }
}
