import Foundation
import GrafttyProtocol
import Observation
import Testing
@testable import GrafttyCommandUI

@MainActor
struct AgentViewStoreTests {
    private let tab = AgentTabKey(host: nil, worktreePath: "/repo/wt", session: "one")

    private func scratchDefaults() throws -> (UserDefaults, String) {
        let name = "AgentViewStoreTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }

    @Test("@spec AGENT-6.472: The application shall save the Chat or Terminal mode on the device, and use Terminal while no mode it recognizes is saved.")
    func modeIsSavedPerDevice() throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        let store = AgentViewStore(defaults: defaults)
        #expect(store.state.mode == .terminal)
        store.visit(tab, reason: .chosen, needsInput: false)
        store.setMode(.chat, focusedAgentHasChat: true)
        #expect(defaults.string(forKey: "agents.viewMode") == "chat")
        store.visit(tab, reason: .chosen, needsInput: false)

        let relaunched = AgentViewStore(defaults: defaults)
        #expect(relaunched.state.mode == .chat)
        #expect(relaunched.state.visits.isEmpty)

        defaults.set("gallery", forKey: AgentViewStore.modeKey)
        #expect(AgentViewStore(defaults: defaults).state.mode == .terminal)
    }

    @Test("@spec AGENT-6.473: When the mode changes, for the first three changes on a device, the application shall show a notice reading All agents now open in Chat, or All agents now open in Terminal.")
    func firstThreeChangesAreAnnounced() throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AgentViewStore(defaults: defaults)

        store.setMode(.terminal, focusedAgentHasChat: true)
        #expect(store.notice == nil)

        store.flip(focusedAgentHasChat: true)
        let first = try #require(store.notice)
        #expect(first.text == "All agents now open in Chat")
        store.dismissNotice(UUID())
        #expect(store.notice == first)
        store.dismissNotice(first.id)
        #expect(store.notice == nil)

        store.flip(focusedAgentHasChat: true)
        #expect(store.notice?.text == "All agents now open in Terminal")
        store.flip(focusedAgentHasChat: true)
        #expect(store.notice?.text == "All agents now open in Chat")
        #expect(store.notice?.id != first.id)
        store.flip(focusedAgentHasChat: true)
        #expect(store.state.mode == .terminal)
        #expect(store.notice == nil)

        let relaunched = AgentViewStore(defaults: defaults)
        relaunched.flip(focusedAgentHasChat: true)
        #expect(relaunched.notice == nil)
    }

    @Test("@spec AGENT-6.474: If the focused agent has no Chat when the mode changes to Chat, then the notice shall read This agent has no Chat. Others now open in Chat.")
    func focusedAgentWithoutChatIsNamed() throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AgentViewStore(defaults: defaults)

        store.flip(focusedAgentHasChat: false)
        #expect(store.notice?.text == "This agent has no Chat. Others now open in Chat.")
        store.flip(focusedAgentHasChat: false)
        #expect(store.notice?.text == "All agents now open in Terminal")
    }

    @Test("@spec AGENT-6.494: When the application publishes a notice about a change of mode, it shall announce it to VoiceOver once and dismiss it two and a half seconds later, whichever windows are open or active.")
    func aNoticeIsAnnouncedOnceAndExpires() async throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        var waits: [Duration] = [], announced: [String] = [], ends: [CheckedContinuation<Void, Never>] = []
        let store = AgentViewStore(defaults: defaults, sleep: { duration in
            waits.append(duration)
            await withCheckedContinuation { ends.append($0) }
        }, announcer: { announced.append($0) })
        defer { ends.forEach { $0.resume() } }
        func waitStarts(_ count: Int) async throws {
            for _ in 0..<200 where ends.count < count { try await Task.sleep(for: .milliseconds(5)) }
            try #require(waits.count == count)
        }

        store.flip(focusedAgentHasChat: true)
        try await waitStarts(1)
        let firstEnd = try #require(store.noticeEnd)
        store.flip(focusedAgentHasChat: true)
        try await waitStarts(2)
        #expect(waits == [.milliseconds(2500), .milliseconds(2500)])
        let second = try #require(store.notice)

        // The first notice's end leaves the second alone.
        ends.removeFirst().resume()
        await firstEnd.value
        #expect(store.notice == second)
        ends.removeFirst().resume()
        await store.noticeEnd?.value
        #expect(store.notice == nil)
        #expect(announced == ["All agents now open in Chat", "All agents now open in Terminal"])
    }

    @Test("@spec AGENT-6.475: While any window shows an agent the application shall keep its terminal visit, and when the last such window stops showing it or closes the application shall end the visit.")
    func visitLastsWhileAnyWindowShowsTheAgent() throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AgentViewStore(defaults: defaults)
        let first = UUID()
        let second = UUID()
        store.setMode(.chat, focusedAgentHasChat: true)
        store.setStage([tab], owner: first)
        store.setStage([tab], owner: second)
        store.visit(tab, reason: .chosen, needsInput: false)

        store.setStage([], owner: first)
        #expect(store.state.visits[tab] != nil)
        store.setStage(nil, owner: second)
        #expect(store.state.visits[tab] == nil)
    }

    /// What the window asked to open an agent does before the agent is on its stage.
    enum Arrival: CaseIterable { case arrives, goesElsewhere, closes, neverArrives, asksForAnother, anotherWindowAsks }

    @Test("@spec AGENT-6.526: When the user asks for the terminal of an agent that is not on the window's stage yet, the application shall keep the visit until the window shows that agent, whatever other windows open, and end it if the window shows another agent first, closes, asks for another agent or has not shown the agent within five seconds.", .timeLimit(.minutes(1)), arguments: Arrival.allCases)
    func aVisitWaitsForItsAgentToArrive(_ arrival: Arrival) async throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("chat", forKey: AgentViewStore.modeKey)
        var waits: [Duration] = []
        // Each wait is over as soon as the test awaits it.
        let store = AgentViewStore(defaults: defaults, sleep: { waits.append($0) })
        let window = UUID(), otherWindow = UUID()
        let left = AgentTabKey(host: nil, worktreePath: "/repo/wt", session: "left")
        store.setStage([left], owner: window)

        store.visit(tab, reason: .chosen, needsInput: false, opening: window)
        store.setStage([left], owner: otherWindow)
        store.setStage([], owner: window)
        #expect(store.state.visits.keys.map(\.session) == [tab.session], "Its window has shown nothing else yet")

        switch arrival {
        case .arrives:
            store.setStage([tab], owner: window)
            store.setStage([tab, left], owner: window)
            await store.arrivalEnd?.value
            #expect(store.state.visits[tab]?.reason == .chosen)
            store.setStage([], owner: window)
        case .goesElsewhere: store.setStage([left], owner: window)
        case .closes: store.setStage(nil, owner: window)
        case .neverArrives:
            await store.arrivalEnd?.value
            #expect(waits == [.seconds(5)])
        case .asksForAnother:
            store.visit(left, reason: .prompt, needsInput: true, opening: window)
            #expect(store.state.visits.keys.map(\.session) == [left.session])
            store.endVisit(left)
        case .anotherWindowAsks:
            let right = AgentTabKey(host: nil, worktreePath: "/repo/wt", session: "right")
            store.visit(right, reason: .chosen, needsInput: false, opening: otherWindow)
            #expect(Set(store.state.visits.keys) == [tab, right], "Each window waits for its own agent")
            store.setStage([right], owner: otherWindow)
            store.setStage([tab], owner: window)
            #expect(Set(store.state.visits.keys) == [tab, right])
            store.setStage([], owner: otherWindow)
            store.setStage([], owner: window)
        }
        #expect(store.state.visits.isEmpty)
        // Opening the agent later follows the mode.
        store.setStage([tab], owner: window)
        #expect(store.state.showsChat(tab, chatAvailable: true))
    }

    @Test("@spec AGENT-6.476: When a prompt visit's prompt clears, the application shall end the visit two seconds later without waiting for another event.")
    func clearedPromptEndsVisitOnItsOwn() async throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("chat", forKey: AgentViewStore.modeKey)
        var waits: [Duration] = []
        let store = AgentViewStore(defaults: defaults, sleep: { waits.append($0) })
        store.visit(tab, reason: .prompt, needsInput: false)
        store.needsInput(true, in: tab)
        #expect(store.visitEnd == nil)
        store.needsInput(false, in: tab)
        #expect(store.state.visits[tab] != nil)

        await store.visitEnd?.value
        #expect(waits == [.seconds(2)])
        #expect(store.state.visits[tab] == nil)

        store.visit(tab, reason: .prompt, needsInput: false)
        store.needsInput(true, in: tab)
        store.needsInput(false, in: tab)
        store.typed(in: tab)
        await store.visitEnd?.value
        #expect(store.state.visits[tab]?.phase == .staying)
        store.endVisit(tab)
        #expect(store.state.visits.isEmpty)
    }

    @Test("@spec AGENT-6.509: When a terminal visit starts, the application shall record at once whether its agent waits for input, so that the visit ends even if the prompt is answered before anything else reports it.")
    func aVisitStartsWithWhetherItsAgentWaits() async throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("chat", forKey: AgentViewStore.modeKey)
        let store = AgentViewStore(defaults: defaults, sleep: { _ in })
        store.visit(tab, reason: .prompt, needsInput: false)
        #expect(store.state.visits[tab]?.phase == .beforePrompt)
        store.visit(tab, reason: .prompt, needsInput: true)
        #expect(store.state.visits[tab]?.phase == .asking)
        store.needsInput(false, in: tab)
        await store.visitEnd?.value
        #expect(store.state.visits.isEmpty)
        store.visit(tab, reason: .chosen, needsInput: true)
        #expect(store.state.visits[tab]?.phase == .staying)
    }

    @Test("@spec AGENT-6.477: If typing or an input report changes no terminal visit, then the application shall not notify views observing the view state.")
    func unchangedStateIsNotPublished() throws {
        let (defaults, name) = try scratchDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AgentViewStore(defaults: defaults)
        store.setMode(.chat, focusedAgentHasChat: true)
        store.typed(in: tab)

        let changes = ChangeCount()
        withObservationTracking { _ = store.state } onChange: { changes.value += 1 }
        store.typed(in: tab)
        store.needsInput(false, in: tab)
        store.setStage([tab], owner: UUID())
        #expect(changes.value == 0)
    }
}

private final class ChangeCount: @unchecked Sendable {
    var value = 0
}
