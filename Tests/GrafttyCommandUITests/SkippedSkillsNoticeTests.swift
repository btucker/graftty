#if os(macOS)
import AppKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct SkippedSkillsNoticeTests {
    @Test("@spec REMOTE-13.80: When runner setup reports skipped configuration, the application shall show the total and each item's full name and reason. While the iPhone setup sheet awaits acknowledgment, the application shall let the user scroll through all skipped items and keep Continue and Cancel reachable at every supported text size.", arguments: [1, 9])
    func showsCountAndFullDetails(count: Int) async throws {
        _ = NSApplication.shared
        let notice = SkippedSkillsNotice()
        let reason = "Cannot resolve skill path"
        let skipped = (0..<count).map { ClaudeProfileSkippedSkill(name: "tool-\($0)", reason: reason) }
        let pending = Task { await notice.acknowledge(skipped) }
        defer {
            pending.cancel()
            notice.dismiss()
        }

        let bounds = NSRect(x: -10000, y: -10000, width: 460, height: 240)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SkippedSkillsNoticeView(notice)
            .environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        let title = count == 1 ? "1 item skipped" : "\(count) items skipped"
        for _ in 0..<25 where !accessibilityContainsText(title, in: host) {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(accessibilityContainsText(title, in: host))
        #expect(accessibilityContainsText("tool-0 — \(reason)", in: host))
        #expect(accessibilityContainsText("Continue", in: host))
    }

    @Test("@spec REMOTE-13.87: When skipped skills include a destination skill collision and an overwrite handler is provided, SkippedSkillsNotice shall offer Overwrite Changed Skills, apply the overwrite, and continue once resolved.")
    func offersAndAppliesOverwriteForChangedSkillCollisions() async throws {
        let notice = SkippedSkillsNotice()
        var overwriteCalled = false
        let skipped = [ClaudeProfileSkippedSkill(name: "flower", reason: ClaudeProfileSkippedSkill.differentSkillReason)]
        let pending = Task {
            await notice.acknowledge(skipped) {
                overwriteCalled = true
                return []
            }
        }
        while notice.skills.isEmpty { await Task.yield() }
        #expect(notice.canOverwrite)
        await notice.overwrite()
        await pending.value
        #expect(overwriteCalled)
        #expect(notice.skills.isEmpty)
        #expect(!notice.canOverwrite)
    }
}
#endif
