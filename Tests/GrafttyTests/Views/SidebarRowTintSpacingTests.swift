import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

/// ImageRenderer substitutes a placeholder for native glass. Render the hosted
/// view at one pixel per point so the same samples work on Retina screens.
@MainActor
func renderSidebarCard(_ view: some View) async throws -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
        styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width),
        pixelsHigh: Int(host.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    return bitmap
}

@MainActor
struct SidebarRowTintSpacingTests {
    @Test("@spec LAYOUT-2.213: While a Needs you card is selected, the application shall highlight the whole card including the space beside its artwork and draw a contrasting outline that is absent from unselected cards.", arguments: [ColorScheme.dark, .light])
    func selectionCoversCard(scheme: ColorScheme) async throws {
        let theme = scheme == .dark ? GhosttyTheme.fallback : GhosttyTheme(core: .init(
            backgroundRGB: .init(r: 1, g: 1, b: 1), foregroundRGB: .init(r: 0, g: 0, b: 0)))
        let wash = WorktreeHeaderWash(emoji: "🟠", background: theme.sidebarBackground, isDark: theme.isDark)
        func render(selected: Bool) async throws -> NSBitmapImageRep {
            let card = MacWorktreeRowLayout(blocker: nil, needsAttention: true, wash: wash,
                menu: { _ in NSMenu() }, theme: theme, isActive: selected) {
                Color.gray
            } logos: {
                EmptyView()
            } heading: {
                Text("feature")
            } status: {
                SidebarWorktreeStatusTarget(status: .question("Merge main?", paneID: "a"),
                    secondary: .secondary, onCard: true, onOpen: {})
            }
            return try await renderSidebarCard(card.frame(width: 300).background(theme.sidebarBackground)
                .environment(\.colorScheme, scheme))
        }
        let selected = try await render(selected: true)
        let regular = try await render(selected: false)
        for x in [26, 270] {
            let active = try #require(selected.colorAt(x: x, y: 12)?.usingColorSpace(.sRGB))
            let idle = try #require(regular.colorAt(x: x, y: 12)?.usingColorSpace(.sRGB))
            let direction: CGFloat = theme.isDark ? 1 : -1
            #expect((active.redComponent - idle.redComponent) * direction > 0.04)
        }
        // Sample two points into the leading edge, clear of the glass hairline.
        let x = Int(SidebarWorktreeListStyle.contentInset) + 1
        func edgeContrast(_ bitmap: NSBitmapImageRep) throws -> CGFloat {
            let y = bitmap.pixelsHigh / 2
            let edge = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let fill = try #require(bitmap.colorAt(x: x + 5, y: y)?.usingColorSpace(.sRGB))
            return abs(edge.redComponent - fill.redComponent)
        }
        #expect(try edgeContrast(selected) > 0.3)
        #expect(try edgeContrast(regular) < 0.15)
    }

    @Test("@spec LAYOUT-2.214: While the sidebar lists worktrees with status lines, the application shall leave at least twice as much space between a status line and the next worktree's name as between a name and its own status line, so each row reads as one group.")
    func rowsReadAsSeparateGroups() async throws {
        let theme = GhosttyTheme.fallback
        func row(_ name: String) -> some View {
            let worktree = WorktreeEntry(path: "/repo/\(name)", branch: name, state: .running)
            return WorktreeBlock(worktree: worktree, repoID: UUID(), isActive: false, theme: theme, appState: .constant(AppState()),
                reorderingEnabled: false, onSelect: {}, menu: { _ in NSMenu() }) {
                WorktreeRow(entry: worktree, isActive: false, displayName: name, isMainCheckout: false,
                    theme: theme, stats: nil, baseRef: nil, prBadge: nil).frame(minHeight: 24)
            } status: {
                SidebarWorktreeStatusTarget(status: .whereWeAre("Typography checks passed", isUnread: true),
                    secondary: theme.sidebarSecondaryText, onOpen: {})
            }
        }
        // The spacing `ProjectWorktreeColumn` and the pinned pane put between rows.
        let view = VStack(alignment: .leading, spacing: 3) { row("first"); row("second") }
            .padding(10).frame(width: 300).background(Color.black).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = Double(bitmap.pixelsWide) / host.bounds.width
        // Right of the identity column, so only text counts.
        let textColumns = Int(60 * scale)..<bitmap.pixelsWide
        func hasInk(_ y: Int) -> Bool {
            textColumns.contains { x in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return c.redComponent + c.greenComponent + c.blueComponent > 0.3
            }
        }
        var gaps: [Double] = []
        var blank = 0
        var seenInk = false
        for y in 0..<bitmap.pixelsHigh {
            if hasInk(y) {
                if seenInk, blank > 0 { gaps.append(Double(blank) / scale) }
                seenInk = true
                blank = 0
            } else {
                blank += 1
            }
        }
        // First name, its status, second name, its status.
        try #require(gaps.count == 3, "gaps \(gaps)")
        #expect(gaps[1] >= 2 * gaps[0], "name to status \(gaps[0]), status to next name \(gaps[1])")
    }

    @Test("@spec LAYOUT-2.215: While the sidebar shows a worktree row, the application shall draw its name at no less than 80 percent of the theme foreground, and at full foreground when the row is selected, brighter than the status line beneath it.", arguments: [false, true])
    func namesStandOutFromTheirStatus(selected: Bool) async throws {
        let theme = GhosttyTheme.fallback
        let worktree = WorktreeEntry(path: "/repo/voice-mode", branch: "voice-mode", state: .running)
        let view = WorktreeBlock(worktree: worktree, repoID: UUID(), isActive: selected, theme: theme, appState: .constant(AppState()),
            reorderingEnabled: false, onSelect: {}, menu: { _ in NSMenu() }) {
            WorktreeRow(entry: worktree, isActive: selected, displayName: "voice-mode", isMainCheckout: false,
                theme: theme, stats: nil, baseRef: nil, prBadge: nil).frame(minHeight: 24)
        } status: {
            SidebarWorktreeStatusTarget(status: .whereWeAre("Rendered a demo", isUnread: true),
                secondary: theme.sidebarSecondaryText, onOpen: {})
        }
        .padding(10).frame(width: 300).background(Color.black).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = Double(bitmap.pixelsWide) / host.bounds.width
        let fg = try #require(NSColor(theme.foreground).usingColorSpace(.deviceRGB))
        let full = fg.redComponent + fg.greenComponent + fg.blueComponent
        func brightest(_ rows: Range<Int>) -> Double {
            var best = 0.0
            for y in rows { for x in Int(60 * scale)..<bitmap.pixelsWide {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                best = max(best, (c.redComponent + c.greenComponent + c.blueComponent) / full)
            } }
            return best
        }
        let middle = bitmap.pixelsHigh / 2
        let name = brightest(0..<middle)
        let status = brightest(middle..<bitmap.pixelsHigh)
        #expect(name >= (selected ? 0.97 : 0.78), "name \(name)")
        #expect(name > status + 0.15, "name \(name), status \(status)")
    }
}
