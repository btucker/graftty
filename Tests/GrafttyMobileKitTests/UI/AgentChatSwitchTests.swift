import Foundation
import GrafttyCommandUI
import Testing
@testable import GrafttyMobileKit

struct AgentChatSwitchTests {
    @MainActor
    @Test("@spec AGENT-6.373: While GrafttyMobile shows Agent Chat for an agent pane, the application shall hide the underlying terminal scrollback rail and present the chat scroll rail flush with the trailing edge using the terminal theme appearance, preserving normal chat scrolling and follow-latest behavior.")
    func showingChatHidesTheTerminalScrollbackRailAndComputesTopInset() {
        #if canImport(UIKit)
        #expect(SingleSessionView.showsTerminalScrollbackRail(showsChat: false))
        #expect(!SingleSessionView.showsTerminalScrollbackRail(showsChat: true))
        #expect(SingleSessionView.chatRailTopInset(
            isEmbeddedPane: false, hasCompactWorkspace: true, topSafeAreaInset: 59,
            hasFloatingControls: true, floatingControlsHeight: 44,
            inputRequestHeight: 0, topOverlayInset: 64
        ) == 0)
        #expect(SingleSessionView.chatRailTopInset(
            isEmbeddedPane: false, hasCompactWorkspace: false, topSafeAreaInset: 24,
            hasFloatingControls: true, floatingControlsHeight: 44,
            inputRequestHeight: 0, topOverlayInset: 64
        ) == 88)
        #expect(SingleSessionView.chatRailTopInset(
            isEmbeddedPane: true, hasCompactWorkspace: false, topSafeAreaInset: 24,
            hasFloatingControls: false, floatingControlsHeight: 44,
            inputRequestHeight: 52, topOverlayInset: 108
        ) == 60)
        #endif
    }

    #if canImport(UIKit)
    @MainActor
    @Test("Only the terminal offers control", arguments: [false, true])
    func onlyTheTerminalOffersControl(showsChat: Bool) {
        #expect(SingleSessionView.shouldShowTakeControl(clientCanTakeControl: true, showsChat: showsChat) == !showsChat)
        #expect(!SingleSessionView.shouldShowTakeControl(clientCanTakeControl: false, showsChat: showsChat))
    }

    @MainActor
    @Test("A request for control applies once, to a live and focused terminal that this device can control")
    func aRequestForControlWaitsForTheTerminal() {
        func takes(
            requested: Bool = true, handled: Bool = false, focused: Bool = true, live: Bool = true,
            eligible: Bool = true, chat: Bool = false
        ) -> Bool {
            SingleSessionView.shouldTakeControlOnOpen(
                requested: requested, handled: handled, isPaneFocused: focused, isLive: live, isEligible: eligible, showsChat: chat)
        }
        #expect(takes())
        #expect(!takes(chat: true))
        #expect(!takes(requested: false))
        #expect(!takes(handled: true))
        #expect(!takes(focused: false))
        #expect(!takes(live: false))
        #expect(!takes(eligible: false))
    }

    @MainActor
    @Test("@spec IOS-13.54: When the viewer moves between worktrees or hosts on GrafttyMobile, the application shall keep the unsent draft of each agent tab with that tab alone.")
    func draftsStayWithTheirTab() {
        let store = MobileChatTab.makeStore()
        let host = UUID()
        func model(_ session: String, on host: UUID = host, path: String = "/repo/wt") -> AgentChatModel {
            store.model(for: .init(hostID: host, worktreePath: path, sessionName: session))
        }
        model("s1").draft = "Half a thought"
        #expect(model("s2").draft.isEmpty)
        #expect(model("s1", path: "/repo/other").draft.isEmpty)
        #expect(model("s1", on: UUID()).draft.isEmpty)
        for index in 0..<60 { _ = model("s\(index)", path: "/repo/busy") }
        #expect(model("s1").draft == "Half a thought")
    }
    #endif
}
