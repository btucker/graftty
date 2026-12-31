import Foundation
import Testing
@testable import GrafttyProtocol

struct AgentViewStateTests {
    private let tab = AgentTabKey(host: nil, worktreePath: "/repo/wt", session: "one")
    private let other = AgentTabKey(host: "mac", worktreePath: "/repo/wt", session: "one")

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    private func promptVisit() -> AgentViewState {
        var state = AgentViewState(mode: .chat)
        state.visit(tab, reason: .prompt)
        return state
    }

    @Test("@spec AGENT-6.465: While the mode is Terminal the application shall show no agent in Chat, and while the mode is Chat it shall show Chat for each agent whose Chat is available and that is not on a terminal visit.")
    func modeAvailabilityAndVisitDecideChat() {
        var state = AgentViewState()
        #expect(state.mode == .terminal)
        #expect(!state.showsChat(tab, chatAvailable: true))

        state.setMode(.chat)
        #expect(state.showsChat(tab, chatAvailable: true))
        #expect(!state.showsChat(tab, chatAvailable: false))
        #expect(state.shownVisit(tab, chatAvailable: true) == nil)

        state.visit(tab, reason: .chosen)
        #expect(!state.showsChat(tab, chatAvailable: true))
        #expect(state.shownVisit(tab, chatAvailable: true)?.reason == .chosen)
        #expect(state.shownVisit(tab, chatAvailable: false) == nil)
        #expect(state.showsChat(other, chatAvailable: true))

        state.endVisit(tab)
        #expect(state.showsChat(tab, chatAvailable: true))
    }

    @Test("@spec AGENT-6.466: When the mode is set, including to the current mode, the application shall end every terminal visit.")
    func settingModeEndsVisits() {
        var state = promptVisit()
        state.visit(other, reason: .chosen)
        state.setMode(.chat)
        #expect(state.visits.isEmpty)

        state.visit(tab, reason: .chosen)
        state.setMode(.terminal)
        #expect(state.visits.isEmpty)
        state.visit(tab, reason: .chosen)
        #expect(state.visits.isEmpty)
    }

    @Test("@spec AGENT-6.467: When a person types in an agent's terminal while the mode is Chat and the agent is on no visit, the application shall start a typing visit, so that Chat becoming available leaves the terminal on screen.")
    func typingKeepsTheTerminalWhenChatArrives() {
        var state = AgentViewState(mode: .chat)
        #expect(state.showsChat(tab, chatAvailable: true))
        state.typed(in: tab)
        #expect(!state.showsChat(tab, chatAvailable: true))
        #expect(state.shownVisit(tab, chatAvailable: true)?.reason == .typing)

        var terminal = AgentViewState()
        terminal.typed(in: tab)
        #expect(terminal.visits.isEmpty)
    }

    @Test("@spec AGENT-6.468: When the agent on a prompt visit has stopped needing input for two seconds, the application shall end the visit, unless it needs input again first.")
    func clearedPromptEndsVisitAfterTwoSeconds() {
        var state = promptVisit()
        state.needsInput(true, in: tab, now: at(0))
        state.needsInput(false, in: tab, now: at(1))
        state.needsInput(false, in: tab, now: at(2))
        state.endClearedVisits(now: at(2.9))
        #expect(state.visits[tab] != nil)
        state.endClearedVisits(now: at(3))
        #expect(state.visits[tab] == nil)

        var asked = promptVisit()
        asked.needsInput(true, in: tab, now: at(0))
        asked.needsInput(false, in: tab, now: at(1))
        asked.needsInput(true, in: tab, now: at(2))
        asked.endClearedVisits(now: at(10))
        #expect(asked.visits[tab]?.phase == .asking)
    }

    @Test("@spec AGENT-6.469: If a person types in the terminal after a prompt visit's prompt has cleared, then the application shall keep the visit until it is ended by hand.")
    func typingAfterThePromptClearsKeepsTheVisit() {
        var early = promptVisit()
        early.needsInput(true, in: tab, now: at(0))
        early.typed(in: tab)
        early.needsInput(false, in: tab, now: at(1))
        early.endClearedVisits(now: at(3))
        #expect(early.visits[tab] == nil)

        var late = promptVisit()
        late.needsInput(true, in: tab, now: at(0))
        late.needsInput(false, in: tab, now: at(1))
        late.typed(in: tab)
        late.needsInput(true, in: tab, now: at(2))
        late.needsInput(false, in: tab, now: at(3))
        late.endClearedVisits(now: at(10))
        #expect(late.visits[tab]?.phase == .staying)
        #expect(late.visits[tab]?.reason == .prompt)
    }

    @Test("@spec AGENT-6.470: If a visit was not started by a prompt, or its agent has not yet needed input, then the application shall not end it because no input is needed.")
    func onlyAPromptThatClearedEndsAVisit() {
        var state = promptVisit()
        state.needsInput(false, in: tab, now: at(0))
        state.endClearedVisits(now: at(10))
        #expect(state.visits[tab]?.phase == .beforePrompt)

        for reason in [AgentTerminalVisit.Reason.chosen, .typing] {
            state.visit(tab, reason: reason)
            state.needsInput(true, in: tab, now: at(0))
            state.needsInput(false, in: tab, now: at(1))
            state.endClearedVisits(now: at(10))
            #expect(state.visits[tab]?.reason == reason)
        }
    }

    @Test("@spec AGENT-6.471: When no window shows an agent, the application shall end that agent's terminal visit and keep the visits of agents still on stage.")
    func offStageVisitsEnd() {
        var state = promptVisit()
        state.visit(other, reason: .chosen)
        state.keepVisits(onStage: [other])
        #expect(state.visits[tab] == nil)
        #expect(state.visits[other] != nil)
    }
}
