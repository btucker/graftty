#if canImport(UIKit)
import Foundation
@testable import GrafttyMobileKit
import Testing
import UIKit

@MainActor
struct MobileTerminalRegistryTests {
    @Test("@spec IOS-4.74: When Context reveals an event in a mobile agent terminal, the application shall find that terminal by its host and session name, since two paired hosts can use the same session name.")
    func sameSessionNameOnTwoHostsStaysApart() {
        let registry = MobileTerminalRegistry()
        let studio = UUID(), laptop = UUID()
        let studioPane = TerminalInputContainerView(frame: .zero)
        let laptopPane = TerminalInputContainerView(frame: .zero)
        registry.register(studioPane, hostID: studio, sessionName: "claude-1")
        registry.register(laptopPane, hostID: laptop, sessionName: "claude-1")
        #expect(registry.container(hostID: studio, sessionName: "claude-1") === studioPane)
        #expect(registry.container(hostID: laptop, sessionName: "claude-1") === laptopPane)
        #expect(registry.container(hostID: UUID(), sessionName: "claude-1") == nil)
    }
}
#endif
