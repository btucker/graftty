import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct SessionControlsTests {
    private static let all: Set<String> = ["setModel", "setEffort", "setMode"]
    private func settings(_ change: (inout ConversationSettings) -> Void = { _ in }) -> ConversationSettings {
        var settings = ConversationSettings(model: "l", effort: "high", mode: "ask",
                                            models: [.init(id: "l", label: "Large", efforts: ["low", "high"]), .init(id: "s", label: "Small")],
                                            modes: [.init(id: "ask", label: "Ask first"), .init(id: "bypassPermissions", label: "Bypass")],
                                            contextUsed: 0.62, capabilities: Self.all)
        change(&settings)
        return settings
    }

    @Test("""
    @spec CHAT-7.40: The application shall show the permission mode at the left below the message box, and the model with its effort and the context used at the right, and leave out what the agent does not report.
    """)
    func onlyWhatIsReportedShows() {
        let full = SessionControlValues(settings(), choices: [:])
        #expect(full.mode == .init(text: "Ask first", canChange: true))
        #expect(full.model == .init(text: "Large · High", canChange: true))
        #expect(full.contextUsed == 0.62)
        let none = SessionControlValues(.init(), choices: [:])
        #expect(none.mode == nil && none.model == nil && none.contextUsed == nil && none.isEmpty)
        #expect(SessionControlValues(settings { $0.effort = nil }, choices: [:]).model?.text == "Large")
        #expect(SessionControlValues(settings { $0.model = "other-model" }, choices: [:]).model?.text == "other-model · High")
    }

    @Test("""
    @spec CHAT-7.41: While an agent cannot change a setting from Chat, the application shall show its value as text that cannot be pressed.
    """)
    func valuesWithoutTheCapabilityAreReadOnly() {
        let values = SessionControlValues(settings { $0.capabilities = [] }, choices: [:])
        #expect(values.mode?.canChange == false && values.model?.canChange == false)
        #expect(SessionControlValues(settings { $0.capabilities = ["setEffort"] }, choices: [:]).model?.canChange == true)
    }

    @Test func aPickShowsBeforeTheAgentConfirmsIt() {
        let values = SessionControlValues(settings(), choices: [.mode: "bypassPermissions", .model: "s"])
        #expect(values.model?.text == "Small", "Small has no efforts")
        #expect(SessionControlValues(settings(), choices: [.effort: "low"]).model?.text == "Large · Low")
    }

    @Test("""
    @spec CHAT-7.42: The application shall never offer the permission mode that skips every permission, also when the agent does.
    """)
    func bypassIsNotOffered() {
        let menu = MessageBoxMenu.settings(.mode, settings(), choices: [:], agentName: "Claude")
        #expect(menu.sections.flatMap(\.rows).map(\.title) == ["Ask first"])
    }

    @Test("""
    @spec CHAT-7.47: When an agent describes a model or a permission mode, the application shall show the description below its name in the menu.
    """)
    func descriptionsShowInTheMenus() {
        let described = settings {
            $0.models = [.init(id: "l", label: "Large", about: "For complex work"), .init(id: "s", label: "Small")]
            $0.modes = [.init(id: "ask", label: "Ask first", about: "Asks before each edit")]
        }
        func abouts(_ setting: SentState.Setting) -> [String?] { MessageBoxMenu.settings(setting, described, choices: [:], agentName: "Claude").rows.map(\.about) }
        #expect(abouts(.model) == ["For complex work", nil])
        #expect(abouts(.mode) == ["Asks before each edit"])
    }

    @Test func modelAndEffortShareAMenu() {
        let menu = MessageBoxMenu.settings(.model, settings(), choices: [:], agentName: "Claude")
        #expect(menu.sections.map(\.title) == ["Model", "Effort"])
        #expect(menu.sections.map { $0.rows.filter { $0.isPicked == true }.map(\.title) } == [["Large"], ["High"]])
        #expect(MessageBoxMenu.settings(.model, settings(), choices: [.model: "s"], agentName: "Claude").sections.map(\.title) == ["Model"])
        #expect(MessageBoxMenu.settings(.model, settings { $0.capabilities = ["setEffort"] }, choices: [:], agentName: "Claude").sections.map(\.title) == ["Effort"])
    }

    @Test("""
    @spec CHAT-7.43: While an agent shares its session with its terminal, the application shall say in the settings menus that a change also applies there.
    """)
    func aSharedSessionSaysSo() {
        #expect(MessageBoxMenu.settings(.model, settings(), choices: [:], agentName: "Codex").note == nil)
        let shared = settings { $0.capabilities.insert("settingsApplyInTerminal") }
        #expect(MessageBoxMenu.settings(.model, shared, choices: [:], agentName: "Codex").note == "This also applies in Codex’s terminal.")
        #expect(MessageBoxMenu.settings(.mode, shared, choices: [:], agentName: "Codex").note == "This also applies in Codex’s terminal.")
    }

    @Test("""
    @spec CHAT-7.44: The application shall show the share of context used as a number beside its ring while the pointer is over it, and always from 80 percent.
    """, arguments: [(0.62, false, nil), (0.62, true, "62%"), (0.795, false, nil), (0.8, false, "80%"), (1.2, false, "100%"), (-1, true, "0%")] as [(Double, Bool, String?)])
    func theRingShowsItsNumberWhenItMatters(used: Double, isHovered: Bool, number: String?) {
        #expect(ContextRing.number(used, isHovered: isHovered) == number)
    }

    @Test func shorteningIsOfferedOnlyWhenTheAgentCanDoIt() {
        #expect(MessageBoxMenu.context(settings(), agentName: "Claude").button == nil)
        let menu = MessageBoxMenu.context(settings { $0.commands = [.init(name: "compact", description: "")] }, agentName: "Claude")
        #expect(menu.button == .init(title: "Shorten it now", action: .send(.init(name: "compact", description: ""))))
        #expect(menu.text == "62% used")
    }
}
