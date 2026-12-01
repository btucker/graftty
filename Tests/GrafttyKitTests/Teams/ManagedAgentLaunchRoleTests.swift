import Testing
import GrafttyProtocol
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
        #expect(role("\u{200B}\nFix the sidebar") == "Fix the sidebar")
        #expect(role("\n\n   \n") == nil)
        #expect(role(nil) == nil)
        let longLine = String(repeating: "a", count: 2000) + ". Trailing sentence"
        #expect(role(longLine) == String(repeating: "a", count: 80))
        let graphemes = String(repeating: "👩🏽", count: AgentRole.maximumLength)
        #expect(role(graphemes + "X") == graphemes)
        #expect(role("👨‍👩‍👧‍👦") == nil)
    }
}
