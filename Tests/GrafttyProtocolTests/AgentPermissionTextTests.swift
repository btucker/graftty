import Testing
import GrafttyProtocol

@Suite("@spec NOTIF-1.38: When a notification on GrafttyMobile or a paired Mac announces a permission request that names its action, the application shall name only the agent and say that it needs permission.")
struct AgentPermissionTextTests {
    @Test func removesTheAction() {
        let named = AgentPermissionText.text(agent: "Claude", action: "run deploy --token abc wants to finish")
        #expect(named == "Claude wants to run deploy --token abc wants to finish")
        #expect(AgentPermissionText.withoutAction(named) == "Claude needs permission")
    }

    @Test(arguments: ["Claude needs permission", "Codex has a question", "Codex needs input", ""])
    func keepsOtherText(text: String) {
        #expect(AgentPermissionText.withoutAction(text) == text)
    }
}
