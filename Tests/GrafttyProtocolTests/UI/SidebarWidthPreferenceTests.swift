import Testing
import SwiftUI
@testable import GrafttyProtocol
#if os(macOS)
import AppKit
#endif

@Suite("SidebarWidthKey + persistSidebarWidth — shared sidebar width plumbing")
struct SidebarWidthPreferenceTests {

    @Test("reduce ignores zero candidates")
    func reduceIgnoresZero() {
        var value: Double = 240
        SidebarWidthKey.reduce(value: &value, nextValue: { 0 })
        #expect(value == 240)
    }

    @Test("reduce accepts non-zero candidates")
    func reduceAcceptsNonZero() {
        var value: Double = 240
        SidebarWidthKey.reduce(value: &value, nextValue: { 360 })
        #expect(value == 360)
    }

    @Test("reduce default value is zero")
    func defaultIsZero() {
        #expect(SidebarWidthKey.defaultValue == 0)
    }

    @Test("the timed debounce writes later, and never runs a superseded write")
    @MainActor
    func timedDebounceRunsOnlyUncancelledWritesLater() async throws {
        var writes: [Int] = []
        let debounce = SidebarWidthDebounce.after(.zero)
        let cancel = debounce.schedule { writes.append(1) }
        cancel()
        _ = debounce.schedule { writes.append(2) }
        #expect(writes.isEmpty)
        let deadline = ContinuousClock.now + .seconds(5)
        while writes.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(writes == [2])
    }

    #if os(macOS)
    @Test("@spec LAYOUT-2.281: When the sidebar width observer disappears, the application shall cancel any pending width write and retain the saved positive width.")
    @MainActor
    func disappearingSidebarCancelsPendingWrite() async throws {
        _ = NSApplication.shared
        let model = WidthFixture()
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 100),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: WidthObserverFixture(model: model))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<50 where model.pendingWrite == nil { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.pendingWrite != nil)

        model.isVisible = false
        for _ in 0..<50 where model.pendingWrite != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.pendingWrite == nil)
        model.pendingWrite?()
        #expect(model.savedWidth == 240)
    }

    @MainActor
    private final class WidthFixture: ObservableObject {
        @Published var isVisible = true
        var savedWidth = 240.0
        var pendingWrite: (@MainActor () -> Void)?
    }

    private struct WidthObserverFixture: View {
        @ObservedObject var model: WidthFixture

        var body: some View {
            if model.isVisible {
                Color.clear.preference(key: SidebarWidthKey.self, value: 360)
                    .persistSidebarWidth(to: Binding(get: { model.savedWidth }, set: { model.savedWidth = $0 }))
                    .environment(\.sidebarWidthDebounce, SidebarWidthDebounce { write in
                        model.pendingWrite = write
                        return { model.pendingWrite = nil }
                    })
            }
        }
    }
    #endif
}
