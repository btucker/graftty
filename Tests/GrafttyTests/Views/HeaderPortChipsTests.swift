import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import Graftty

@Suite("@spec PORTS-3.1: While the selected worktree's panes listen on ports and the header has room, the application shall show one chip per port in the header, covering every pane, and collapse extras into a menu where each port opens as its chip would.")
struct HeaderPortChipsTests {
    private func binding(_ port: Int) -> PortBinding {
        PortBinding(port: UInt16(port), scope: .loopback, processName: "node", pid: 1)
    }
    @Test func headerChipsCoverEveryPane() {
        let chips = HeaderPortChips(entries: [.init(binding: binding(3000), session: "a"), .init(binding: binding(5173), session: "b")])
        #expect(chips.visible.map(\.binding.port) == [3000, 5173])
        #expect(chips.overflow.isEmpty)
    }
    @Test func samePortIsOneChipSortedByPort() {
        let chips = HeaderPortChips(entries: [.init(binding: binding(5173), session: "b"), .init(binding: binding(3000), session: "a"), .init(binding: binding(3000), session: "b")])
        #expect(chips.visible.map(\.binding.port) == [3000, 5173])
    }
    @Test func extraChipsCollapse() {
        let chips = HeaderPortChips(entries: [3000, 3001, 3002, 3003].map { .init(binding: binding($0), session: "a") })
        #expect(chips.visible.count == 2)
        #expect(chips.overflow.map(\.binding.port) == [3002, 3003])
        #expect(chips.all.map(\.binding.port) == [3000, 3001, 3002, 3003])
    }
    @MainActor @Test func eachPortInAMenuDoesWhatItsChipDoes() throws {
        guard #available(macOS 14.4, *) else { return }
        _ = NSApplication.shared
        let entries = [3000, 3001].map { HeaderPortChips.Entry(binding: binding($0), session: "pane-\($0)") }
        var opened: [HeaderPortChips.Entry] = [], urls: [String] = []
        func chooseEach(onOpen: ((HeaderPortChips.Entry) -> Void)?) throws {
            let menu = NSHostingMenu(rootView: HeaderPortMenuItems(entries: entries, onOpen: onOpen, openURL: { urls.append($0.absoluteString) }))
            menu.delegate?.menuNeedsUpdate?(menu)
            #expect(menu.items.map(\.title) == [":3000", ":3001"])
            for item in menu.items {
                let action = try #require(item.action)
                #expect(NSApp.sendAction(action, to: item.target, from: item))
            }
        }
        // A paired Mac's ports are forwarded; this Mac's open directly.
        try chooseEach { opened.append($0) }
        #expect(opened == entries)
        #expect(urls.isEmpty)
        try chooseEach(onOpen: nil)
        #expect(urls == ["http://localhost:3000/", "http://localhost:3001/"])
    }
}
