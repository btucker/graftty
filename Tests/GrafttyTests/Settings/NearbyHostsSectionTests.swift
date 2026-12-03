import AppKit
import SwiftUI
import Testing
@testable import Graftty

/// Hosts a section header in a real window, the way Settings does, where a
/// closed window keeps its panes mounted.
@Suite("Nearby hosts section in a window", .serialized)
@MainActor
struct NearbyHostsSectionTests {
    private final class Count { var closes = 0 }

    @Test("A section header hears that its window closed, though it stays mounted behind it")
    func aClosedWindowIsHeard() async throws {
        _ = NSApplication.shared
        let count = Count()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Form {
            Section { Text("Studio Mac") } header: { Text("Nearby").onHostWindowClose { count.closes += 1 } }
        }.formStyle(.grouped).frame(width: 320, height: 200))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(300))
        #expect(count.closes == 0)

        window.close()
        try await Task.sleep(for: .milliseconds(300))
        #expect(count.closes == 1)

        // Another window closing is not this one.
        let other = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 100, height: 100),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.orderFrontRegardless()
        other.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(count.closes == 1)
    }
}
