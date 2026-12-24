#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct SidebarMergeMarkerTests {
    @Test("@spec DIVERGE-1.9: While a worktree has an unfinished merge, the Mac and mobile sidebar rows shall draw the ahead and behind counts in the merge-conflict color and outline of a PR/MR badge, show a zero ahead count when there is nothing else to draw, and explain in hover or accessibility text that the merge must be committed or aborted.")
    func anUnfinishedMergeStylesTheCountsLikeAConflict() throws {
        let explanation = SidebarDivergenceGutter.mergeExplanation
        let merging = try rendered(ahead: 1, behind: 3, dirty: true, merging: true)
        #expect(merging.label == "↑1+ ↓3, \(explanation)")
        #expect(merging.conflictPixels > 0)
        let clean = try rendered(ahead: 0, behind: 0, dirty: false, merging: true)
        #expect(clean.label == "↑0, \(explanation)")
        #expect(clean.conflictPixels > 0)
        let ordinary = try rendered(ahead: 1, behind: 3, dirty: true, merging: false)
        #expect(ordinary.label == "↑1+ ↓3")
        #expect(ordinary.conflictPixels == 0)
    }

    /// What VoiceOver reads for the indicator, and how much of it is orange.
    private func rendered(ahead: Int, behind: Int, dirty: Bool, merging: Bool) throws -> (label: String?, conflictPixels: Int) {
        let host = NSHostingView(rootView: SidebarDivergenceGutter(ahead: ahead, behind: behind, hasUncommittedChanges: dirty,
            aheadColor: .gray, behindColor: .white, mergeInProgress: merging)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var orange = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                if c.redComponent - c.blueComponent > 0.4 { orange += 1 }
            }
        }
        return (text(of: host), orange)
    }

    /// SwiftUI's nodes answer these without declaring `NSAccessibilityProtocol`.
    private func text(of element: NSObject) -> String? {
        func value<T>(_ selector: String) -> T? {
            element.perform(NSSelectorFromString(selector))?.takeUnretainedValue() as? T
        }
        let children: [NSObject] = value("accessibilityChildren") ?? []
        if !children.isEmpty { return children.lazy.compactMap { text(of: $0) }.first }
        let label: String? = value("accessibilityLabel")
        return label ?? value("accessibilityValue")
    }
}
#endif
