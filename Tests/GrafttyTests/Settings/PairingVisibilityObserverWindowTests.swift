import AppKit
import SwiftUI
import Testing
@testable import Graftty

/// Hosts the observer in a real window behind a real tab view, the way
/// Settings does, so the wiring from AppKit to `PairingVisibility` is exercised.
@Suite("Pairing visibility observer in a window", .serialized)
@MainActor
struct PairingVisibilityObserverWindowTests {
    private final class Selection: ObservableObject { @Published var tab = 0 }

    private struct Tabs: View {
        @ObservedObject var selection: Selection
        let visibility: PairingVisibility
        var body: some View {
            TabView(selection: $selection.tab) {
                Text("General").tabItem { Text("General") }.tag(0)
                Text("Devices")
                    .background(PairingVisibilityObserver(visibility: visibility, isSelected: selection.tab == 1))
                    .tabItem { Text("Devices") }.tag(1)
            }
            .frame(width: 320, height: 200)
        }
    }

    private static func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    @Test("@spec REMOTE-34.19: When the Devices tab is selected in a window on screen, the application shall report the pane as accepting requests, and when another tab is selected or the window closes it shall report it as not accepting.")
    func followsTheSelectedTabAndTheWindow() async throws {
        _ = NSApplication.shared
        let selection = Selection()
        let visibility = PairingVisibility()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Tabs(selection: selection, visibility: visibility))
        window.orderFrontRegardless()
        try await Self.settle()
        // Another tab is selected: never accepting.
        #expect(!visibility.isVisible)

        selection.tab = 1
        try await Self.settle()
        // A test runner may have no visible screen or a locked one; then nothing may be accepted.
        let canBeSeen = window.occlusionState.contains(.visible) && !NSApp.isHidden
            && !PairingVisibilityObserver.screenIsLocked()
        #expect(visibility.isVisible == canBeSeen)
        print("PairingVisibilityObserverWindowTests: window can be seen = \(canBeSeen), accepting = \(visibility.isVisible)")

        selection.tab = 0
        try await Self.settle()
        #expect(!visibility.isVisible)

        selection.tab = 1
        try await Self.settle()
        #expect(visibility.isVisible == canBeSeen)
        window.close()
        try await Self.settle()
        #expect(!visibility.isVisible)
    }
}
