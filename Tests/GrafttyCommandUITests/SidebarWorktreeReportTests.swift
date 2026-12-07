#if os(macOS)
import AppKit
import GrafttyTestSupport
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct SidebarWorktreeReportTests {
    @Test("@spec CONTEXT-81: While a Mac or mobile report preview has unread notices and retained context, the application shall display their messages and omit the next-step section when no next step exists.")
    func noticesRenderInTheActualReportPreview() {
        let brief = WorktreeBrief(recap: .init(title: "Fix", completed: "Tests passed.", next: ""), at: Date())
        var metadata = SidebarWorktreeMetadata(id: "task", projectID: "p", brief: brief)
        func height(_ metadata: SidebarWorktreeMetadata) -> CGFloat {
            let row = WorktreePanes(path: "/task", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, sidebar: metadata)
            let view = WorktreeBriefContent(context: SidebarWorktreeContext(worktree: row))
                .frame(width: 240).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: view).fittingSize.height
        }
        let quiet = height(metadata)
        metadata.unreadAgentNotices = [.init(agentName: "Codex", stoppedAt: Date(),
            recap: .init(update: .init(attention: .init(kind: .notice, message: String(repeating: "The fix is ready to review. ", count: 4)))))]
        #expect(height(metadata) > quiet + 30)
    }
    @Test("@spec CONTEXT-9: When a worktree has a pending request without a saved brief, the application shall display its message in the context report until that request is dismissed.")
    func pendingMessageRendersWithoutBrief() {
        let message = String(repeating: "Choose which device should receive the pending terminal session before continuing. ", count: 4)
        let row = WorktreePanes(path: "/task", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: message, layout: nil,
            sidebar: .init(id: "task", projectID: "p"))
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let context = navigation.worktreeContext(row)
        #expect(context.brief == nil)
        #expect(context.question == nil)
        #expect(context.pending.count == 1)
        func height(_ context: SidebarWorktreeContext) -> CGFloat {
            let host = NSHostingView(rootView: WorktreeBriefContent(context: context)
                .frame(width: 240).fixedSize(horizontal: false, vertical: true))
            return host.fittingSize.height
        }
        let pendingHeight = height(context)
        navigation.dismissRequest(in: context)
        let dismissed = navigation.worktreeContext(row)
        #expect(dismissed.pending.isEmpty)
        #expect(pendingHeight > height(dismissed) + 20)
    }

    @Test("@spec PORTS-5.3: While a worktree report popover is displayed, the application shall show each discovered listening port with its process name and a separate browser action without opening a terminal or acknowledging attention.")
    func portsFitInNarrowReport() throws {
        let ports: [WorktreePort] = [.init(port: 3000, scope: .loopback, processName: "vite"),
                                    .init(port: 8080, scope: .lan, processName: "a-long-process-name")]
        var opened: [UInt16] = []
        let content = SidebarWorktreePorts(ports: ports, onOpen: { opened.append($0.port) })
        let host = NSHostingView(rootView: content.frame(width: 230).fixedSize(horizontal: false, vertical: true))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width == 230)
        #expect(host.fittingSize.height > 70)
        #expect(opened.isEmpty)
        content.onOpen?(ports[0])
        #expect(opened == [3000])
        #expect(content.ports[1].url?.absoluteString == "http://localhost:8080/")
    }

    @Test("@spec LAYOUT-2.133: While an inline worktree question is displayed, the application shall align its accent and text to the leading edge regardless of question length.")
    func questionUsesLeadingEdge() throws {
        for question in ["Set auto-merge?", "Refresh the token so the analytics agent can read the pages and continue its work."] {
            let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: .now,
                recap: .init(title: "Report", context: "Context", completed: "Done", next: "Next", need: question))
            let row = WorktreePanes(path: "/task", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                sidebar: .init(id: "task", projectID: "p", unseenAgentStop: stop, lastAgentStop: stop))
            let host = NSHostingView(rootView: VStack {
                SidebarWorktreeQuestion(context: SidebarWorktreeContext(worktree: row))
            }.frame(width: 380).fixedSize(horizontal: false, vertical: true))
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var firstAccentX: Int?
            for x in 0..<bitmap.pixelsWide {
                if (0..<bitmap.pixelsHigh).contains(where: { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return color.redComponent > 0.5 && color.redComponent > color.greenComponent * 1.3 && color.greenComponent > color.blueComponent * 1.3
                }) { firstAccentX = x; break }
            }
            #expect(firstAccentX == 0)
        }
    }

    @Test("@spec LAYOUT-2.131: While a mobile worktree report is previewed, the application shall wrap its full question and recap within the available width and keep Open and Close controls accessible without acknowledging the request.")
    func reportFitsNarrowWidth() async throws {
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date().addingTimeInterval(-420),
            recap: .init(title: "Reconnect after a sleeping Mac", context: "A paired Mac appears online while its control connection is stale.",
                         completed: "Confirmed the stale connection and added a retry prototype.",
                         next: "Verify both Macs recover after sleep.", need: "Retry silently, or ask before reconnecting? Keep the current terminal session available while reconnecting."),
            paneTitle: "Codex · reconnect handling")
        let row = WorktreePanes(path: "/task", displayName: "remote-reconnect", repoDisplayName: "graftty", displayBranch: "remote-reconnect",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "task", projectID: "p", unseenAgentStop: stop, lastAgentStop: stop))
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        for width in [260.0, 380.0] {
            let content = SidebarWorktreeReport(context: navigation.worktreeContext(row), onOpen: { false }, onDismiss: {}, onClose: {})
                .frame(width: width, height: 540).background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: content)
            let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 540),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            #expect(abs(host.bounds.width - width) < 1)
            func check(_ view: NSView) {
                if let control = view as? NSControl, !control.isHiddenOrHasHiddenAncestor {
                    let rect = host.convert(control.bounds, from: control)
                    #expect(rect.minX >= -1 && rect.maxX <= width + 1)
                }
                view.subviews.forEach(check)
            }
            check(host)
            #expect(navigation.worktreeContext(row).pending.count == 1)
            if let directory = ProcessInfo.processInfo.environment["GRAFTTY_SIDEBAR_RENDER_DIR"] {
                let url = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent("report-\(Int(width)).png"))
                if width == 380 { try capturePopoverVariants(row, directory: url) }
            }
        }
    }

    private func capturePopoverVariants(_ row: WorktreePanes, directory: URL) throws {
        let themes: [(String, ColorScheme, GhosttyThemeColors)] = [
            ("dark", .dark, .fallback),
            ("light", .light, .init(backgroundRGB: .init(r: 0.95, g: 0.91, b: 0.83),
                                   foregroundRGB: .init(r: 0.2, g: 0.16, b: 0.1)))
        ]
        for (name, scheme, theme) in themes {
            let base = theme.sidebarBackgroundRGB, foreground = theme.foregroundRGB
            let background = Color(.sRGB, red: base.r * 0.84 + foreground.r * 0.16,
                                   green: base.g * 0.84 + foreground.g * 0.16,
                                   blue: base.b * 0.84 + foreground.b * 0.16, opacity: 1)
            for state in ["pending", "viewed", "running"] {
                let displayedRow: WorktreePanes
                if state == "running" {
                    var sidebar = row.sidebar
                    sidebar?.agentProgressTimes = ["codex": Date().timeIntervalSinceReferenceDate]
                    displayedRow = WorktreePanes(path: row.path, displayName: "merge-recent-activity-attention",
                        repoDisplayName: row.repoDisplayName, displayBranch: row.displayBranch, state: .running,
                        isMainCheckout: false, prBadge: .init(number: 401, state: .open, checks: .failure,
                            url: URL(string: "https://github.com/btucker/graftty/pull/401")!),
                        stats: nil, attentionText: nil, layout: nil, sidebar: sidebar)
                } else {
                    displayedRow = row
                }
                let context = SidebarWorktreeContext(worktree: displayedRow, isViewed: { _ in state == "viewed" })
                let content = SidebarWorktreeReportContent(context: context, foreground: theme.foreground,
                                                          secondary: theme.foreground.opacity(0.8))
                    .padding(16).frame(width: 380).fixedSize(horizontal: false, vertical: true)
                    .background(background).environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: content)
                let size = host.fittingSize
                let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.orderFront(nil)
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(
                    to: directory.appendingPathComponent("popover-\(name)-\(state).png"))
            }
        }
    }

}
#endif
