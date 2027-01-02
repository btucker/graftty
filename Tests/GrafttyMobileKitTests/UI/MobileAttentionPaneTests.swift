#if canImport(UIKit)
import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import Testing
import UIKit
@testable import GrafttyMobileKit

@Suite("Mobile worktree reports")
@MainActor
struct MobileAttentionPaneTests {
    @Test("@spec IOS-13.53: When the user touches and holds a linked worktree row or pinned tile on mobile, the application shall offer Pin Worktree for an unpinned worktree on disk or Unpin Worktree for a pinned one, unless creation or deletion is in progress.")
    func worktreePinMenu() {
        var requests: [Bool] = []
        func menu(pinned: Bool, main: Bool = false, state: WorktreeWireState = .running,
                  repositoryID: String? = "/repo") -> MobileWorktreeRowMenu {
            let row = WorktreePanes(path: "/repo/task", displayName: "task", repoDisplayName: "repo",
                repositoryID: repositoryID, displayBranch: "task", state: state, isMainCheckout: main,
                prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                sidebar: .init(id: "task", projectID: "project", isPinned: pinned))
            return MobileWorktreeRowMenu(context: SidebarWorktreeContext(worktree: row),
                onReport: {}, onDismiss: {}, onSetPinned: { requests.append($0) })
        }

        let temporary = menu(pinned: false)
        #expect(temporary.actions == [.showReport, .pin])
        temporary.perform(.pin)
        let tile = menu(pinned: true)
        #expect(tile.actions == [.showReport, .unpin])
        tile.perform(.unpin)
        #expect(requests == [true, false])
        #expect(menu(pinned: false, state: .closed).actions.contains(.pin))
        #expect(menu(pinned: true, state: .stale).actions.contains(.unpin))
        #expect(menu(pinned: false, state: .stale).actions == [.showReport])
        #expect(menu(pinned: true, main: true).actions == [.showReport])
        #expect(menu(pinned: false, state: .creating).actions == [.showReport])
        #expect(menu(pinned: true, state: .deleting).actions == [.showReport])
        #expect(menu(pinned: false, repositoryID: nil).actions == [.showReport])
    }

    @Test func autoTrackMenuFollowsTheHost() {
        func menu(isAutoTracked: Bool?, onSet: @escaping (Bool) -> Void = { _ in }) -> MobileWorktreeRowMenu {
            var sidebar = SidebarWorktreeMetadata(id: "task", projectID: "project", isPinned: true)
            sidebar.isAutoTracked = isAutoTracked
            let row = WorktreePanes(path: "/repo/task", displayName: "task", repoDisplayName: "repo",
                repositoryID: "/repo", displayBranch: "task", state: .running, isMainCheckout: false,
                prBadge: nil, stats: nil, attentionText: nil, layout: nil, sidebar: sidebar)
            return MobileWorktreeRowMenu(context: SidebarWorktreeContext(worktree: row),
                onReport: {}, onDismiss: {}, onSetAutoTrack: onSet)
        }
        #expect(menu(isAutoTracked: nil).actions == [.showReport])
        #expect(menu(isAutoTracked: false).actions == [.showReport, .autoTrack])
        var requests: [Bool] = []
        menu(isAutoTracked: false) { requests.append($0) }.perform(.autoTrack)
        menu(isAutoTracked: true) { requests.append($0) }.perform(.autoTrack)
        #expect(requests == [true, false])
    }

    private func waitingRow(failed: Bool, merged: Bool = false) -> WorktreePanes {
        var watch = WorktreeBlocker(reason: "Waiting for the Linux matrix", interval: 300, now: .now)
        watch.lastChecked = Date().addingTimeInterval(-180)
        watch.result = "4 of 6 jobs passed"
        watch.failure = failed ? "Forge unavailable" : nil
        var metadata = SidebarWorktreeMetadata(id: "ci", projectID: "project", emoji: "🛰️")
        metadata.queue = .blocked(watch)
        return WorktreePanes(path: "/repo/ci", displayName: "ci-watch", repoDisplayName: "graftty",
            displayBranch: "ci", state: .running, isMainCheckout: false,
            prBadge: merged ? .init(number: 1234, state: .merged, checks: .success,
                url: URL(string: "https://github.com/btucker/graftty/pull/1234")!) : nil,
            stats: nil, attentionText: nil, layout: nil, sidebar: metadata,
            agents: failed ? [.init(id: "review", name: "Review", provider: "codex", status: "failed", sessionName: nil)] : nil)
    }

    @Test("@spec IOS-13.45: While a Blocked row shows a wait and a distinct check result at the default text size without extra controls, the application shall fit it in 72 points on both iPad and iPhone.", arguments: [true, false])
    func passiveWaitStaysCompact(sidebar: Bool) {
        let row = waitingRow(failed: false)
        let card = WorktreeBlock(worktree: row, theme: nil, isActive: false, isOpening: false,
            isSidebar: sidebar, context: SidebarWorktreeContext(worktree: row), onSelect: {}, onReport: {})
            .dynamicTypeSize(.large)
        let size = UIHostingController(rootView: card).sizeThatFits(in: CGSize(width: sidebar ? 210 : 360, height: 240))
        #expect(size.height <= 72)
    }

    @Test("@spec IOS-13.41: While mobile shows a blocked worktree row, the application shall show the last verified check beside the heading or beneath it on narrow screens, the waiting condition aligned below the name, and any check failure or latest result on a separate line.", arguments: [true, false])
    func blockedConditionAlignsWithTitle(sidebar: Bool) async throws {
        let row = waitingRow(failed: sidebar, merged: sidebar)
        let width: CGFloat = sidebar ? 210 : 360
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 180))
        let host = UIHostingController(rootView: WorktreeBlock(worktree: row, theme: nil, isActive: false,
            isOpening: false, isSidebar: sidebar, context: SidebarWorktreeContext(worktree: row),
            onSelect: {}, onReport: {}, onRemove: {}).frame(width: width)
            .accessibilityElement(children: .contain).environment(\.accessibilityEnabled, true))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var frames: [String: CGRect] = [:]
        let result = sidebar ? "Check failed · Forge unavailable" : "4 of 6 jobs passed"
        for _ in 0..<100 {
            host.view.layoutIfNeeded()
            for object in accessibilityObjects(in: host.view) {
                if let label = object.accessibilityLabel { frames[label] = object.accessibilityFrame }
            }
            if frames[result] != nil && frames[row.displayName] != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let name = try #require(frames[row.displayName])
        let age = try #require(frames["Last checked 3m ago"])
        let reason = try #require(frames["Waiting for the Linux matrix"])
        let echo = try #require(frames[result])
        if sidebar {
            #expect(frames.keys.contains { $0.contains("Review · Failed") })
            #expect(name.width > 30)
            #expect(age.minY >= name.maxY - 1)
        } else {
            #expect(age.minX >= name.maxX - 1)
            #expect(abs(age.midY - name.midY) < 5)
        }
        #expect(abs(reason.minX - name.minX) < 2)
        #expect(reason.minY >= name.maxY - 1)
        #expect(echo.minY >= reason.maxY - 1)
    }

    @Test("@spec IOS-13.42: When a search matches a blocked worktree’s condition or latest check message, the application shall include that worktree in the results.")
    func searchesBlockedRows() {
        let normal = SidebarWorktreeContext(worktree: waitingRow(failed: false))
        #expect(normal.matches(query: "linux MATRIX"))
        #expect(normal.matches(query: "6 jobs"))
        #expect(!normal.matches(query: "unavailable"))
        let failed = SidebarWorktreeContext(worktree: waitingRow(failed: true))
        #expect(failed.matches(query: "Forge unavailable"))
    }

    @Test("@spec IOS-13.38: While a mobile worktree needs attention, the application shall place large artwork at the trailing edge of an icon-tinted Liquid Glass card and keep the name and summary on the leading side.", arguments: [true, false])
    func attentionArtworkTrailsTheText(sidebar: Bool) throws {
        let bounds = try drawingBounds(attention: true, sidebar: sidebar)
        #expect(bounds.minX > 180)
        #expect(bounds.width >= 90)
        #expect(bounds.height >= 65)
    }

    @Test("Removal controls share the card height with the drawing", arguments: [true, false])
    func mergedAttentionCardStaysCompact(sidebar: Bool) throws {
        let bounds = try drawingBounds(attention: true, sidebar: sidebar, merged: true)
        #expect((74...82).contains(bounds.width))
        #expect(bounds.maxX <= 316)
    }

    @Test("@spec IOS-13.39: While a mobile worktree appears in Recent, the application shall show its drawing at full opacity to the left of its name, sized to 42 by 28 points in the iPad sidebar and 46 by 31 points in the phone list.", arguments: [true, false])
    func recentArtworkIsCompactAndOpaque(sidebar: Bool) throws {
        let bounds = try drawingBounds(attention: false, sidebar: sidebar)
        #expect(bounds.minX < 16)
        #expect(abs(bounds.width - (sidebar ? 42 : 46)) <= 1)
        #expect(abs(bounds.height - (sidebar ? 28 : 31)) <= 1)
    }

    @Test("In the narrowest split the drawing leaves two thirds of the card for text")
    func narrowSplitReservesSpaceForText() throws {
        let bounds = try drawingBounds(attention: true, sidebar: true, width: 210)
        #expect(bounds.minX >= 140)
        #expect(bounds.width >= 60)
    }

    /// Draws a view straight into the kind of bitmap these tests inspect.
    /// `ImageRenderer.cgImage` draws on the GPU instead. On a slow machine,
    /// building the GPU's pipelines outlasts the renderer's wait and the picture
    /// comes out wrong.
    private func bitmap(of content: some View) -> CGContext? {
        var bitmap: CGContext?
        ImageRenderer(content: content).render(rasterizationScale: 1) { size, draw in
            let width = Int(size.width.rounded(.up))
            let height = Int(size.height.rounded(.up))
            guard let context = CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            draw(context)
            context.flush()
            bitmap = context
        }
        return bitmap
    }

    private static var hasDrawnACard = false

    // A saturated marker distinguishes the drawing from its translucent wash.
    private func drawingBounds(attention: Bool, sidebar: Bool, width: CGFloat = 320, merged: Bool = false) throws -> CGRect {
        let marker = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 64)).pngData { ctx in
            UIColor.magenta.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        }
        var metadata = SidebarWorktreeMetadata(id: "demo", projectID: "project",
            unseenAgentStop: attention ? worktree().sidebar?.unseenAgentStop : nil)
        metadata.drawingRevision = "magenta"
        let row = WorktreePanes(path: "/demo", displayName: "demo", repoDisplayName: "App",
            displayBranch: "demo", state: .running, isMainCheckout: false,
            prBadge: merged ? waitingRow(failed: false, merged: true).prBadge : nil, stats: nil,
            attentionText: nil, layout: nil, sidebar: metadata)
        func render() -> CGContext? {
            bitmap(of: WorktreeBlock(worktree: row, projectIconData: marker,
                theme: nil, isActive: false, isOpening: false, isSidebar: sidebar,
                context: SidebarWorktreeContext(worktree: row), onSelect: {}, onReport: {}, onRemove: {})
                .frame(width: width).background(.black).environment(\.colorScheme, .dark).dynamicTypeSize(.large))
        }
        // The first card a process draws also builds the graphics pipeline. On a
        // slow machine its picture then times out and is left blank, so draw
        // one card before measuring.
        if !Self.hasDrawnACard {
            _ = render()
            Self.hasDrawnACard = true
        }
        let pixels = try #require(render())
        if merged { #expect(pixels.height <= 100) }
        let bytes = try #require(pixels.data).assumingMemoryBound(to: UInt8.self)
        var bounds = CGRect.null
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let i = y * pixels.bytesPerRow + x * 4
                if bytes[i] > 240 && bytes[i + 1] < 15 && bytes[i + 2] > 240 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
        try #require(!bounds.isNull)
        return bounds
    }

    /// Pins mobile's per-platform parameters to the shared sidebar row views
    /// (the Mac's are pinned in PaneTitleRowPortsTests).
    @Test("Mobile divergence ahead colour is the 45% sidebar secondary text, or system secondary without a theme")
    func mobileDivergenceAheadColor() {
        #expect(DivergenceGutter.aheadColor(.fallback) == GhosttyThemeColors.fallback.sidebarSecondaryText)
        #expect(DivergenceGutter.aheadColor(nil) == .secondary)
    }

    @Test("@spec IOS-13.11: While a worktree is open on mobile, the application shall show how far it is ahead of and behind its base in the workspace.")
    func openWorktreeCarriesDivergence() {
        func worktree(_ stats: WorktreeWireStats?) -> WorktreePanes {
            WorktreePanes(path: "/w", displayName: "w", repoDisplayName: "r", displayBranch: "w", state: .running, isMainCheckout: false,
                          prBadge: nil, stats: stats, attentionText: nil, layout: nil)
        }
        func text(_ stats: WorktreeWireStats?) -> String? {
            let row = worktree(stats)
            return IPadWorktreeSubtitle.text(for: row, context: SidebarWorktreeContext(worktree: row))
        }
        #expect(text(WorktreeWireStats(ahead: 3, behind: 1, hasUncommittedChanges: true, baseRef: nil)) == "↑3+ ↓1")
        #expect(text(WorktreeWireStats(ahead: 0, behind: 2, hasUncommittedChanges: false, baseRef: nil)) == "↓2")
        #expect(text(WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil)) == nil)
        // DIVERGE-1.9: a subtitle can't carry the conflict styling, so it shows the same plain counts.
        #expect(text(WorktreeWireStats(ahead: 0, behind: 2, hasUncommittedChanges: true, baseRef: nil, mergeInProgress: true)) == "↑0+ ↓2")
        #expect(text(WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil, mergeInProgress: true)) == "↑0")
    }

    @Test("@spec IPAD-1.39: While an iPad workspace is visible on iPadOS 26, the application shall leave the worktree's purpose out of the navigation subtitle, because the sidebar's purpose block shows it.")
    func theSubtitleLeavesThePurposeToTheSidebar() {
        let brief = WorktreeBrief(recap: .init(update: .init(purpose: .init(title: "Design sprint", context: "Why it matters."),
                                                              now: .init(summary: "Working."))), at: Date(timeIntervalSinceReferenceDate: 1))
        let row = WorktreePanes(path: "/w", displayName: "w", repoDisplayName: "r", displayBranch: "w", state: .running, isMainCheckout: false,
                                prBadge: nil, stats: WorktreeWireStats(ahead: 2, behind: 0, hasUncommittedChanges: false, baseRef: nil),
                                attentionText: nil, layout: nil, sidebar: .init(id: "/w", projectID: "/r", brief: brief))
        #expect(IPadWorktreeSubtitle.text(for: row, context: SidebarWorktreeContext(worktree: row)) == "↑2")
    }

    @Test("@spec IOS-4.76: While the feed has not yet reported a terminal's host live, the application shall keep the rows the terminal opened with, and once it has, show no rows while the host is unreachable.")
    func terminalKeepsItsOpeningRowsUntilTheFeedReportsTheHost() {
        let seeded = [WorktreePanes(path: "/repo/app", displayName: "app", repoDisplayName: "repo", displayBranch: "app",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)]
        var shown = seeded, reported = false
        func apply(_ reading: SingleSessionView.HostRowsReading) {
            (shown, reported) = SingleSessionView.hostRows(after: reading, current: shown, hostReported: reported)
        }
        apply(.init(isLive: false, rows: []))
        #expect(shown == seeded)
        apply(.init(isLive: true, rows: []))
        #expect(shown.isEmpty)
        apply(.init(isLive: true, rows: seeded))
        #expect(shown == seeded)
        apply(.init(isLive: false, rows: []))
        #expect(shown.isEmpty)
    }

    @Test("@spec IPAD-1.40: While an iPad stage pane has no header and its controls are in the toolbar, the application shall reserve no row above the pane, so the stage starts level with the sidebar column.")
    func aLonePaneReservesNoHeaderRow() {
        #expect(SingleSessionView.embeddedHeaderRowHeight(hasHeader: false, exportsControls: true) == 0)
        #expect(SingleSessionView.embeddedHeaderRowHeight(hasHeader: true, exportsControls: true) == 44)
        #expect(SingleSessionView.embeddedHeaderRowHeight(hasHeader: false, exportsControls: false) == 44)
    }

    @Test func identityHeaderLeavesNoGapWithoutABadgeOrDivergence() {
        func worktree(_ stats: WorktreeWireStats?) -> WorktreePanes {
            WorktreePanes(path: "/w", displayName: "w", repoDisplayName: "r", displayBranch: "w", state: .running, isMainCheckout: false,
                          prBadge: nil, stats: stats, attentionText: nil, layout: nil)
        }
        let available = CGSize(width: 390, height: 600)
        func height(_ stats: WorktreeWireStats?) -> CGFloat {
            UIHostingController(rootView: MobileWorktreeIdentityHeader(worktree: worktree(stats), purpose: nil, theme: .fallback))
                .sizeThatFits(in: available).height
        }
        let stats = WorktreeWireStats(ahead: 3, behind: 1, hasUncommittedChanges: false, baseRef: nil)
        let gutter = UIHostingController(rootView: DivergenceGutter(stats: stats, theme: .fallback)).sizeThatFits(in: available).height
        // The row's own top padding comes and goes with the row, not just its content.
        #expect(height(stats) - height(nil) >= gutter + 2)
        #expect(height(WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil)) == height(nil))
    }

    @Test("@spec IOS-9.14: While a mobile worktree identity is displayed at a narrow width, the application shall keep its name on one line and retain space for the information button.", arguments: [320.0, 393.0, 540.0])
    func longNamesDoNotInflateRows(width: Double) {
        func size(name: String) -> CGSize {
            let row = WorktreePanes(path: "/repo/feature", displayName: name, repoDisplayName: "graftty",
                displayBranch: name, state: .closed, isMainCheckout: false,
                prBadge: .init(number: 405, state: .open, checks: .success,
                    url: URL(string: "https://github.com/btucker/graftty/pull/405")!),
                stats: .init(ahead: 12, behind: 25, hasUncommittedChanges: true, baseRef: "main"),
                attentionText: nil, layout: nil)
            let hosted = UIHostingController(rootView: WorktreeBlock(worktree: row,
                theme: nil, isActive: false, isOpening: false,
                context: SidebarWorktreeContext(worktree: row),
                onSelect: {}, onReport: {}))
            return hosted.sizeThatFits(in: CGSize(width: width, height: 600))
        }
        let short = size(name: "feature")
        let long = size(name: "merge-recent-activity-attention-and-unified-worktree-reports")
        // Layout rounds to whole device pixels, which can add a fraction of a point.
        #expect(long.width <= width + 0.5)
        #expect(long.height == short.height)
        #expect(long.height >= 44)
    }

    @Test("@spec IOS-13.19: While a terminal is open, the application shall show no activity indicator beside the agent's name, because the terminal itself shows whether the agent is working.")
    func agentPillShowsNoSpinner() async throws {
        let row = WorktreePanes(path: "/repo/emoji-clarify", displayName: "emoji-clarify", repoDisplayName: "graftty",
            displayBranch: "emoji-clarify", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "agent", title: "Worktree emoji selection", attentionText: nil, isBusy: true, attentionSource: nil),
            agents: [.init(id: "a", name: "Claude", provider: "claude", status: "running", sessionName: "agent")])
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
        let host = UIHostingController(rootView: CompactAgentBar(worktree: row, session: "agent").frame(width: 390))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()
        // The pill drew its name; a spinner, when present, mounts with it.
        #expect(host.sizeThatFits(in: CGSize(width: 390, height: 120)).width > 100)
        #expect(!accessibilityObjects(in: host.view).contains { $0 is UIActivityIndicatorView })
    }

    @Test("@spec IOS-13.34: While the phone shows one agent on stage and an offstage agent asks for user input outside the request assigned to the stage's banner, the application shall show a chip naming the offstage agent. When the user taps the chip, the application shall put that agent on stage.")
    func askingChipNamesAnotherAgent() {
        func leaf(_ session: String, asks: Bool) -> PaneLayoutNode {
            .leaf(sessionName: session, title: session, attentionText: asks ? "Keep the strip?" : nil, isBusy: !asks,
                  attentionSource: asks ? .agentStop : nil)
        }
        let layout: PaneLayoutNode = .split(direction: .horizontal, ratio: 0.5, left: leaf("lead", asks: false),
            right: .split(direction: .vertical, ratio: 0.5, left: leaf("review", asks: true), right: leaf("tests", asks: true)))
        let row = WorktreePanes(path: "/repo/chip", displayName: "chip", repoDisplayName: "graftty",
            displayBranch: "chip", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: layout,
            agents: ["lead", "review", "tests"].map { .init(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0) })
        let context = SidebarWorktreeContext(worktree: row)
        let asking = ["review", "tests"].filter { context.needsInput(session: $0) }
        let uncovered = asking.filter { !(context.question != nil && context.questionPaneID == $0) }
        #expect(!asking.isEmpty)
        #expect(CompactAgentBar.askingChip(worktree: row, context: context, session: "lead")?.session == uncovered.first)
        #expect(CompactAgentBar.askingChip(worktree: row, context: SidebarWorktreeContext(worktree: row), session: "lead")?.session != "lead")
    }

    @Test("@spec IOS-13.18: While a mobile worktree row offers to remove a merged worktree, the application shall keep the row as tall as it is without that button.")
    func removeButtonDoesNotInflateTheRow() {
        let row = WorktreePanes(path: "/repo/emoji-clarify", displayName: "emoji-clarify", repoDisplayName: "graftty",
            displayBranch: "emoji-clarify", state: .running, isMainCheckout: false,
            prBadge: .init(number: 833, state: .merged, checks: .success,
                url: URL(string: "https://github.com/btucker/graftty/pull/833")!),
            stats: nil, attentionText: nil, layout: nil)
        func height(onRemove: (() -> Void)?) -> CGFloat {
            UIHostingController(rootView: WorktreeBlock(worktree: row, theme: nil, isActive: false, isOpening: false,
                context: SidebarWorktreeContext(worktree: row), onSelect: {}, eyebrow: "graftty",
                onReport: {}, onRemove: onRemove)).sizeThatFits(in: CGSize(width: 390, height: 600)).height
        }
        #expect(height(onRemove: {}) == height(onRemove: nil))
    }

    @Test("@spec IOS-13.28: While a mobile worktree row offers removal, the application shall center the trash icon in the recessed corner on Needs you cards and align it to the trailing edge on other rows.", arguments: [true, false])
    func removeGlyphSitsAtTheTrailingEdge(onCard: Bool) throws {
        let row = WorktreePanes(path: "/repo/done", displayName: "done", repoDisplayName: "graftty",
            displayBranch: "done", state: .running, isMainCheckout: false,
            prBadge: .init(number: 833, state: .merged, checks: .success,
                url: URL(string: "https://github.com/btucker/graftty/pull/833")!),
            stats: nil, attentionText: nil, layout: nil)
        let width = 390
        let card = WorktreeBlock(worktree: row, theme: nil, isActive: false, isOpening: false,
            inNeedsYou: onCard, context: SidebarWorktreeContext(worktree: row), onSelect: {}, onReport: {}, onRemove: {})
            .frame(width: CGFloat(width)).background(Color.white).environment(\.colorScheme, .light)
        let image = try #require(bitmap(of: card)?.makeImage())
        let inset = onCard ? 0 : Int(SidebarWorktreeListStyle.contentInset)
        let button = try #require(image.cropping(to: CGRect(x: width - 44 - inset, y: onCard ? 8 : 0,
                                                            width: 44, height: onCard ? 24 : image.height)))
        let pixels = try #require(CGContext(data: nil, width: button.width, height: button.height, bitsPerComponent: 8,
            bytesPerRow: button.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        pixels.draw(button, in: CGRect(x: 0, y: 0, width: button.width, height: button.height))
        let bytes = try #require(pixels.data).assumingMemoryBound(to: UInt8.self)
        let ink = (0..<button.width).filter { column in
            (0..<button.height).contains { bytes[$0 * pixels.bytesPerRow + column * 4] < 190 }
        }
        let last = try #require(ink.last)
        if onCard {
            let first = try #require(ink.first)
            #expect(abs((first + last) / 2 - 22) <= 2)
            #expect(last - first < 26)
        } else {
            #expect(last >= button.width - 4)
        }
    }

    @Test("@spec IOS-13.15: While the Projects screen lists worktrees needing the user for something other than a question, the application shall name each one's project on its own line above the worktree, so a long worktree name can't crowd it out.")
    func projectNameSitsAboveALongWorktreeName() async throws {
        let row = WorktreePanes(path: "/repo/long", displayName: "merge-recent-activity-attention-and-unified-worktree-reports",
            repoDisplayName: "graftty", displayBranch: "long", state: .running, isMainCheckout: false,
            prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.rootViewController = UIHostingController(rootView: WorktreeBlock(worktree: row, theme: nil, isActive: false, isOpening: false,
            context: SidebarWorktreeContext(worktree: row), onSelect: {}, eyebrow: "selkie · mini", onReport: {})
            .frame(width: 320).accessibilityElement(children: .contain).environment(\.accessibilityEnabled, true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var labels: [String: CGRect] = [:]
        for _ in 0..<100 {
            window.rootViewController?.view.layoutIfNeeded()
            labels = [:]
            for object in accessibilityObjects(in: window.rootViewController!.view) {
                if let label = object.accessibilityLabel { labels[label] = object.accessibilityFrame }
            }
            if labels["selkie · mini"] != nil, labels[row.displayName] != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let eyebrow = try #require(labels["selkie · mini"])
        let name = try #require(labels[row.displayName])
        #expect(eyebrow.maxY <= name.minY + 1)
        #expect(eyebrow.width > 40)
    }

    @Test("@spec IOS-13.12: While a mobile worktree list shows a row, the application shall preserve the name’s letter case, align any PR number beside the name on the same line, and show no time except the last check in Blocked.",
          arguments: [PRInfo.Checks.success, .pending])
    func rowShowsItsNameThenItsPRAndNoTime(checks: PRInfo.Checks) async throws {
        let time = Date().addingTimeInterval(-300)
        let row = WorktreePanes(path: "/repo/Fix-Row", displayName: "Fix-Row", repoDisplayName: "graftty",
            displayBranch: "Fix-Row", state: .running, isMainCheckout: false,
            prBadge: .init(number: 405, state: .open, checks: checks,
                url: URL(string: "https://github.com/btucker/graftty/pull/405")!),
            stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "Fix-Row", projectID: "graftty", activityTime: time.timeIntervalSinceReferenceDate))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 100))
        window.rootViewController = UIHostingController(rootView: WorktreeBlock(worktree: row, theme: nil,
            isActive: false, isOpening: false, context: SidebarWorktreeContext(worktree: row), onSelect: {}, onReport: {})
            .frame(width: 360).accessibilityElement(children: .contain).environment(\.accessibilityEnabled, true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var labels: [String: CGRect] = [:]
        for _ in 0..<100 {
            window.rootViewController?.view.layoutIfNeeded()
            labels = [:]
            for object in accessibilityObjects(in: window.rootViewController!.view) {
                if let label = object.accessibilityLabel { labels[label] = object.accessibilityFrame }
            }
            if labels["Fix-Row"] != nil, labels.keys.contains(where: { $0.contains("405") }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let name = try #require(labels["Fix-Row"])
        let badge = try #require(labels.first { $0.key.contains("405") }?.value)
        #expect(name.maxX <= badge.minX)
        #expect(abs(name.midY - badge.midY) < 3)
        #expect(!labels.keys.contains(time.formatted(.relative(presentation: .named))))
        #expect(!labels.keys.contains("5m"))
    }

    /// IOS-13.8: an ask card states its time, and with no known time shows none.
    @Test("@spec IOS-13.43: While All Projects shows a question in Needs you, the application shall include the worktree heading and question alongside its artwork, retaining the age, catch-up, Explain more and Open controls.")
    func askCardShowsItsTimeOnlyWhenKnown() async throws {
        let asked = worktree()
        let context = SidebarNavigationState(prefix: "mobile-ask-time.\(UUID())").worktreeContext(asked)
        let card = try #require(AttentionAskCard(context: context))
        let row = try #require(MergedWorktreeList.build(rows: [asked], availability: { _ in .reachable },
                                                        projectIsOnSeveralHosts: false).temporary.first)
        func labels(time: Date?) async throws -> [String] {
            let deck = MobileAskDeck(entries: [.init(row: row, context: context, card: card, source: "graftty", time: time)],
                                     onExplain: { _ in }, onOpen: { _, _ in }, onDismiss: { _ in })
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            window.rootViewController = UIHostingController(rootView: deck.frame(width: 390)
                .accessibilityElement(children: .contain).environment(\.accessibilityEnabled, true))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            var labels: [String] = []
            for _ in 0..<100 {
                window.rootViewController?.view.layoutIfNeeded()
                labels = accessibilityObjects(in: window.rootViewController!.view).compactMap(\.accessibilityLabel)
                if labels.contains(where: { $0.contains(card.question) }) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            return labels
        }
        let timed = try await labels(time: Date().addingTimeInterval(-300))
        #expect(timed.contains(asked.displayName))
        #expect(timed.contains("Explain more"))
        #expect(timed.contains("Open"))
        #expect(timed.contains { $0.contains(card.question) })
        #expect(timed.contains { $0.contains("5m") })
        let timeless = try await labels(time: nil)
        #expect(timeless.contains { $0.contains(card.question) })
        #expect(!timeless.contains { $0.contains("5m") })
    }

    @Test("@spec IOS-9.13: When the user taps a mobile worktree's information button, the application shall show its report without selecting the worktree or acknowledging its request; the button shall provide a 44-point touch target.")
    func informationButtonOnlyPreviewsReport() {
        let navigation = SidebarNavigationState(prefix: "mobile-info.\(UUID())")
        let context = navigation.worktreeContext(worktree())
        var reportShown = false
        let button = MobileWorktreeReportButton(worktreeName: "push", onReport: { reportShown = true })
        button.activate()
        #expect(reportShown)
        #expect(!navigation.hasViewed(context.item))
        #expect(navigation.selectedProjectID == nil)
        let hosted = UIHostingController(rootView: button)
        let size = hosted.sizeThatFits(in: CGSize(width: 320, height: 640))
        #expect(size.width >= 44 && size.height >= 44)
    }

    @Test("@spec IOS-4.33: When a paired Mac sends a stopped-agent recap, GrafttyMobile shall display its full report in a presentation that fits a compact iPhone width.")
    func recapFitsPhoneReport() {
        let context = SidebarNavigationState(prefix: "mobile-report.\(UUID())").worktreeContext(worktree())
        let controller = UIHostingController(rootView: MobileWorktreeReportContent(context: context,
            onOpen: { true }, onDismiss: {}, onClose: {}))
        let size = controller.sizeThatFits(in: CGSize(width: 320, height: 640))
        #expect(size.width > 0 && size.width <= 320)
        #expect(size.height > 0 && size.height <= 640)
    }

    @Test("@spec LAYOUT-2.141: When a mobile worktree row is touched and held, the application shall show a menu offering its report, and Dismiss Request while it needs the user, without selecting the worktree, acknowledging its request, or firing its terminal tap action.")
    func holdOffersReportAndDismissal() {
        let navigation = SidebarNavigationState(prefix: "mobile-hold.\(UUID())")
        let row = worktree()
        let context = navigation.worktreeContext(row)
        var selected = false
        var reportShown = false
        func menu(_ context: SidebarWorktreeContext) -> MobileWorktreeRowMenu {
            MobileWorktreeRowMenu(context: context, onReport: { reportShown = true },
                                  onDismiss: { navigation.dismissRequest(in: context) })
        }
        let target = MobileWorktreeReportTarget(onOpen: {
            selected = true
            navigation.opened(context.item)
        }, onReport: { reportShown = true }) { Text("Worktree") }
        #expect(menu(context).actions == [.dismissRequest, .showReport])
        menu(context).perform(.showReport)
        #expect(reportShown)
        #expect(!navigation.hasViewed(context.item))
        target.open()
        #expect(selected)
        #expect(navigation.hasViewed(context.item))
        selected = false
        menu(context).perform(.dismissRequest)
        #expect(menu(navigation.worktreeContext(row)).actions == [.showReport])
        #expect(!selected)
    }

    @Test("@spec LAYOUT-2.320: When a mobile worktree row or pinned tile has other directly paired hosts available, touching and holding it shall offer a Move Worktree to menu alongside its existing actions.")
    func holdOffersMoveWorktreeMenuWhenTargetsExist() {
        let navigation = SidebarNavigationState(prefix: "mobile-move.\(UUID())")
        let row = worktree()
        let context = navigation.worktreeContext(row)
        let withoutTargets = MobileWorktreeRowMenu(context: context, onReport: {}, onDismiss: {}, onRename: {})
        #expect(withoutTargets.actions == [.dismissRequest, .showReport, .rename])

        var movedTo: String?
        let target = MobileWorktreeMoveTarget(id: "runner", label: "Linux Runner", needsProjectSetup: false) {
            movedTo = "runner"
        }
        let withTargets = MobileWorktreeRowMenu(context: context, onReport: {}, onDismiss: {}, onRename: {}, moveTargets: [target])
        #expect(withTargets.actions == [.dismissRequest, .showReport, .rename, .moveToHost])
        target.action()
        #expect(movedTo == "runner")
    }

    @Test("@spec IOS-4.36: When a mobile worktree report is viewed, the application shall preserve its pending question until the agent resumes and retain the recap as a previous report afterward.")
    func reportSurvivesViewingAndResume() {
        let navigation = SidebarNavigationState(prefix: "mobile-retained.\(UUID())")
        var row = worktree()
        let pending = navigation.worktreeContext(row)
        #expect(pending.question != nil)
        navigation.opened(pending.item)
        let viewed = navigation.worktreeContext(row)
        #expect(viewed.question == pending.question)
        #expect(viewed.pending.count == pending.pending.count)
        #expect(viewed.item.agentStop?.recap == pending.item.agentStop?.recap)
        row = worktree(progressTimes: ["codex": 101])
        let resumed = navigation.worktreeContext(row)
        #expect(resumed.isRunning)
        #expect(resumed.question == nil)
        #expect(resumed.item.agentStop?.recap != nil)
    }

    @Test("@spec LAYOUT-2.142: When a mobile worktree search matches a retained report field, the application shall include that worktree without changing host-published order.")
    func searchIncludesViewedReportFields() {
        let navigation = SidebarNavigationState(prefix: "mobile-search.\(UUID())")
        let row = worktree()
        navigation.opened(navigation.worktreeContext(row).item)
        for query in ["client integration", "CI passed", "delivery on the phone", "Which device"] {
            #expect(navigation.worktreeContext(row).matches(query: query))
        }
        #expect(!navigation.worktreeContext(row).matches(query: "absent report field"))
    }

    @Test("@spec LAYOUT-2.144: While a mobile pane has a pending report question, the application shall show a compact preview of at most two lines beneath the associated pane, retain the full question for its report and accessibility, and suppress its duplicate status label.")
    func questionPreviewStaysCompact() throws {
        let question = String(repeating: "Which device should receive the test? ", count: 7)
        let context = SidebarWorktreeContext(worktree: worktree(question: question))
        #expect(context.questionPaneID == "session")
        #expect(context.question == question)
        let view = UIHostingController(rootView: SidebarWorktreeQuestion(context: context)
            .environment(\.accessibilityEnabled, true))
        let short = UIHostingController(rootView: SidebarWorktreeQuestion(
            context: SidebarWorktreeContext(worktree: worktree(question: "Proceed?"))))
        let available = CGSize(width: 280, height: 600)
        let size = view.sizeThatFits(in: available)
        #expect(size.width <= available.width)
        let singleLineHeight = short.sizeThatFits(in: available).height
        #expect(size.height > singleLineHeight)
        #expect(size.height <= 2 * singleLineHeight)

        let navigation = SidebarNavigationState(prefix: "mobile-question.\(UUID())")
        func rowHeight(_ context: SidebarWorktreeContext) -> CGFloat {
            UIHostingController(rootView: WorktreeBlock(worktree: context.worktree,
                theme: nil, isActive: false, isOpening: false,
                context: context, onSelect: {}, onReport: {}))
                .sizeThatFits(in: available).height
        }
        navigation.dismissRequest(in: context)
        #expect(rowHeight(context) > rowHeight(navigation.worktreeContext(context.worktree)))

        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = view
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        view.view.layoutIfNeeded()
        #expect(accessibilityObjects(in: view.view).contains { $0.accessibilityLabel == "Needs your input: " + question })
    }

    @Test("@spec PORTS-5.19: While a mobile worktree port row or host browser toolbar is displayed at a compact width, the application shall retain the link and navigation controls while truncating long process and host names.", arguments: [280.0, 320.0, 393.0])
    func browserControlsAndPortsFitCompactWidths(width: Double) throws {
        let processName = String(repeating: "process-", count: 40)
        let toolbar = HostBrowserControls(hostLabel: String(repeating: "Long Mac name ", count: 40),
            canGoBack: true, canGoForward: false, onBack: {}, onForward: {}, onReload: {})
        let ports = SidebarWorktreePorts(ports: [.init(port: 43210, scope: .loopback,
            processName: processName)], onOpen: { _ in })
        let host = UIHostingController(rootView: VStack(spacing: 24) { ports; toolbar }.padding(16)
            .ignoresSafeArea()
            .accessibilityElement(children: .contain)
            .environment(\.accessibilityEnabled, true))
        let size = host.sizeThatFits(in: CGSize(width: width, height: 600))
        #expect(size.width <= width)
        #expect(size.height >= 44 && size.height < 200)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        let objects = accessibilityObjects(in: host.view)
        for label in ["Back", "Forward", "Reload", "Open port 43210, \(processName)"] {
            let control = try #require(objects.first { $0.accessibilityLabel == label },
                "Missing \(label) at \(width) points")
            #expect(control.accessibilityTraits.contains(.button))
            let frame = window.convert(control.accessibilityFrame, from: nil)
            #expect(!frame.isEmpty)
            #expect(window.bounds.insetBy(dx: -1, dy: -1).contains(frame),
                "\(label) frame \(frame) must fit viewport \(window.bounds)")
            #expect(control.accessibilityTraits.contains(.notEnabled) == (label == "Forward"))
        }
    }

    private func accessibilityObjects(in root: NSObject) -> [NSObject] {
        var objects: [NSObject] = [], pending = [root], seen: Set<ObjectIdentifier> = []
        while let object = pending.popLast(), objects.count < 4096 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            objects.append(object)
            if let view = object as? UIView { pending.append(contentsOf: view.subviews) }
            pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
            pending.append(contentsOf: (object.automationElements ?? []).compactMap { $0 as? NSObject })
            for index in 0..<max(0, min(object.accessibilityElementCount(), 128)) {
                if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
            }
        }
        return objects
    }

    private func worktree(progressTimes: [String: Double]? = nil,
                          question: String = "Which device should receive the test?") -> WorktreePanes {
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: .init(title: "Paired-device push notifications",
                         context: "The client integration is committed.", completed: "CI passed.",
                         next: "Verify delivery on the phone.", need: question),
            paneTitle: "Verify push delivery")
        return WorktreePanes(path: "/repo/push", displayName: "push", repoDisplayName: "graftty",
            displayBranch: "push", state: .running, isMainCheckout: false, prBadge: nil,
            stats: nil, attentionText: nil, layout: .leaf(sessionName: "session", title: "Verify push delivery", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "push", projectID: "project", unseenAgentStop: stop, agentProgressTimes: progressTimes))
    }
}
#endif
