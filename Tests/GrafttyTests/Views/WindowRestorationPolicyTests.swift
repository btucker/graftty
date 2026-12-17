import AppKit
import Foundation
import GrafttyKit
import SwiftUI
import Testing
@testable import Graftty

@MainActor
@Suite("@spec PERF-1.81: When Graftty configures a macOS window (main workspace, file preview, Settings, Team Activity Log, or dictation hint panel), the application shall disable AppKit persistent UI restoration (`isRestorable == false`) and register `NSQuitAlwaysKeepsWindows` as `false` without affecting saved `WindowFrameTracker` frame restoration or frame-change tracking.")
struct WindowRestorationPolicyTests {
    @Test func mainWindowTrackerDisablesRestorationAndPreservesSavedFrameBehavior() {
        _ = NSApplication.shared
        let firstWindow = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        firstWindow.animationBehavior = .none
        firstWindow.isReleasedWhenClosed = false
        firstWindow.isRestorable = true
        defer { firstWindow.close() }

        let savedFrame: CGRect
        if let visible = NSScreen.screens.first?.visibleFrame {
            savedFrame = CGRect(
                x: visible.minX + 80,
                y: visible.minY + 80,
                width: min(800, max(300, visible.width - 160)),
                height: min(600, max(240, visible.height - 160))
            )
        } else {
            savedFrame = CGRect(x: 120, y: 120, width: 800, height: 600)
        }

        var reportedFrame: CGRect?
        let firstTracker = WindowFrameTracker.Coordinator(
            initialFrame: savedFrame,
            onFrameChange: { reportedFrame = $0 },
            debounceInterval: 1,
            onAttach: { _ in true }
        )

        firstTracker.attach(to: firstWindow)

        #expect(!firstWindow.isRestorable)
        #expect(firstWindow.tabbingMode == .disallowed)
        if WindowFrameTracker.Coordinator.frameIsVisibleOnAnyScreen(savedFrame) {
            #expect(firstWindow.frame == savedFrame)
        }

        // If SwiftUI re-enables restoration while presenting the window, key/main/occlusion
        // transitions immediately disable it again.
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ] {
            firstWindow.isRestorable = true
            NotificationCenter.default.post(name: name, object: firstWindow)
            #expect(!firstWindow.isRestorable)
        }

        let movedOrigin = NSPoint(x: firstWindow.frame.origin.x + 20, y: firstWindow.frame.origin.y + 20)
        firstWindow.setFrameOrigin(movedOrigin)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: firstWindow)
        let movedFrame = firstWindow.frame
        firstWindow.close()
        #expect(reportedFrame == movedFrame)

        // Additional workspace windows also opt out of restoration without
        // overwriting their AppKit-placed frame with the shared saved frame.
        let secondOrigin = CGRect(x: -10000, y: -10000, width: 520, height: 360)
        let secondWindow = NSWindow(
            contentRect: secondOrigin,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        secondWindow.animationBehavior = .none
        secondWindow.isReleasedWhenClosed = false
        secondWindow.isRestorable = true
        defer { secondWindow.close() }
        let initialSecondFrame = secondWindow.frame

        let secondTracker = WindowFrameTracker.Coordinator(
            initialFrame: savedFrame,
            onFrameChange: { _ in },
            debounceInterval: 1,
            onAttach: { _ in false }
        )
        secondTracker.attach(to: secondWindow)

        #expect(!secondWindow.isRestorable)
        #expect(secondWindow.frame == initialSecondFrame)
    }

    @Test func filePreviewWindowDisablesRestorationAndPreservesAutosaveName() throws {
        _ = NSApplication.shared
        let history = FilePreviewHistory()
        let windows = FilePreviewWindows(
            history: history,
            inline: ImagePreviewStore(),
            windowAnimationBehavior: .none
        )
        let path = "/tmp/graftty-preview-restorable-\(UUID().uuidString)"
        let autosaveName = "FilePreview-\(path)"
        defer {
            windows.closeAll()
            NSWindow.removeFrame(usingName: autosaveName)
        }

        let file = try FilePreviewFile(.init(filename: "preview.txt", bytes: Data("preview".utf8)))
        let entry = history.record(files: [file], pane: PaneSlotID(), worktreePath: path)
        windows.show(entry, activate: false)

        let window = try #require(windows.window(for: path))
        #expect(!window.isRestorable)
        #expect(window.frameAutosaveName == autosaveName)
    }

    @Test func dictationHintPanelDisablesRestoration() {
        _ = NSApplication.shared
        let panel = DictationHintPanel()
        #expect(!panel.isRestorable)
    }

    @Test func teamActivityLogWindowDisablesRestoration() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-team-log-restorable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 520, height: 400),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        defer {
            window.contentView = nil
            window.close()
        }

        let host = NSHostingView(rootView: TeamActivityLogWindow(
            rootDirectory: root,
            teamID: "team-restorable",
            teamName: "Team"
        ))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        #expect(!window.isRestorable)
    }

    @Test func settingsTabViewDisablesRestoration() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 520, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        defer {
            window.contentView = nil
            window.close()
        }

        let settingsView = TabView {
            Form { Text("General") }
                .settingsPaneSizing()
                .tabItem { Text("General") }
        }
        .disableWindowRestoration()

        let host = NSHostingView(rootView: settingsView)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        #expect(!window.isRestorable)
    }

    @Test func disableRestorationSkipsRedundantWritesAndReappliesIfReenabled() {
        _ = NSApplication.shared
        let window = RestorationSpyWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        window.restorableSetCount = 0

        WindowRestorationPolicy.disableRestoration(on: window)
        #expect(!window.isRestorable)
        #expect(window.restorableSetCount == 1)

        // Repeated calls when already false must not re-invoke the AppKit setter.
        WindowRestorationPolicy.disableRestoration(on: window)
        #expect(!window.isRestorable)
        #expect(window.restorableSetCount == 1)

        // If SwiftUI or AppKit re-enables restoration later, disable it again.
        window.isRestorable = true
        window.restorableSetCount = 0
        WindowRestorationPolicy.disableRestoration(on: window)
        #expect(!window.isRestorable)
        #expect(window.restorableSetCount == 1)
    }

    @Test func windowRestorationDisablerReappliesOnLifecycleTransitionsWithoutRedundantWrites() async {
        _ = NSApplication.shared
        let window = RestorationSpyWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        window.restorableSetCount = 0
        defer {
            window.contentView = nil
            window.close()
        }

        let host = NSHostingView(rootView: Text("Window").disableWindowRestoration())
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(!window.isRestorable)
        #expect(window.restorableSetCount == 1)

        // Verify the deferred next-main-queue-turn re-check clears restoration
        // if SwiftUI re-enables it during initial window presentation.
        window.isRestorable = true
        window.restorableSetCount = 0
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(!window.isRestorable)
        #expect(window.restorableSetCount == 1)

        let lifecycleNotifications: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ]

        // Notifications while already non-restorable must not re-invoke the AppKit setter.
        window.restorableSetCount = 0
        for name in lifecycleNotifications {
            NotificationCenter.default.post(name: name, object: window)
        }
        #expect(!window.isRestorable)
        #expect(window.restorableSetCount == 0)

        // If SwiftUI re-enables restoration later, each lifecycle notification disables it again.
        for name in lifecycleNotifications {
            window.isRestorable = true
            window.restorableSetCount = 0
            NotificationCenter.default.post(name: name, object: window)
            #expect(!window.isRestorable)
            #expect(window.restorableSetCount == 1)
        }
    }

    @Test func registersQuitAlwaysKeepsWindowsDefaultAsFalseAndSupportsSecureRestorableState() throws {
        let suiteName = "com.graftty.tests.window-restoration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        WindowRestorationPolicy.registerDefaults(in: defaults)

        let registration = defaults.volatileDomain(forName: UserDefaults.registrationDomain)
        #expect(registration[WindowRestorationPolicy.quitAlwaysKeepsWindowsKey] as? Bool == false)
        #expect(defaults.persistentDomain(forName: suiteName)?[WindowRestorationPolicy.quitAlwaysKeepsWindowsKey] == nil)
        #expect(WebAccessTerminationDelegate().applicationSupportsSecureRestorableState(NSApplication.shared))
    }
}

private final class RestorationSpyWindow: NSWindow {
    var restorableSetCount = 0

    override var isRestorable: Bool {
        didSet { restorableSetCount += 1 }
    }
}
