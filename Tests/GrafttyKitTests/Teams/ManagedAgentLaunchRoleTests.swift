import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct ManagedAgentLaunchRoleTests {
    private func role(_ prompt: String?) -> String? {
        var agent = ManagedAgent(name: "a", provider: .codex, parent: nil)
        agent.initialPrompt = prompt
        return agent.launchRole
    }

    @Test("A launch role is the first sentence of the prompt's first non-empty line")
    func firstSentenceOfFirstNonEmptyLine() {
        #expect(role("\n  \n  Review the parser. Then report back.\nSecond line") == "Review the parser.")
        #expect(role("Fix the sidebar\n\nmore") == "Fix the sidebar")
        #expect(role("\n\n   \n") == nil)
        #expect(role(nil) == nil)
        let longLine = String(repeating: "a", count: 2000) + ". Trailing sentence"
        #expect(role(longLine) == String(repeating: "a", count: AgentRole.maximumLength))
        #expect(AgentTextPreview.prefix("hello", bytes: 256) == "hello")
        #expect(AgentTextPreview.prefix("hello", bytes: 0) == "")
        #expect(AgentTextPreview.prefix("hello", bytes: -5) == "")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 1) == "a")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 4) == "a")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 5) == "a🌍")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 6) == "a🌍b")
    }
}
