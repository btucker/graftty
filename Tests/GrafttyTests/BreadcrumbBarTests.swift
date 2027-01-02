import AppKit
import SwiftUI
import Testing
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor private func object(_ element: NSObject, _ name: String) -> Any? {
    let selector = NSSelectorFromString(name)
    return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
}

@MainActor private func accessibilityFrame(of element: NSObject) -> NSRect {
    typealias RectGetter = @convention(c) (AnyObject, Selector) -> NSRect
    let selector = NSSelectorFromString("accessibilityFrame")
    return unsafeBitCast(element.method(for: selector), to: RectGetter.self)(element, selector)
}

@MainActor
struct BreadcrumbBarTests {
    @Test("@spec LAYOUT-1.3: While a worktree is selected, the application shall show its repository and worktree as a breadcrumb above the agent tabs, keeping the full branch name and filesystem path in hover help instead of the navigation label.")
    func branchDetailDoesNotCompeteWithAgentTabs() throws {
        func bar(_ branch: String) -> BreadcrumbBar {
            BreadcrumbBar(repoName: "Project", worktreeDisplayName: "analytics-dashboard", worktreeEmoji: nil,
                worktreePath: "/repo/.worktrees/analytics-dashboard", branchName: branch, isHomeCheckout: false,
                prInfo: nil, theme: .fallback, canGoBack: true, canGoForward: false,
                historyItems: [], currentTarget: nil, onGoBack: {}, onGoForward: {}, onSelectHistory: { _ in }, onRefreshPR: {})
        }
        func render(_ bar: BreadcrumbBar) throws -> Data {
            let image = try #require(ImageRenderer(content: bar.breadcrumbLabel(showsProject: true).frame(width: 900, height: 44)).cgImage)
            var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try #require(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            if let directory = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"],
               let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("breadcrumb-\(bar.branchName ?? "none").png"))
            }
            return Data(pixels)
        }
        let baseline = try render(bar("main"))
        let withLongBranch = try render(bar("CARP-5794-launch-kpis-traffic-by-source"))
        // Compare the identity label; native glass controls vary with their backdrop.
        // CoreGraphics can round an antialiased channel by one level between renders.
        #expect(baseline.count == withLongBranch.count)
        #expect(zip(baseline, withLongBranch).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
        #expect(bar("main").currentLocationAccessibilityValue.contains("Branch main"))
        #expect(bar("main").currentLocationHelp == "/repo/.worktrees/analytics-dashboard\nBranch main")
    }

    @Test("@spec LAYOUT-1.6: When the breadcrumb displays a selected worktree, the application shall show its project icon for the home checkout or its assigned emoji for a linked worktree before its name, using the remote snapshot identity without falling back to a local worktree identity.")
    func selectedWorktreeEmoji() {
        #expect(BreadcrumbBar.selectedWorktreeEmoji(localEmoji: "🌲", remoteWorktree: nil) == "🌲")
        #expect(BreadcrumbBar.selectedWorktreeEmoji(localEmoji: nil, remoteWorktree: nil) == nil)

        #expect(BreadcrumbBar.selectedWorktreeEmoji(localEmoji: "🌲", remoteWorktree: remote(emoji: "🚀")) == "🚀")
        #expect(BreadcrumbBar.selectedWorktreeEmoji(localEmoji: "🌲", remoteWorktree: remote(emoji: nil)) == nil)
        #expect(BreadcrumbBar.selectedWorktreeEmoji(localEmoji: "🌲", remoteWorktree: remote(emoji: nil, hasSidebar: false)) == nil)
    }

    @Test func homeHeaderRendersCurrentProjectInsteadOfStoredEmoji() throws {
        func bar(home: Bool, emoji: String?, initials: String) -> BreadcrumbBar {
            BreadcrumbBar(repoName: "Project", worktreeDisplayName: "root", worktreeEmoji: emoji,
                worktreePath: "/repo", branchName: "release", isHomeCheckout: home, prInfo: nil,
                theme: .fallback, canGoBack: false, canGoForward: false,
                historyItems: [], currentTarget: nil, onGoBack: {}, onGoForward: {}, onSelectHistory: { _ in },
                onRefreshPR: {}, project: SidebarProject(id: "project", repositoryID: "/repo", name: "Project", initials: initials))
        }
        func render(_ bar: BreadcrumbBar) throws -> Data {
            let renderer = ImageRenderer(content: bar.frame(width: 600, height: 44))
            let image = try #require(renderer.cgImage)
            var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try #require(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return Data(pixels)
        }
        #expect(bar(home: true, emoji: "🐸", initials: "PR").iconIdentity == .project)
        #expect(bar(home: true, emoji: nil, initials: "PR").identityView.identity == .project)
        #expect(bar(home: true, emoji: "🐸", initials: "PR").identityView.project.displayInitials == "PR")
        #expect(bar(home: true, emoji: "🐸", initials: "NEW").identityView.project.displayInitials == "NEW")
        #expect(try render(bar(home: true, emoji: "🐸", initials: "PR"))
            != render(bar(home: true, emoji: "🐸", initials: "NEW")))
        #expect(bar(home: false, emoji: "🚀", initials: "PR").iconIdentity == .emoji("🚀"))
        let home = remote(emoji: "🐸", isMainCheckout: true)
        #expect(BreadcrumbBar.selectedWorktreeEmoji(localEmoji: "🚀", remoteWorktree: home) == nil)
    }

    /// What can stand beside the worktree's name.
    enum Identity: String, CaseIterable { case none, emoji, drawing, project, host, emojiAndHost = "emoji-and-host", drawingAndHost = "drawing-and-host" }

    /// A drawing four times as wide as it is high.
    private static let wideDrawing: Data = {
        let image = NSImage(size: NSSize(width: 112, height: 28), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    }()

    /// A header with everything it can hold: a long name, a pull request and two ports.
    private func fullBar(theme: GhosttyTheme = .fallback, mode: AgentViewMode = .chat,
                         isCloudAgent: Bool = false, project: String? = "graftty", identity: Identity = .none,
                         name: String = "parser-error-messages-and-recovery-after-a-bad-token", ports: [UInt16] = [5173, 8080], showsPR: Bool = true, worktreePath: String = "/repo/.worktrees/parser",
                         webActivity: WebServerController.Activity? = nil, onOpenPort: ((HeaderPortChips.Entry) -> Void)? = nil, flip: @escaping () -> Void = {}) -> BreadcrumbBar {
        let isDrawing = [.drawing, .drawingAndHost].contains(identity)
        return BreadcrumbBar(repoName: project, worktreeDisplayName: name, worktreeEmoji: [.emoji, .emojiAndHost].contains(identity) ? "\u{1F331}" : nil,
            worktreePath: "/repo/.worktrees/parser", branchName: "parser", isHomeCheckout: identity == .project,
            prInfo: showsPR ? PRInfo(number: 1250, title: "Better parser errors", url: URL(string: "https://example.com/pull/1250")!,
                                     state: .open, checks: .success, fetchedAt: Date()) : nil,
            theme: theme, canGoBack: true, canGoForward: false,
            historyItems: [BreadcrumbHistoryItem(target: .local("/repo"), repoName: "graftty", worktreeName: "main", branchName: "main", remoteMacName: nil)],
            currentTarget: nil, onGoBack: {}, onGoForward: {}, onSelectHistory: { _ in }, onRefreshPR: {},
            projectIconData: isDrawing ? Self.wideDrawing : nil, worktreeIdentity: isDrawing ? .drawing(revision: "1", emoji: nil) : nil,
            previewWorktreePath: isCloudAgent ? nil : worktreePath, onToggleContext: isCloudAgent ? nil : {}, showsContext: true,
            hostLabel: [.host, .emojiAndHost, .drawingAndHost].contains(identity) ? "Studio Mac" : nil,
            portChips: HeaderPortChips(entries: ports.map {
                .init(binding: PortBinding(port: $0, scope: .loopback, processName: "vite", pid: 1), session: nil)
            }), onOpenPort: onOpenPort, agentView: (mode, flip), webActivity: webActivity)
    }

    private static let previewID = UUID(), previewPane = PaneSlotID()

    /// A worktree with a preview, so its header has the Preview button. The
    /// shared history keeps only 32 entries, so every test uses the same one.
    private func worktreeWithPreview() throws -> String {
        let path = "/repo/.worktrees/parser-\(Self.previewID.uuidString)"
        FilePreviewHistory.shared.record(files: [try FilePreviewFile(.init(filename: "migration-plan.html", bytes: Data("<p>Plan</p>".utf8)))],
                                         pane: Self.previewPane, worktreePath: path, id: Self.previewID)
        return path
    }

    /// An open sidebar's width, past the window buttons. A header at the window's left edge leaves room for those.
    private static let sidebarWidth: CGFloat = 200

    /// The header is `width` wide, after the sidebar if that is open.
    private func hosted(_ bar: BreadcrumbBar, sidebarHidden: Bool = false, width: CGFloat) async throws -> NSWindow {
        let sidebar = sidebarHidden ? 0 : Self.sidebarWidth
        return try await hosted(bar.background(bar.theme.background).padding(.leading, sidebar), theme: bar.theme, width: sidebar + width, height: 44)
    }

    private func hosted(_ view: some View, theme: GhosttyTheme, width: CGFloat, height: CGFloat) async throws -> NSWindow {
        let window = makeWindow(width: width, height: height, isDark: theme.isDark)
        window.contentView = NSHostingView(rootView: view.frame(width: width)
            .environment(\.accessibilityEnabled, true).environment(\.colorScheme, theme.isDark ? .dark : .light))
        window.orderFront(nil)
        let content = try #require(window.contentView)
        _ = try await settled { content.layoutSubtreeIfNeeded(); return Shown(content) } isSame: { !$1.frames.isEmpty && $0 == $1 }
        return window
    }

    /// Reads a value until three readings in a row are the same. The limit is a number of readings, so that a slow machine only takes longer.
    private func settled<Value>(_ read: () throws -> Value, isSame: (Value, Value) -> Bool) async throws -> Value {
        var last = try read(), unchanged = 0
        for _ in 0..<500 {
            try await Task.sleep(for: .milliseconds(2))
            let next = try read()
            unchanged = isSame(last, next) ? unchanged + 1 : 0
            last = next
            if unchanged == 2 { return last }
        }
        throw NeverSettled()
    }

    private struct NeverSettled: Error {}

    private func makeWindow(width: CGFloat, height: CGFloat, isDark: Bool) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        return window
    }

    /// One window that shows one header after another, since a window costs far more than a change of header.
    @MainActor
    private final class Stage {
        let window: NSWindow
        private let tests: BreadcrumbBarTests
        private let host: NSHostingView<AnyView>
        private var sidebarWidth: CGFloat = 0

        init(_ tests: BreadcrumbBarTests) {
            self.tests = tests
            window = tests.makeWindow(width: 480, height: 44, isDark: GhosttyTheme.fallback.isDark)
            host = NSHostingView(rootView: AnyView(EmptyView()))
            // Otherwise the header's own minimum would widen the window.
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
        }

        func close() { window.contentView = nil; window.close() }

        /// Shows this header, or only changes the width, and reads it once it has stopped changing. A header is always
        /// built new: SwiftUI can keep an element's old accessibility size when its content changes.
        func show(_ bar: BreadcrumbBar? = nil, sidebarHidden: Bool = false, width: CGFloat) async throws -> Shown {
            if let bar { place(bar, sidebarHidden: sidebarHidden, width: width) } else { resize(to: width) }
            return try await tests.settled { self.read() } isSame: { !$1.frames.isEmpty && $0 == $1 }
        }

        /// Builds this header in one layout pass.
        @discardableResult func place(_ bar: BreadcrumbBar, sidebarHidden: Bool = false, width: CGFloat) -> Shown {
            sidebarWidth = sidebarHidden ? 0 : BreadcrumbBarTests.sidebarWidth
            host.rootView = AnyView(bar.background(bar.theme.background).frame(maxWidth: .infinity).padding(.leading, sidebarWidth).id(UUID())
                .environment(\.accessibilityEnabled, true).environment(\.colorScheme, bar.theme.isDark ? .dark : .light))
            return resize(to: width)
        }

        /// Changes the header's width as a live resize does, in one layout pass.
        @discardableResult func resize(to width: CGFloat) -> Shown {
            window.setContentSize(NSSize(width: sidebarWidth + width, height: 44))
            return read()
        }

        private func read() -> Shown {
            host.layoutSubtreeIfNeeded()
            return Shown(host)
        }
    }

    /// Every element of a header by identifier and label, from one walk of its accessibility tree.
    private struct Shown: Equatable {
        private(set) var frames: [String: NSRect] = [:]
        /// The folded chip's name, which says what its menu holds. AppKit names a menu button by its title.
        private(set) var folded: String?
        /// The value of the button with the names.
        private(set) var location: String?

        @MainActor init(_ root: NSObject) { visit(root) }

        @MainActor private mutating func visit(_ element: NSObject) {
            for name in ["accessibilityIdentifier", "accessibilityLabel"].compactMap({ object(element, $0) as? String }) where frames[name] == nil {
                frames[name] = accessibilityFrame(of: element)
                if name == "header.chips.folded" { folded = (object(element, "accessibilityTitle") as? NSAttributedString)?.string }
                if name == "Recent worktrees" { location = object(element, "accessibilityValue") as? String }
            }
            for child in object(element, "accessibilityChildren") as? [NSObject] ?? [] { visit(child) }
        }

        subscript(_ name: String) -> NSRect? { frames[name] }
    }

    /// The first element with this identifier or label.
    private func element(_ identifier: String, in root: NSObject) -> NSObject? {
        if ["accessibilityIdentifier", "accessibilityLabel"].contains(where: { object(root, $0) as? String == identifier }) { return root }
        return (object(root, "accessibilityChildren") as? [NSObject] ?? []).lazy.compactMap { self.element(identifier, in: $0) }.first
    }

    private func frame(_ identifier: String, in root: NSObject) -> NSRect? {
        guard let element = element(identifier, in: root) else { return nil }
        return accessibilityFrame(of: element)
    }

    /// Whether the Preview button stands between the switch and the sidebar button. Its menu has no accessibility element here.
    private func showsPreview(in root: NSObject) throws -> Bool {
        try #require(frame("worktree.context.open", in: root)).minX - #require(frame("workspace.agentView.switch", in: root)).maxX > 30
    }

    @Test("@spec LAYOUT-1.21: While the Mac window header is shown, the application shall keep the whole Agent view switch in it, 60 by 28 points and before the sidebar button, however narrow the header is and whether an agent, a shell or a cloud agent is on stage.",
          arguments: [false, true])
    func theSwitchIsAlwaysWhole(sidebarHidden: Bool) async throws {
        let withPreview = try worktreeWithPreview()
        let stage = Stage(self), window = stage.window
        defer { stage.close() }
        for width in [480.0, 560, 900] {
            for (isCloudAgent, path) in [(false, "/repo/.worktrees/parser"), (false, withPreview), (true, "")] {
                let state = "\(width) cloud \(isCloudAgent) preview \(path == withPreview)"
                var flips = 0
                let shown = try await stage.show(fullBar(isCloudAgent: isCloudAgent, worktreePath: path, flip: { flips += 1 }), sidebarHidden: sidebarHidden, width: width)
                let toggle = try #require(shown["workspace.agentView.switch"])
                // The frame includes the capsule's 2-point rim.
                #expect(abs(toggle.width - 64) < 1 && abs(toggle.height - 32) < 1, "\(state) \(toggle)")
                #expect(toggle.minX >= window.frame.minX && toggle.maxX <= window.frame.maxX - 12, "\(state) \(toggle) in \(window.frame)")
                for x in [toggle.minX + 3, toggle.maxX - 3] { try click(NSPoint(x: x, y: toggle.midY), in: window) }
                #expect(flips == 2, "\(state)")
                let sidebar = shown["worktree.context.open"]
                #expect((sidebar == nil) == isCloudAgent, "\(state)")
                if let sidebar { #expect(toggle.maxX < sidebar.minX && sidebar.maxX <= window.frame.maxX - 12, "\(state)") }
            }
        }
    }

    @Test("@spec PORTS-3.11: While the Mac window header is at least 480 points wide, or 520 points while it also shows Web activity, the application shall always show the worktree's pull request and ports as chips or in the folded chip's menu, leaving out the worktree's icon and then shortening its name and host as far as needed first, and shall keep Back, Forward, the Agent view switch and the sidebar button whole.",
          arguments: Identity.allCases)
    func everyChipIsReachableWhateverTheIdentity(identity: Identity) async throws {
        let withPreview = try worktreeWithPreview()
        let controls = ["Back", "Forward", "workspace.agentView.switch", "worktree.context.open"]
        let stage = Stage(self), window = stage.window
        defer { stage.close() }
        for path in ["/repo/.worktrees/parser", withPreview] {
            let roomy = try await stage.show(fullBar(identity: identity, worktreePath: path), sidebarHidden: true, width: 1400)
            let whole = try (controls + ["header.pr"]).map { try #require(roomy[$0]).width }
            let holdings: [(showsPR: Bool, ports: [UInt16])] = [(true, [5173, 8080]), (true, [5173]), (true, []), (false, [5173, 8080]), (false, [5173])]
            for (holding, web) in holdings.flatMap({ [($0, nil), ($0, .temporary)] }) as [((showsPR: Bool, ports: [UInt16]), WebServerController.Activity?)] {
                let (showsPR, ports) = holding
                let state = "\(identity) PR \(showsPR) ports \(ports) preview \(path == withPreview) web \(web != nil)"
                let shown = try await stage.show(fullBar(identity: identity, ports: ports, showsPR: showsPR, worktreePath: path, webActivity: web), sidebarHidden: true, width: web == nil ? 480 : 520)
                let summary = shown.folded ?? ""
                let pr = shown["header.pr"]
                #expect(!showsPR || pr != nil || summary.contains("Pull request 1250"), "\(state)")
                #expect(ports.isEmpty || summary.contains(ports.count == 1 ? "1 port" : "2 ports")
                    || Self.portLabels.prefix(ports.count).allSatisfy { shown[$0] != nil }, "\(state)")

                let kept = try controls.map { try #require(shown[$0]) }
                #expect(zip(kept.map(\.width) + [pr?.width ?? whole[4]], whole).allSatisfy { abs($0 - $1) < 1 }, "\(state)")
                let name = try #require(shown["Recent worktrees"])
                let chips = (["header.pr", "header.chips.folded"] + Self.portLabels).compactMap { shown[$0] }
                let row = (kept.prefix(2) + [name] + chips + kept.suffix(2))
                #expect(zip(row, row.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 1 }, "\(state) \(row)")
                #expect(row[0].minX >= window.frame.minX + 156 && row[row.count - 1].maxX <= window.frame.maxX - 12, "\(state)")
            }
        }

        // With Preview and two ports there is no room for an icon, so it is gone, not squeezed.
        guard [.emoji, .drawing].contains(identity) else { return }
        func drawn(_ identity: Identity) async throws -> Data {
            let window = try await hosted(fullBar(identity: identity, worktreePath: withPreview), sidebarHidden: true, width: 480)
            defer { window.contentView = nil; window.close() }
            #expect(try showsPreview(in: #require(window.contentView)))
            return try #require(try snapshot(window).tiffRepresentation)
        }
        #expect(try await drawn(identity) == drawn(.none))
    }

    @Test("@spec PORTS-3.10: While the pull request is inside the Mac window header's folded chip, the application shall offer to open it, refresh it and copy its URL in that chip's menu, above the ports, or from a chip with only an icon when there are no ports.")
    func theFoldedChipOffersThePullRequest() throws {
        guard #available(macOS 14.4, *) else { return }
        _ = NSApplication.shared
        for ports in [[5173, 8080], [5173], []] as [[UInt16]] {
            let bar = fullBar(ports: ports)
            var log: [String] = []
            let menu = NSHostingMenu(rootView: HeaderChipMenu(prInfo: bar.prInfo, onRefreshPR: { log.append("refresh") }, ports: bar.portChips.all,
                onOpenPort: { log.append("port \($0.binding.port)") }, openURL: { log.append("open \($0)") }, copy: { log.append("copy \($0)") }))
            menu.delegate?.menuNeedsUpdate?(menu)
            let items = menu.items.filter { !$0.isSeparatorItem }
            #expect(items.map(\.title) == ["Open #1250", "Refresh now", "Copy URL"] + ports.map { ":\($0)" })
            for item in items {
                let action = try #require(item.action)
                #expect(NSApp.sendAction(action, to: item.target, from: item))
            }
            let url = "https://example.com/pull/1250"
            #expect(log == ["open \(url)", "refresh", "copy \(url)"] + ports.map { "port \($0)" })
        }
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
    }

    private static let portLabels = [5173, 8080].map { "Open vite on port \($0) (localhost-only)" }

    @Test("@spec PORTS-3.8: While the Mac window header is narrower than 560 points and the selected worktree's panes listen on two or more ports, the application shall replace the port chips with one chip showing the link icon and the number of ports, which opens a menu of them.")
    func aNarrowHeaderFoldsThePorts() async throws {
        let stage = Stage(self)
        defer { stage.close() }
        for (width, ports, folds) in [(480.0, [5173, 8080], true), (559, [5173, 8080], true), (559, [5173], false), (560, [5173, 8080], false), (900, [5173, 8080], false)] as [(Double, [UInt16], Bool)] {
            let shown = try await stage.show(fullBar(ports: ports), width: width)
            #expect((shown["header.chips.folded"] != nil) == folds, "\(width) \(ports)")
            #expect(Self.portLabels.map { shown[$0] != nil } == [!folds, !folds && ports.count > 1], "\(width) \(ports)")
        }
    }

    @Test("@spec PORTS-3.9: If the Mac window header has no room for all of the pull request and port chips, then the application shall fold the ports into one chip, move the pull request into that chip when it still does not fit, and never draw part of a chip or let one that is not shown take a click.",
          arguments: [false, true])
    func chipsAreShownWholeOrNotAtAll(sidebarHidden: Bool) async throws {
        let withPreview = try worktreeWithPreview()
        let stage = Stage(self), window = stage.window
        defer { stage.close() }
        let wholePR = try #require(try await stage.show(fullBar(), sidebarHidden: sidebarHidden, width: 1200)["header.pr"])
        for width in [330.0, 400, 480, 560, 620, 700] {
            for path in ["/repo/.worktrees/parser", withPreview] {
                for ports in [[5173, 8080], [5173], []] as [[UInt16]] {
                    let state = "\(width) ports \(ports) preview \(path == withPreview)"
                    let shown = try await stage.show(fullBar(ports: ports, worktreePath: path), sidebarHidden: sidebarHidden, width: width)
                    let toggle = try #require(shown["workspace.agentView.switch"])
                    let name = try #require(shown["Recent worktrees"])
                    let pr = shown["header.pr"]
                    let chips = (["header.pr", "header.chips.folded"] + Self.portLabels).compactMap { shown[$0] }
                    for chip in chips { #expect(chip.minX >= name.maxX - 1 && chip.maxX <= toggle.minX + 1, "\(state) \(chip) between \(name) and \(toggle)") }
                    // Beside the traffic lights, 480 points is the narrowest window.
                    guard width >= 480 || !sidebarHidden else { continue }
                    if let pr {
                        #expect(abs(pr.width - wholePR.width) < 1, "\(state) \(pr)")
                    } else {
                        #expect(shown.folded == ["Pull request 1250", ports.isEmpty ? nil : ports.count == 1 ? "1 port" : "2 ports"].compactMap { $0 }.joined(separator: ", "), "\(state)")
                    }
                }
            }

            // With one port and no pull request, only the chip itself opens the port.
            var opens = 0
            let shown = try await stage.show(fullBar(ports: [5173], showsPR: false, worktreePath: withPreview,
                                                     onOpenPort: { _ in opens += 1 }), sidebarHidden: sidebarHidden, width: width)
            let end = try #require(shown["workspace.agentView.switch"]).minX, chip = shown[Self.portLabels[0]]
            let start = try #require(shown["Recent worktrees"]).maxX
            // Clicking the folded chip would open its menu and block the test.
            let chips = [chip, shown["header.chips.folded"]].compactMap { $0?.insetBy(dx: -1, dy: 0) }
            for x in stride(from: start + 1, to: end, by: 4) where !chips.contains(where: { $0.minX <= x && x <= $0.maxX }) {
                try click(NSPoint(x: x, y: window.frame.midY), in: window)
            }
            #expect(opens == 0, "\(width)")
            if let chip {
                try click(NSPoint(x: chip.midX, y: chip.midY), in: window)
                #expect(opens == 1, "\(width)")
            }
        }
    }

    @Test("@spec LAYOUT-1.22: While the Mac window header is narrower than 560 points or has no room for the whole project and worktree names beside its other controls, the application shall leave out the project name, shorten only the worktree's name and any host name beside it, and change between the two forms once as the header grows or shrinks.",
          arguments: [Identity.none, .emojiAndHost].flatMap { [($0, "parser-error-messages-and-recovery-after-a-bad-token"), ($0, "main")] }, [false, true])
    func theProjectNameGoesBeforeTheWorktreeNameShortens(subject: (identity: Identity, name: String), sidebarHidden: Bool) async throws {
        let (identity, name) = subject
        let stage = Stage(self)
        defer { stage.close() }
        func label(project: String?) async throws -> CGFloat {
            try #require(try await stage.show(fullBar(project: project, identity: identity, name: name), sidebarHidden: sidebarHidden, width: 1400)["Recent worktrees"]).width
        }
        let alone = try await label(project: nil), whole = try await label(project: "graftty")
        #expect(whole > alone + 20)

        let widths = Array(stride(from: 480.0, through: 1100, by: 10))
        var changes: [[Double]] = []
        for sweep in [widths, widths.reversed()] {
            var forms: [(width: Double, showsProject: Bool)] = []
            for width in sweep {
                let header = stage.resize(to: width)
                let shown = try #require(header["Recent worktrees"]).width
                // Either both names whole, or the worktree's name alone.
                #expect(abs(shown - whole) < 1 || shown < alone + 1, "\(shown) at \(width)")
                #expect(header.location == "graftty, \(name), Branch parser")
                forms.append((width, abs(shown - whole) < 1))
            }
            #expect(forms.filter { $0.width < 560 }.allSatisfy { !$0.showsProject })
            #expect(forms.contains { $0.showsProject })
            changes.append(zip(forms, forms.dropFirst()).filter { $0.showsProject != $1.showsProject }.map { max($0.width, $1.width) })
        }
        #expect(changes[0].count == 1)
        #expect(changes[0] == changes[1])
    }

    @Test("@spec LAYOUT-1.27: While connected browsers show as Web activity in the Mac window header, the application shall keep the Web activity button whole, before the Agent view switch and clear of the names and chips, and shall show its words only where the names and chips are whole.",
          arguments: [false, true])
    func webActivityLeavesTheHeaderItsRoom(sidebarHidden: Bool) async throws {
        let stage = Stage(self), window = stage.window
        defer { stage.close() }
        let wholeName = try #require(try await stage.show(fullBar(webActivity: .temporary), sidebarHidden: sidebarHidden, width: 1400)["Recent worktrees"]).width
        for width in [480.0, 560, 900, 1200] {
            for path in ["/repo/.worktrees/parser", try worktreeWithPreview()] {
                var flips = 0
                let shown = try await stage.show(fullBar(worktreePath: path, webActivity: .temporary, flip: { flips += 1 }), sidebarHidden: sidebarHidden, width: width)
                let web = try #require(shown["header.web"]), toggle = try #require(shown["workspace.agentView.switch"])
                let sidebar = try #require(shown["worktree.context.open"]), name = try #require(shown["Recent worktrees"])
                let chips = (["header.pr", "header.chips.folded"] + Self.portLabels).compactMap { shown[$0] }
                #expect(web.width >= 28 && abs(toggle.width - 64) < 1, "\(width)")
                #expect(([name] + chips).allSatisfy { $0.maxX <= web.minX + 1 } && web.maxX <= toggle.minX && toggle.maxX < sidebar.minX, "\(width)")
                #expect(sidebar.maxX <= window.frame.maxX - 12, "\(width)")
                #expect(web.width < 60 || abs(name.width - wholeName) < 1, "\(web) beside \(name) at \(width)")
                if width == 1200 { #expect(web.width > 60) }
                try click(NSPoint(x: toggle.midX, y: toggle.midY), in: window)
                #expect(flips == 1, "\(width)")
            }
        }
    }

    @Test("@spec LAYOUT-1.28: While the user resizes the Mac window, the application shall lay out its header again without building any of its names and chips again, shall build only the newly shown ones when the header changes form, and shall show the form for the new width in the same pass.",
          arguments: [480.0, 560, 700, 900], [false, true])
    func resizingDoesNotRebuildTheHeader(width: Double, showsWebActivity: Bool) async throws {
        let stage = Stage(self)
        defer { stage.close() }
        let bar = fullBar(worktreePath: try worktreeWithPreview(), webActivity: showsWebActivity ? .temporary : nil)
        var shown = try await stage.show(bar, width: width)
        /// Resizes in one pass. Nothing else can build a header meanwhile.
        func work(at width: CGFloat) -> (built: [HeaderForm.Piece], measured: [HeaderForm.Piece]) {
            HeaderWork.built = []
            HeaderWork.measured = []
            shown = stage.resize(to: width)
            return (HeaderWork.built, HeaderWork.measured)
        }

        // These widths all take the same form.
        for step in 1...12 {
            let work = work(at: width + Double(step % 4))
            #expect(work.built.isEmpty && work.measured.isEmpty, "\(work) at step \(step)")
        }

        for next in [1300, 700, 570, 480, 400, 330, 480, 700, 1300, 480, 1300, 550, width] {
            let before = visibleChips(in: shown), built = work(at: next).built, now = visibleChips(in: shown)
            let chips = built.compactMap { if case .chip(let chip) = $0 { chip == .foldedIcon ? .foldedAll : chip } else { nil } }
            #expect(now.subtracting(before).isSubset(of: chips) && now.isSuperset(of: chips), "\(built) from \(before) to \(now) at \(next)")
            // None that was shown already, except that the one chip for everything may drop its number.
            #expect(before.subtracting([.foldedAll]).isDisjoint(with: chips) && Set(chips).count == chips.count, "\(built) from \(before) at \(next)")
            // At most the name that is shown now.
            #expect(built.count - chips.count <= 1, "\(built) at \(next)")
        }

        // At once the same as a header built at the new width, whatever form it had before.
        for next in [1300, width, 330, width] {
            let resized = stage.resize(to: next), built = try await stage.show(bar, width: next)
            #expect(resized.folded == built.folded, "\(next)")
            for name in ["Back", "Recent worktrees", "header.pr", "header.chips.folded", "workspace.agentView.switch", "worktree.context.open"] + Self.portLabels {
                #expect(resized[name] == built[name], "\(name) at \(next)")
            }
        }
    }

    @Test("@spec LAYOUT-1.4: While the Mac window header is shown, the application shall start its controls 12 points after the sidebar's edge, or 156 points from the window's left edge where that is farther right, so that they stay clear of the window buttons and the sidebar button wherever the sidebar's edge is.")
    func theControlsStayClearOfTheWindowButtons() async throws {
        let sidebar = Sidebar(), window = makeWindow(width: 1200, height: 200, isDark: true)
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: BesideSidebar(sidebar: sidebar) { fullBar() }.environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        _ = try await settled { host.layoutSubtreeIfNeeded(); return Shown(host) } isSame: { !$1.frames.isEmpty && $0 == $1 }
        for edge in [0.0, 1, 40, 100, 143, 144, 145, 200, 288, 600, 288, 60, 0] {
            sidebar.edge = edge
            // One layout pass, so the controls are never drawn elsewhere first.
            host.layoutSubtreeIfNeeded()
            let shown = Shown(host)
            // The button is inside the capsule's 2-point rim.
            #expect(abs(try #require(shown["Back"]).minX - window.frame.minX - 2 - max(156, edge + 12)) < 1, "sidebar's edge at \(edge)")
        }
    }

    @Test("@spec LAYOUT-1.29: While the Mac sidebar slides open or closed, the application shall place the window header's controls and names by where the sidebar's edge is, in the same layout pass and without an animation of their own, and shall change the header's form at most once.")
    func theHeaderFollowsTheSidebar() async throws {
        let edge = NSView(), window = makeWindow(width: 820, height: 300, isDark: true)
        defer { window.contentView = nil; window.close() }
        let path = try worktreeWithPreview()
        let host = NSHostingView(rootView: WindowColumns(edge: edge) { fullBar(name: "parser", worktreePath: path) }.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        _ = try await settled { window.layoutIfNeeded(); return Shown(host) } isSame: { !$1.frames.isEmpty && $0 == $1 }
        let split = try #require(splitView(in: host))

        // The test moves the edge itself. AppKit's own slide stands still while the display is off.
        let slide = Array(stride(from: 288.0, through: 0, by: -12))
        for edges in [slide, slide.reversed()] {
            var forms: [[CGFloat]] = []
            for position in edges {
                split.setPosition(position, ofDividerAt: 0)
                window.layoutIfNeeded()
                let shown = Shown(host), edge = edge.convert(edge.bounds, to: nil).minX
                try #require(abs(edge - position) < 2, "the sidebar's edge is at \(edge), not \(position)")
                let row = try ["Back", "Forward", "Recent worktrees", "workspace.agentView.switch", "worktree.context.open"].map { try #require(shown[$0]) }
                let state = "with the sidebar's edge at \(edge)"
                #expect(abs(row[0].minX - window.frame.minX - 2 - max(156, edge + 12)) < 1, "Back at \(row[0].minX - window.frame.minX) \(state)")
                #expect(abs(row[2].minX - row[1].maxX - 10) < 1, "names \(row[2].minX - row[1].maxX) after Forward \(state)")
                #expect(abs(window.frame.maxX - 14 - row[4].maxX) < 1, "sidebar button ends at \(row[4].maxX - window.frame.minX) \(state)")
                let chips = (["header.pr", "header.chips.folded"] + Self.portLabels).map { shown[$0] }
                let names = [row[2]] + chips.compactMap { $0 }
                #expect(zip(names, names.dropFirst()).allSatisfy { 0...16 ~= $1.minX - $0.maxX } && names.last!.maxX <= row[3].minX, "\(names) \(state)")
                let form = [row[2].width] + chips.map { $0?.width ?? 0 }
                if forms.last.map({ zip($0, form).contains { abs($0 - $1) > 1 } }) ?? true { forms.append(form) }
            }
            // This window has room for the project name and both ports only while the sidebar is hidden.
            #expect(forms.count == 2, "\(forms)")
        }
    }

    @Observable final class Sidebar { var edge: CGFloat = 0 }

    /// A header beside a sidebar that is as wide as the test says.
    private struct BesideSidebar: View {
        let sidebar: Sidebar
        let header: () -> BreadcrumbBar
        var body: some View {
            HStack(spacing: 0) {
                Color.clear.frame(width: sidebar.edge)
                header().frame(maxWidth: .infinity)
            }
        }
    }

    /// The window's own columns. The sidebar has no minimum, so that the test can put its edge anywhere.
    private struct WindowColumns: View {
        let edge: NSView
        let header: () -> BreadcrumbBar
        var body: some View {
            NavigationSplitView {
                Text("Worktrees").navigationSplitViewColumnWidth(min: 0, ideal: 288, max: 676)
            } detail: {
                MainWindowDetailLayout { header().background(Existing(view: edge)) } content: { Color.clear }
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
    }

    private struct Existing: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private func splitView(in view: NSView) -> NSSplitView? {
        view as? NSSplitView ?? view.subviews.lazy.compactMap { self.splitView(in: $0) }.first
    }

    private func visibleChips(in shown: Shown) -> Set<HeaderForm.Chip> {
        var chips: Set<HeaderForm.Chip> = []
        if shown["header.pr"] != nil { chips.insert(.pullRequest) }
        if shown[Self.portLabels[0]] != nil { chips.insert(.ports) }
        // `foldedAll` also stands for `foldedIcon`, which has the same name.
        if let folded = shown.folded { chips.insert(folded == "2 ports" ? .foldedPorts : .foldedAll) }
        return chips
    }

    private func snapshot(_ window: NSWindow, in rect: NSRect? = nil) throws -> NSBitmapImageRep {
        let view = try #require(window.contentView), rect = rect ?? view.bounds
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    /// The real header over an empty page, with the watermark of a plain white square.
    private func page(width: CGFloat, preview: Bool, column: CGFloat? = nil, emoji: String? = nil) async throws -> NSWindow {
        let square = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { NSColor.white.setFill(); $0.fill(); return true }
        let icon = try #require(square.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
        let theme = GhosttyTheme(backgroundRGB: .init(r: 0.157, g: 0.173, b: 0.204), foregroundRGB: .init(r: 0.91, g: 0.92, b: 0.94))
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Graftty", accentHex: "22cc44")
        let wash = emoji.map { WorktreeHeaderWash(emoji: $0, background: theme.background, isDark: true) }
            ?? WorktreeHeaderWash(identity: .project, project: project, iconData: icon, background: theme.background, isDark: true)
        let bar = fullBar(theme: theme, identity: emoji == nil ? .none : .emoji, worktreePath: preview ? try worktreeWithPreview() : "/repo/.worktrees/parser")
        return try await hosted(MainWindowDetailLayout(headerWash: wash) { bar } content: {
            HStack(spacing: 0) {
                theme.background.worktreeHeaderWatermarkOverflow()
                if let column { Color.clear.frame(width: column).worktreeColumnWash().background(theme.background) }
            }
        }, theme: theme, width: width, height: 200)
    }

    @Test("@spec LAYOUT-2.381: While the Mac window header is at least 480 points wide, the application shall end the header's watermark before the Agent view switch, with or without the Preview button and with or without an open right-hand column.",
          arguments: [480.0, 560, 700, 900, 1400], [false, true])
    func theWatermarkStaysClearOfTheSwitch(width: Double, preview: Bool) async throws {
        for column in [nil, 280] as [CGFloat?] {
            let window = try await page(width: width, preview: preview, column: column)
            defer { window.contentView = nil; window.close() }
            let content = try #require(window.contentView)
            #expect(try showsPreview(in: content) == preview)
            let control = try #require(frame("workspace.agentView.switch", in: content)).minX - window.frame.minX
            // Just below the header nothing else is white. Each drawing is slow, so it is repeated only until the watermark is there.
            func row() throws -> (marked: [Int], scale: Int) {
                let bitmap = try snapshot(window, in: NSRect(x: 0, y: 50, width: width, height: 1))
                return ((0..<bitmap.pixelsWide).filter { (bitmap.colorAt(x: $0, y: 0)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.9 }, bitmap.pixelsWide / Int(width))
            }
            var (marked, scale) = try row()
            for _ in 0..<100 where marked.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
                (marked, scale) = try row()
            }
            let end = CGFloat(try #require(marked.last, "no watermark")) / CGFloat(scale)
            #expect(end <= control, "The watermark ends at \(end), the switch starts at \(control)")
            // It keeps its full size and still sits beside the controls when it is not anchored to a column.
            #expect(CGFloat(marked.count) / CGFloat(scale) > 90)
            if column == nil { #expect(control - end < 40, "The watermark is \(control - end) points from the switch") }
        }
    }

    /// Set GRAFTTY_TEST_SCREENSHOT_DIR to save the header at four widths, in both modes and two themes,
    /// and the notice below it.
    @Test func headerScreenshots() async throws {
        guard let directory = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"] else { return }
        let withPreview = try worktreeWithPreview()
        let light = GhosttyTheme(backgroundRGB: .init(r: 0.98, g: 0.97, b: 0.95), foregroundRGB: .init(r: 0.2, g: 0.2, b: 0.25))
        let dark = GhosttyTheme(backgroundRGB: .init(r: 0.157, g: 0.173, b: 0.204), foregroundRGB: .init(r: 0.91, g: 0.92, b: 0.94))
        for (name, theme) in [("light", light), ("dark", dark)] {
            for mode in [AgentViewMode.chat, .terminal] {
                func save(_ bar: BreadcrumbBar, sidebarHidden: Bool = false, _ file: String, width: CGFloat) async throws {
                    let window = try await hosted(bar, sidebarHidden: sidebarHidden, width: width)
                    defer { window.contentView = nil; window.close() }
                    try #require(snapshot(window).representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent("header-\(name)-\(mode.rawValue)-\(file).png"))
                }
                for width in [480, 560, 700, 900] {
                    for hidden in [false, true] {
                        for (suffix, path) in [("", "/repo/.worktrees/parser"), ("-preview", withPreview)] {
                            try await save(fullBar(theme: theme, mode: mode, worktreePath: path), sidebarHidden: hidden,
                                           "\(width)\(hidden ? "-list-hidden" : "")\(suffix)", width: CGFloat(width))
                        }
                    }
                }
                for identity in Identity.allCases where identity != .none {
                    for (file, ports) in [("two-ports", [5173, 8080]), ("no-ports", [])] as [(String, [UInt16])] {
                        try await save(fullBar(theme: theme, mode: mode, identity: identity, ports: ports, worktreePath: withPreview), sidebarHidden: true,
                                       "480-list-hidden-\(identity.rawValue)-\(file)-preview", width: 480)
                    }
                }
                for (suffix, path) in [("", "/repo/.worktrees/parser"), ("-preview", withPreview)] {
                    for (file, ports) in [("no-ports", []), ("one-port", [5173])] as [(String, [UInt16])] {
                        try await save(fullBar(theme: theme, mode: mode, ports: ports, worktreePath: path), sidebarHidden: true,
                                       "480-list-hidden-\(file)\(suffix)", width: 480)
                    }
                }
            }
            let views = scratchAgentViews(.terminal), windows = WorkspaceWindows(agentViews: views), selection = WorkspaceWindowSelection()
            windows.makeActive(selection)
            views.flip(focusedAgentHasChat: true)
            let page = MainWindowDetailLayout(notice: AnyView(WorkspaceAgentViewNotice(windows: windows, window: selection, views: views, theme: theme))) {
                fullBar(theme: theme)
            } content: { theme.background }
            let window = try await hosted(page, theme: theme, width: 560, height: 120)
            defer { window.contentView = nil; window.close() }
            try #require(snapshot(window).representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("notice-\(name).png"))
        }
        for width in [480, 560, 700, 900] {
            for preview in [false, true] {
                let window = try await self.page(width: CGFloat(width), preview: preview, emoji: "\u{1F525}")
                defer { window.contentView = nil; window.close() }
                try #require(snapshot(window).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: directory).appendingPathComponent("watermark-\(width)\(preview ? "-preview" : "").png"))
            }
        }
    }

    private func remote(emoji: String?, hasSidebar: Bool = true, isMainCheckout: Bool = false) -> WorktreePanes {
        WorktreePanes(
            path: "/remote/feature", displayName: "feature", repoDisplayName: "Remote",
            displayBranch: "feature", state: .running, isMainCheckout: isMainCheckout,
            prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: hasSidebar ? .init(id: "remote-worktree", projectID: "remote-project", emoji: emoji) : nil
        )
    }
}
