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
    @Test("@spec LAYOUT-2.289: When the sidebar width observer disappears, the application shall cancel any pending width write and retain the saved positive width.")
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

    @Test("trackSidebarWidth persists rendered width without publishing SidebarWidthKey")
    @MainActor
    func trackSidebarWidthPersistsWithoutPreferenceKey() async throws {
        _ = NSApplication.shared
        let model = DirectWidthFixture()
        model.isEnabled = false
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 100),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: DirectWidthObserverFixture(model: model))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        // While disabled, width is observed but not scheduled.
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.pendingWrite == nil)
        #expect(model.observedPreferenceWidth == 0)

        // Enabling later schedules the previously observed width without requiring another resize.
        model.isEnabled = true
        for _ in 0..<50 where model.pendingWrite == nil { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.pendingWrite != nil)
        #expect(model.observedPreferenceWidth == 0)
        #expect(model.savedWidth == 240)

        model.pendingWrite?()
        #expect(model.savedWidth == 320)

        // Resizing schedules a new debounced write; disappearing cancels it.
        model.pendingWrite = nil
        window.setContentSize(NSSize(width: 380, height: 100))
        for _ in 0..<50 where model.pendingWrite == nil { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.pendingWrite != nil)

        model.isVisible = false
        for _ in 0..<50 where model.pendingWrite != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.pendingWrite == nil)
        #expect(model.savedWidth == 320)
    }

    @MainActor
    private final class DirectWidthFixture: ObservableObject {
        @Published var isVisible = true
        @Published var isEnabled = true
        var savedWidth = 240.0
        var observedPreferenceWidth = 0.0
        var pendingWrite: (@MainActor () -> Void)?
    }

    private struct DirectWidthObserverFixture: View {
        @ObservedObject var model: DirectWidthFixture

        var body: some View {
            Group {
                if model.isVisible {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .trackSidebarWidth(
                            to: Binding(get: { model.savedWidth }, set: { model.savedWidth = $0 }),
                            when: model.isEnabled
                        )
                        .environment(\.sidebarWidthDebounce, SidebarWidthDebounce { write in
                            model.pendingWrite = write
                            return { model.pendingWrite = nil }
                        })
                }
            }
            .onPreferenceChange(SidebarWidthKey.self) { width in
                model.observedPreferenceWidth = width
            }
        }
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
