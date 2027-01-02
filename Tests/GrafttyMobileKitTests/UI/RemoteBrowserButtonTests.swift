#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import GhosttyTerminal
@testable import GrafttyCommandUI
import UserNotifications
import Observation
import QuickLook
import SafariServices
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import GrafttyMobileKit

@Suite(.serialized)
@MainActor
struct RemoteBrowserButtonTests {
    @Test("@spec PREVIEW-2.20: While reviewing a preview for a mobile decision, the application shall keep the question at the bottom, compact it as the document scrolls, and let the user switch between the answer and the same document without losing their place.", arguments: [false, true])
    func reviewAndAnswerInPlace(failFirstDownload: Bool) async throws {
        let bytes = Data("<meta name=viewport content=width=device-width><p style=height:3000px>Layout</p>".utf8)
        let offer = RemoteOpenOffer(id: UUID(), filename: "layout.html", byteCount: bytes.count,
                                    paneSessionName: "agent", previewKind: "file", createdAt: Date())
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(), recap: .init(
            title: "Layout", completed: "Ready", next: "Review", need: "Approve layout.html?"))
        let row = WorktreePanes(path: "/tree", displayName: "Layout", repoDisplayName: "App", displayBranch: "design",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "agent", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "/tree", projectID: "app", unseenAgentStop: stop, lastAgentStop: stop))
        let coordinator = RemoteConnectionCoordinator(connectionsAllowedInitially: false)
        let context = SidebarWorktreeContext(worktree: row)
        try #require(QuestionDocument.hasReference(in: context))
        try #require(QuestionDocument.match(in: [offer], context: context, device: nil)?.opensFirst == true)
        let host = Host(label: "Mac", baseURL: URL(string: "https://fixture.invalid")!)
        let key = ResourceOfferPolls.key(hostID: host.id, worktree: row.path)
        let warm = Task { await coordinator.resourceOfferPolls.watch(key) { [] } }
        defer { warm.cancel() }
        try await waitUntil("cached listing") { coordinator.resourceOfferPolls.snapshot(for: key) != nil }
        var reads = 0
        var revised = false
        let sheet = MobileWorktreeDecision(host: host, context: context,
            hide: {}, managementTransport: { request, _ in
                if case .openResource(_, .read) = request {
                    reads += 1
                    if (failFirstDownload && reads == 1) || (revised && reads == 2) {
                        throw FilePreviewDownload.Failure.invalidChunk
                    }
                    return .openResource(.chunk(bytes))
                }
                return .openResource(.offers([revised ? offer.revised(byteCount: bytes.count, contentRevision: 1) : offer]))
            })
            .environment(\.scenePhase, .active)
            .environment(\.remoteConnectionCoordinator, coordinator)
            .environment(WorktreeDecisionStore())
            .environment(\.worktreeContextActions, WorktreeContextActions(openWorktree: { _, _ in false },
                answerQuestion: { _ in nil }))
            .environment(\.accessibilityEnabled, true)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let controller = UIHostingController(rootView: sheet)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews {
                if let match = find(type, in: child) { return match }
            }
            return nil
        }
        func control(_ label: String) -> NSObject? {
            window.layoutIfNeeded()
            return accessibilityObjects(in: controller.view).first { $0.accessibilityLabel == label }
        }
        if failFirstDownload {
            try await waitUntil("question after failed download") { control("Preview") != nil }
            #expect(find(WKWebView.self, in: window) == nil)
            try #require(control("Preview")?.accessibilityActivate() == true)
        }
        try await waitUntil("question bar") { control("Show question") != nil }
        let document = try #require(find(WKWebView.self, in: window))
        try await waitUntil("document layout") { document.scrollView.contentSize.height > 2000 }
        let bar = try #require(control("Show question"))
        let height = bar.accessibilityFrame.height
        document.scrollView.contentOffset.y = 180
        try await waitUntil("compact question bar") {
            guard let compact = control("Show question") else { return false }
            return compact.accessibilityFrame.height >= 44 && compact.accessibilityFrame.height < height
        }
        try #require(control("Show question")?.accessibilityActivate() == true)
        try await waitUntil("answer controls") { control("Preview") != nil && find(UITextView.self, in: window) != nil }
        let reply = try #require(find(UITextView.self, in: window))
        reply.insertText("Use the second layout")
        try #require(control("Preview")?.accessibilityActivate() == true)
        try await waitUntil("return to preview") { control("Show question") != nil && control("Preview") == nil }
        #expect(find(WKWebView.self, in: window) === document)
        #expect(abs(document.scrollView.contentOffset.y - 180) < 1)
        try #require(control("Show question")?.accessibilityActivate() == true)
        try await waitUntil("restored answer") { find(UITextView.self, in: window)?.text == "Use the second layout" }
        #expect(reads == (failFirstDownload ? 2 : 1))
        if !failFirstDownload {
            try #require(control("Preview")?.accessibilityActivate() == true)
            revised = true
            try await waitUntil("retry after a failed live refresh") { reads == 3 }
        }
    }

    @Test("The phone header smear preserves terminal gestures below the floating controls.")
    func hostedCompactHeaderRender() async throws {
        let client = SessionClient(sessionName: "phone-header", webSocketFactory: { PreviewLifecycleSocket() })
        client.start()
        defer { client.stop() }
        try await waitUntil("live fixture terminal") { client.isOwner }
        let row = WorktreePanes(path: "/phone-header", displayName: "Phone header", repoDisplayName: "Graftty", displayBranch: "phone-header",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: client.sessionName, title: "Review header", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "header", projectID: "graftty", emoji: "🔥"),
            agents: [.init(id: "agent", name: "Review header", provider: "codex", status: "running", sessionName: client.sessionName)])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let coordinator = RemoteConnectionCoordinator(connectionsAllowedInitially: false)
        let pairedHost = Host(label: "Mac", baseURL: URL(string: "https://fixture.invalid")!)
        let host = UIHostingController(rootView: SingleSessionView(
            step: .init(host: pairedHost, worktreePath: row.path, sessionName: client.sessionName, title: "Review header"),
            navigationPath: .constant(NavigationPath()), attentionWorktrees: [row], initialClient: client,
            initialController: MobileTerminalControllerFactory.make(configText: "font-size = 14"))
            .environment(\.remoteConnectionCoordinator, coordinator)
            .environment(\.scenePhase, .inactive)
            .environment(\.accessibilityEnabled, true))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let container = try await terminalContainer(in: host.view)
        client.session.receive(Data((String(repeating: "Restoring the terminal's full screen height\r\n", count: 70) + "Ready > ").utf8))
        try await waitUntil("parsed terminal output") {
            container.layoutIfNeeded()
            return client.session.readViewportText()?.contains("Ready >") == true && container.snapshotScrollView.topContentInset == 0
        }
        // IOS-4.56: an agent terminal runs up behind the floating controls.
        #expect(abs(container.convert(container.bounds, to: window).minY - host.view.safeAreaInsets.top) < 1)
        #expect(!accessibilityObjects(in: host.view).contains { $0.accessibilityLabel == "Terminal" },
                "Terminal belongs in the agent dropdown, rather than the resource capsule")
        let point = container.convert(CGPoint(x: 100, y: 10), to: host.view)
        let hit = host.view.hitTest(point, with: nil)
        #expect(hit?.isDescendant(of: container) == true, "The decorative smear must pass terminal gestures through")
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-header-hosted.png")
        try #require(image.pngData()).write(to: url)
        print("Hosted header render: \(url.path)")
    }

    @Test("@spec IOS-4.58: While an iPhone agent workspace shows top-right resource controls, the application shall show the Agent view switch and Agents and context in one capsule with at least 44-point targets, include Preview between them only when the worktree has previews and Browser only when active browser offers exist, and never reserve a blank slot for either.", arguments: [true, false])
    func previewLibrarySharesResourceCapsule(hasLatest: Bool) async throws {
        let fixture = try makeButtonFixture(owner: true, image: hasLatest, previewLibrary: true)
        defer { close(fixture) }
        // The fixture carries either an image or a page, so the other button
        // must not occupy a slot or blank gap.
        let expectedLabels = ["Agent view", hasLatest ? "Preview" : "Browser", "Agents and context"]
        try await waitUntil("compact resource group") {
            fixture.host.view.layoutIfNeeded()
            let labels = accessibilityObjects(in: fixture.host.view).compactMap(\.accessibilityLabel)
            return expectedLabels.allSatisfy(labels.contains)
        }
        let controls = try expectedLabels.map { label in
            try #require(accessibilityObjects(in: fixture.host.view).first { $0.accessibilityLabel == label })
        }
        #expect(!accessibilityObjects(in: fixture.host.view).contains { $0.accessibilityLabel == (hasLatest ? "Browser" : "Preview") })
        #expect(!accessibilityObjects(in: fixture.host.view).contains { $0.accessibilityLabel == "Terminal" })
        for control in controls {
            #expect(control.accessibilityFrame.width >= 44 - 0.001)
            #expect(control.accessibilityFrame.height >= 44 - 0.001)
            #expect(abs(control.accessibilityFrame.midY - controls[0].accessibilityFrame.midY) < 1)
        }
        for index in 1..<controls.count {
            // Browser's notification badge extends its accessibility bounds
            // beyond the target. Each control still starts where the one before
            // it ends, proving there is no blank 44pt gap between them.
            let step = controls[index].accessibilityFrame.minX - controls[index - 1].accessibilityFrame.minX
            #expect(abs(step - (index == 1 ? 72 : 44)) < 1, "Resource targets should form one compact row; frames=\(controls.map(\.accessibilityFrame))")
        }
        #expect(!controls[0].accessibilityTraits.contains(.notEnabled))
        if hasLatest {
            // Preview opens the latest file once the first listing arrives.
            try await waitUntil("latest pane preview listed") {
                accessibilityObjects(in: fixture.host.view).contains {
                    $0.accessibilityLabel == "Preview" && $0.accessibilityValue?.isEmpty == false
                }
            }
            try activateImages(in: fixture.host.view)
            try await waitUntil("preview opened from unified group") { quickLook(in: fixture.host.presentedViewController) != nil }
        }
    }

    @Test("@spec AGENT-6.151: While a selected worktree has no tabs, the application shall offer an enabled New agent control with a minimum 44-point touch target on iPhone and iPad.", arguments: [false, true], [WorktreeWireState.closed, .running])
    func emptyWorktreeOffersNewAgent(compact: Bool, state: WorktreeWireState) async throws {
        let host = Host(label: "Mac", baseURL: URL(string: "https://fixture.invalid")!)
        let row = WorktreePanes(path: "/empty", displayName: "Empty", repoDisplayName: "repo", displayBranch: "empty",
            state: state, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        let suite = "empty-agent-menu-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let content: AnyView
        if compact {
            content = AnyView(WorktreeDetailView(host: host, worktree: row, onSelectPane: { _ in }))
        } else {
            content = AnyView(MultiPaneDetailView(host: host, worktree: row, theme: .fallback, focusedPaneId: nil,
                pendingFocusRequests: 0, onFocusRequestsConsumed: {},
                ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                onSelectPane: { _ in }, onBackToWorktrees: {}, workspaceStore: MobileWorkspaceStore(defaults: defaults)))
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let controller = UIHostingController(rootView: NavigationStack { content }
            .environment(\.scenePhase, .inactive)
            .accessibilityElement(children: .contain).environment(\.accessibilityEnabled, true))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        try await waitUntil("empty worktree agent menu") {
            controller.view.layoutIfNeeded()
            return accessibilityObjects(in: controller.view).contains { $0.accessibilityLabel == "New agent" }
        }
        let control = try #require(accessibilityObjects(in: controller.view).first { $0.accessibilityLabel == "New agent" })
        #expect(!control.accessibilityTraits.contains(.notEnabled))
        #expect(control.accessibilityFrame.width >= 44, "frame=\(control.accessibilityFrame)")
        // Screen-coordinate conversion can produce 43.99999999999994 for a 44-point control.
        #expect(control.accessibilityFrame.height >= 44 - 0.001, "frame=\(control.accessibilityFrame)")
    }

    /// The host picker reads `\.remoteConnectionCoordinator`. Without one it
    /// trusts the saved device ID and calls an unpinned host paired; with
    /// RootView's coordinator the missing pin asks the user to pair again.
    @Test("RootView provides its coordinator to the views it hosts", .timeLimit(.minutes(1)))
    func rootViewProvidesItsCoordinator() async throws {
        let suiteName = "root-coordinator-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HostStore(storeURL: directory.appendingPathComponent("hosts.json"))
        try store.add(Host(label: "Unpinned Mac", baseURL: URL(string: "https://fixture.invalid")!,
                           remoteDeviceID: .generate()))
        let gate = BiometricGate(authenticator: BrowserUnlockAuthenticator())
        gate.applicationWillEnterForeground()
        await gate.authenticateOnActivation()
        let root = RootView(hostStore: store, gate: gate, notifications: MobileAgentNotifications(defaults: defaults),
            appState: MobileAppModel(defaults: defaults), notificationIO: .init(fetch: { _ in [] }, reopen: { _, _ in }),
            hostsNeedPins: true)
        let controller = UIHostingController(rootView: root
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.scenePhase, .inactive)
            .environment(\.accessibilityEnabled, true))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        func labels() -> [String] {
            controller.view.layoutIfNeeded()
            var result: [String] = [], pending: [NSObject] = [controller.view], seen: Set<ObjectIdentifier> = []
            while let object = pending.popLast(), seen.count < 4096 {
                guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
                if let label = object.accessibilityLabel { result.append(label) }
                if let view = object as? UIView { pending.append(contentsOf: view.subviews) }
                pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
                pending.append(contentsOf: (object.automationElements ?? []).compactMap { $0 as? NSObject })
                for index in 0..<max(0, min(object.accessibilityElementCount(), 128)) {
                    if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
                }
            }
            return result
        }
        // The row's pairing label is computed synchronously; yielding lets
        // SwiftUI commit the hosted tree without a wall-clock wait.
        for _ in 0..<50 where !labels().contains(where: { $0.contains("Unpinned Mac") }) {
            await Task.yield()
        }
        let row = try #require(labels().first { $0.contains("Unpinned Mac") }, "\(labels())")
        #expect(row.contains("Pair again to connect"), "\(row)")
    }

    // Mount RootView in the hosted, serialized UIKit target. The unhosted
    // model-test runner has no application scene for a real window lifecycle.
    @Test(arguments: [false, true])
    func compactPanePreviewsDoNotBecomeRecentTerminalVisits(isRegularWidth: Bool) async throws {
        let suiteName = "visible-recent-pane-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = MobileAppModel(defaults: defaults)
        let host = Host(label: "Mac", baseURL: URL(string: "https://fixture.invalid")!)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HostStore(storeURL: directory.appendingPathComponent("hosts.json"))
        try store.add(host)
        let row = WorktreePanes(path: "/split", displayName: "Split", repoDisplayName: "Project", displayBranch: "split",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "first", title: "First", attentionText: nil, isBusy: false, attentionSource: nil),
                right: .leaf(sessionName: "second", title: "Second", attentionText: nil, isBusy: false, attentionSource: nil)))
        state.selectedHostId = host.id
        state.latestWorktrees = [row]
        let gate = BiometricGate(authenticator: BrowserUnlockAuthenticator())
        gate.applicationWillEnterForeground()
        await gate.authenticateOnActivation()
        let root = RootView(hostStore: store, gate: gate, notifications: MobileAgentNotifications(defaults: defaults),
            appState: state, notificationIO: .init(fetch: { _ in [row] }, reopen: { _, _ in }))
        let controller = UIHostingController(rootView: root
            .environment(\.horizontalSizeClass, isRegularWidth ? .regular : .compact)
            .environment(\.scenePhase, .inactive))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: isRegularWidth ? 834 : 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // Compact selection opens pane previews. Regular selection mounts
        // the terminal tree. Merely preselecting a leaf is not a compact visit.
        state.selectedWorktreePath = row.path
        state.focusedPaneId = "first"
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(state.recentPanes.entries.isEmpty == !isRegularWidth)
    }

    @Test("Mounted browser polling waits for the complete injected interval", .timeLimit(.minutes(1)))
    func pollingUsesTheInjectedClock() async throws {
        let fixture = try makeButtonFixture(owner: true)
        defer { close(fixture) }
        let clock = fixture.state.pollingClock
        try await waitUntil { clock.hasPendingSleep(for: 3) }
        let previous = fixture.state.offerPolls
        clock.advance(by: 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.state.offerPolls == previous)
        clock.advance(by: 1)
        try await waitUntil { fixture.state.offerPolls == previous + 1 && clock.hasPendingSleep(for: 3) }
    }

    @Test("@spec NOTIF-1.22: When the mobile application initializes, the application shall install its notification delegate before constructing the root view so launch notification responses can be received.")
    func applicationInstallsNotificationDelegateBeforeBuildingRoot() {
        _ = GrafttyMobileApp()
        #expect(UNUserNotificationCenter.current().delegate === MobileAgentNotifications.shared)
    }

    @Test func nativeStopNotificationHasSoundAndActivationRoute() throws {
        let route = MobileStopNotificationRoute(hostID: UUID(), worktreePath: "/task", worktreeID: "task", originDeviceID: nil, paneID: "pane")
        let request = MobileAgentNotifications.request(for: .init(identifier: "stop", pushDelivery: nil, timestamp: .distantPast, title: "Worktree context",
            subtitle: "graftty · rethink-notifications", body: "Built the drawer.", route: route))
        #expect(request.identifier == "stop")
        #expect(request.content.sound != nil)
        #expect(request.trigger == nil)
        #expect(request.content.title == "Worktree context")
        let encoded = try #require(request.content.userInfo["route"] as? String)
        #expect(try JSONDecoder().decode(MobileStopNotificationRoute.self, from: #require(Data(base64Encoded: encoded))) == route)
    }

    @Test("Dismissed automatic previews stay consumed when the pane view is recreated", .timeLimit(.minutes(1)))
    func dismissedPreviewStaysClosedAfterViewRecreation() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, autoPreview: true)
        defer { close(fixture) }
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        try await finishPresentation(in: fixture)
        let reads = fixture.state.reads
        fixture.state.visible = false
        try await waitUntil("original resource button removed") { fixture.state.renderedHidden }
        fixture.state.visible = true
        try await waitForImages(fixture)
        try await pollAgain(fixture)
        #expect(fixture.host.presentedViewController == nil)
        #expect(fixture.state.reads == reads)
    }

    @Test("Automatic preview downloads cancelled before presentation retry when focus returns", .timeLimit(.minutes(1)))
    func cancelledAutomaticPreviewRetriesWhenFocusReturns() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, imageInitiallyAvailable: false, autoPreview: true)
        defer { close(fixture) }
        fixture.state.slowRead = true
        try await pollAgain(fixture, offers: [imageOffer()])
        try await waitUntil { fixture.state.reads > 0 }
        fixture.state.focused = false
        try await waitUntil { fixture.state.cancelledReads == 1 }
        fixture.state.slowRead = false
        fixture.state.focused = true
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        try await finishPresentation(in: fixture)
    }

    @Test("Failed automatic previews do not retry when the pane view is recreated", .timeLimit(.minutes(1)))
    func failedAutomaticPreviewDoesNotRepeatAfterViewRecreation() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, imageInitiallyAvailable: false, autoPreview: true)
        defer { close(fixture) }
        fixture.state.failRead = true
        try await pollAgain(fixture, offers: [imageOffer()])
        try await waitUntil { fixture.host.presentedViewController is UIAlertController }
        let reads = fixture.state.reads
        try await finishPresentation(in: fixture)
        fixture.state.visible = false
        try await waitUntil("original resource button removed") { fixture.state.renderedHidden }
        fixture.state.visible = true
        try await waitForImages(fixture)
        try await pollAgain(fixture)
        #expect(fixture.state.reads == reads)
    }

    @Test("@spec PREVIEW-2.8: When a multi-file preview arrives for the focused owning mobile pane, the application shall automatically download and present the complete collection in order and retain the downloaded snapshots after dismissal for reopening during the session.", .timeLimit(.minutes(1)))
    func collectionAutoOpensAndRetainsEveryFile() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, imageInitiallyAvailable: false, autoPreview: true)
        defer { close(fixture) }
        let group = UUID()
        try await pollAgain(fixture, offers: ["before.png", "after.png"].map {
            RemoteOpenOffer(id: UUID(), filename: $0, byteCount: imageBytes.count, paneSessionName: "pane",
                            previewKind: "file", previewOwnerDeviceID: .init(value: "fixture-phone"), previewGroupID: group)
        })
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        let controller = try #require(quickLook(in: fixture.host.presentedViewController))
        let source = try #require(controller.dataSource)
        #expect(source.numberOfPreviewItems(in: controller) == 2)
        let files = try (0..<2).map { try #require(source.previewController(controller, previewItemAt: $0).previewItemURL) }
        #expect(files.map(\.lastPathComponent) == ["before.png", "after.png"])
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        // Quick Look refreshes its navigation controls when the selected file changes.
        controller.currentPreviewItemIndex = 1
        try await waitUntil { controller.currentPreviewItem?.previewItemURL == files[1] }
        try await finishPresentation(in: fixture)
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("@spec PREVIEW-2.9: When a downloaded mobile preview is dismissed, the application shall retain session-scoped access to its snapshots after host offers expire and pane views are recreated, without downloading again or automatically reopening it.", .timeLimit(.minutes(1)))
    func downloadedPreviewSurvivesAbsentOffersAndViewRecreation() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, autoPreview: true)
        defer { close(fixture) }
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        let controller = try #require(quickLook(in: fixture.host.presentedViewController))
        let source = try #require(controller.dataSource)
        let file = try #require(source.previewController(controller, previewItemAt: 0).previewItemURL)
        try await finishPresentation(in: fixture)
        let reads = fixture.state.reads
        // Model expiry at the host, then destroy the pane's view state.
        try await pollAgain(fixture, offers: [])
        fixture.state.visible = false
        try await waitUntil("original resource button removed") { fixture.state.renderedHidden }
        fixture.state.visible = true
        try await waitForImages(fixture)
        #expect(fixture.host.presentedViewController == nil)
        try activateImages(in: fixture.host.view)
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        let reopened = try #require(quickLook(in: fixture.host.presentedViewController))
        #expect(reopened.dataSource?.previewController(reopened, previewItemAt: 0).previewItemURL == file)
        #expect(try Data(contentsOf: file) == imageBytes)
        #expect(fixture.state.reads == reads)
        try await finishPresentation(in: fixture)
    }

    @Test("@spec IMAGE-2.11: When the mobile pane lacks horizontal room for Preview and Browser, the application shall stack their existing minimum 44-point targets vertically, scroll the column if pane height is insufficient, and keep each action reachable within the clipped pane while retaining horizontal controls in wider panes.", .timeLimit(.minutes(1)), arguments: [CGFloat(78), CGFloat(320)])
    func imageControlsFitClippedPane(paneWidth: CGFloat) async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, paneWidth: paneWidth)
        defer { close(fixture) }
        try await waitForImages(fixture)
        let bounds = fixture.host.view.convert(fixture.host.view.bounds, to: fixture.window.screen.coordinateSpace)
        #expect(abs(bounds.width - paneWidth) < 1)
        let objects = accessibilityObjects(in: fixture.host.view)
        let images = try #require(objects.first { $0.accessibilityLabel == "Preview" })
        let browser = try #require(objects.first { $0.accessibilityLabel == "Browser" })
        for control in [images, browser] {
            let frame = control.accessibilityFrame
            // Screen-coordinate conversion can round a 44-point frame just below 44.
            #expect(frame.width >= 43.99 && frame.height >= 43.99)
            #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "Both full hit targets must remain inside the clipped pane")
            let point = fixture.window.convert(control.accessibilityActivationPoint, from: fixture.window.screen.coordinateSpace)
            let hit = try #require(fixture.window.hitTest(point, with: nil))
            #expect(hit.isDescendant(of: fixture.host.view), "The activation point must hit the pane's actual hosting view")
        }
        if paneWidth == 78 {
            #expect(abs(images.accessibilityFrame.midX - browser.accessibilityFrame.midX) < 1)
            #expect(browser.accessibilityFrame.minY >= images.accessibilityFrame.maxY)
        } else {
            #expect(abs(images.accessibilityFrame.midY - browser.accessibilityFrame.midY) < 1)
            #expect(browser.accessibilityFrame.minX >= images.accessibilityFrame.maxX)
        }
        try #require(images.accessibilityActivate())
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        try await finishPresentation(in: fixture)
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        try await waitUntil { accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Done" } }
        try await finishPresentation(in: fixture)
    }

    @Test("@spec CHROME-2.27: When a mounted mobile browser backgrounds and its ownership snapshot clears during transport suspension, the application shall retain the browser sheet until explicit dismissal or confirmed ownership loss.")
    func mountedBrowserSurvivesClearedOwnershipDuringBackground() async throws {
        let fixture = try makeButtonFixture(owner: true)
        defer { close(fixture) }
        try await waitUntil { accessibilityObjects(in: fixture.host.view).contains { $0.accessibilityLabel == "Browser" } }
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        try await waitForMountedBrowser(in: sheet)
        fixture.state.active = false
        fixture.state.ready = false
        fixture.state.hasSnapshot = false
        fixture.state.owner = false
        try await Task.sleep(for: .milliseconds(500))
        #expect(Bool(fixture.host.presentedViewController === sheet))
        fixture.state.active = true
        try await Task.sleep(for: .milliseconds(100))
        #expect(Bool(fixture.host.presentedViewController === sheet))
        fixture.state.owner = true
        fixture.state.hasSnapshot = true
        fixture.state.ready = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(Bool(fixture.host.presentedViewController === sheet))
        fixture.state.owner = false
        try await waitUntil { fixture.host.presentedViewController == nil }
    }

    @Test("@spec CHROME-2.28: While a retained mobile browser sheet's biometric gate is locked, the application shall hide its page, address, tab metadata, and browser controls until the gate unlocks.")
    func retainedBrowserHidesControlsWhenBiometricGateLocks() async throws {
        let gate = BiometricGate(authenticator: BrowserUnlockAuthenticator(), idleTimeout: 0)
        gate.applicationWillEnterForeground()
        await gate.authenticate()
        try #require(gate.state == .unlocked)
        let fixture = try makeButtonFixture(owner: true)
        defer { close(fixture) }
        fixture.state.gate = gate
        // Without offers, Browser opens the host's Chrome tabs.
        fixture.state.offers = []
        try await waitUntil {
            accessibilityObjects(in: fixture.host.view).contains { $0.accessibilityLabel == "Browser" && $0.accessibilityValue == "0 available resources" }
        }
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        try await waitUntil { accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Open address" } }
        gate.applicationDidEnterBackground()
        gate.applicationWillEnterForeground()
        try #require(gate.state == .locked)
        try await waitUntil("browser controls hidden by lock") {
            !accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Open address" || $0.accessibilityLabel == "Tabs" }
        }
        #expect(Bool(fixture.host.presentedViewController === sheet))
        #expect(!accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Open address" || $0.accessibilityLabel == "Tabs" })
        await gate.authenticate()
        try await waitUntil { accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Open address" } }
    }

    @Test("@spec CHROME-4.16: While the pane's Browser menu or list shows web pages, the application shall offer each page on the device and on the host, naming each, offer the host's Chrome tabs, and enable host choices only while the user controls the pane.", arguments: [true, false])
    func browserMenuOffersBothPlaces(canUseHost: Bool) async throws {
        let page = RemoteOpenOffer(id: UUID(), filename: "Docs", byteCount: 0, url: URL(string: "https://example.com/docs"))
        let file = RemoteOpenOffer(id: UUID(), filename: "notes.pdf", byteCount: 1)
        var opened: [(RemoteOpenOffer, Bool)] = [], hostTabs = 0
        // A list draws the same content as the menu and keeps its items reachable.
        let host = UIHostingController(rootView: List {
            BrowserMenu(place: .init(device: "iPhone", host: "mini"), offers: [page, file], canUseHost: canUseHost,
                        open: { opened.append(($0, $1)) }, openHostTabs: { hostTabs += 1 })
        }.environment(\.accessibilityEnabled, true))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func item(_ label: String) -> NSObject? {
            accessibilityObjects(in: host.view).first { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) }
        }
        try await waitUntil { item("notes.pdf") != nil }
        for label in ["Open on mini", "Chrome on mini"] {
            #expect(try #require(item(label)).accessibilityTraits.contains(.notEnabled) != canUseHost)
        }
        for label in ["Open on iPhone", "notes.pdf"] { try #require(try #require(item(label)).accessibilityActivate()) }
        #expect(opened.map(\.0) == [page, file] && opened.map(\.1) == [false, false])
        guard canUseHost else { return }
        for label in ["Open on mini", "Chrome on mini"] { try #require(try #require(item(label)).accessibilityActivate()) }
        #expect(opened.last?.0 == page && opened.last?.1 == true && hostTabs == 1)
    }

    @Test("The iPhone list of several pages names the place for every choice", .timeLimit(.minutes(1)))
    func resourceListNamesBothPlaces() async throws {
        let fixture = try makeButtonFixture(owner: true)
        defer { close(fixture) }
        let device = RemoteDeviceID(value: "fixture-phone")
        let pages = ["https://example.com/a", "https://example.com/b"].map {
            RemoteOpenOffer(id: UUID(), filename: $0, byteCount: 0, url: URL(string: $0), paneSessionName: "pane", browserOwnerDeviceID: device)
        }
        let file = RemoteOpenOffer(id: UUID(), filename: "notes.pdf", byteCount: 1, paneSessionName: "pane", browserOwnerDeviceID: device)
        for offer in pages { fixture.coordinator.dismissAuthenticationOffer(offer.id) }
        try await waitForBadge(fixture)
        try await pollAgain(fixture, offers: pages + [file])
        try activateBrowser(in: fixture.host.view)
        try await waitUntil("resource list") { fixture.host.presentedViewController is UIAlertController }
        let list = try #require(fixture.host.presentedViewController as? UIAlertController)
        let name = BrowserPlace.thisDevice(host: nil).device
        var expected = ["Chrome on Fixture Mac"]
        for page in pages { expected += ["Open on \(name): \(page.filename)", "Open on Fixture Mac: \(page.filename)"] }
        expected.append("notes.pdf")
        #expect(list.actions.compactMap(\.title).filter { $0 != "Cancel" } == expected)
        try await finishPresentation(in: fixture)
    }

    @Test("A terminal link the user sends to the host opens there without opening on the device", .timeLimit(.minutes(1)), arguments: [true, false])
    func terminalLinkHonorsTheChosenPlace(onHost: Bool) async throws {
        let fixture = try makeButtonFixture(owner: true)
        defer { close(fixture) }
        fixture.state.terminalRequest = TerminalBrowserRequest(
            url: URL(string: "https://example.com/")!,
            scope: .init(hostID: fixture.hostID, worktree: "/fixture", sessionName: "pane", ownerDeviceID: .init(value: "fixture-phone")),
            onHost: onHost)
        try await waitUntil("browser sheet") { fixture.host.presentedViewController != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        func showsHost() -> Bool { accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Open address" } }
        if onHost { try await waitUntil("host Chrome") { showsHost() } }
        else { try await waitUntil("Safari") { sheet.presentedViewController is SFSafariViewController } }
        #expect(showsHost() == onHost)
        #expect((sheet.presentedViewController is SFSafariViewController) == !onHost)
    }

    private struct BrowserUnlockAuthenticator: BiometricAuthenticator {
        func authenticate(reason: String) async -> Result<Void, Error> { .success(()) }
    }

    @Test("@spec IMAGE-2.4: When a mobile preview request arrives for the focused owning pane, the application shall automatically present the file preview once and retain a Preview action for manual reopening after dismissal.", .timeLimit(.minutes(1)))
    func previewsAutoOpenOnceAndCanBeReopened() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true, imageInitiallyAvailable: false, autoPreview: true)
        defer { close(fixture) }
        let incoming = imageOffer()
        let field = UITextField(frame: CGRect(x: 20, y: 40, width: 100, height: 40))
        fixture.parent.view.addSubview(field)
        field.becomeFirstResponder()
        try await waitUntil("preview keyboard focus") { field.isFirstResponder }
        #expect(field.isFirstResponder)
        #expect(!accessibilityObjects(in: fixture.host.view).contains { $0.accessibilityLabel == "Preview" })
        try await pollAgain(fixture, offers: [incoming])
        try await waitForImages(fixture, filename: "image.png")
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        #expect(!field.isFirstResponder)
        let sheet = try #require(fixture.host.presentedViewController)
        try await waitUntil { quickLook(in: sheet) != nil }
        let controller = try #require(quickLook(in: sheet))
        let source = try #require(controller.dataSource)
        let url = try #require(source.previewController(controller, previewItemAt: 0).previewItemURL)
        #expect(FileManager.default.fileExists(atPath: url.path))
        try await finishPresentation(in: fixture)
        #expect(FileManager.default.fileExists(atPath: url.path))
        try await pollAgain(fixture)
        #expect(fixture.host.presentedViewController == nil)
        try await waitForImages(fixture)
        try activateImages(in: fixture.host.view)
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        fixture.state.owner = false
        try await waitUntil { fixture.host.presentedViewController == nil }
    }

    @Test("@spec IMAGE-2.10: While a mobile image preview is mounted, the application shall retain its local file and presentation across temporary scene pauses and system sharing, until actual pane, ownership or offer changes or dismissal.", .timeLimit(.minutes(1)))
    func mountedImageSurvivesScenePause() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true)
        defer { close(fixture) }
        try await waitForImages(fixture)
        try activateImages(in: fixture.host.view)
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        try await waitUntil { !sheet.isBeingPresented && sheet.view.window != nil }
        let controller = try #require(quickLook(in: sheet))
        let url = try #require(controller.dataSource?.previewController(controller, previewItemAt: 0).previewItemURL)
        // Exercise the real share sheet without asking the simulator's file
        // provider extensions to resolve a temporary sandbox URL.
        let image = try #require(UIImage(contentsOfFile: url.path))
        let share = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        share.modalPresentationStyle = .fullScreen
        share.popoverPresentationController?.sourceView = sheet.view
        sheet.present(share, animated: false)
        try await waitUntil("mounted share sheet") {
            !share.isBeingPresented && share.viewIfLoaded?.window != nil
        }
        fixture.state.active = false
        try await Task.sleep(for: .milliseconds(500))
        #expect(Bool(fixture.host.presentedViewController === sheet))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(Bool(sheet.presentedViewController === share))
        share.dismiss(animated: false)
        try await waitUntil("uncovered preview") {
            sheet.presentedViewController == nil && controller.viewIfLoaded?.window != nil
        }
        #expect(Bool(fixture.host.presentedViewController === sheet), "Uncovering an already mounted image must not require an active scene")
        fixture.state.active = true
        try await Task.sleep(for: .milliseconds(500))
        #expect(Bool(fixture.host.presentedViewController === sheet))
        try await finishPresentation(in: fixture)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("@spec IMAGE-2.5: If the latest mobile image changes during download or viewing, then the application shall discard stale bytes, close the old preview and automatically open the replacement when the pane remains focused and owned.", .timeLimit(.minutes(1)))
    func replacementCancelsStaleDownloadAndMountedPreview() async throws {
        let fixture = try makeButtonFixture(owner: true, image: true)
        defer { close(fixture) }
        fixture.state.slowRead = true
        try await waitForImages(fixture)
        try activateImages(in: fixture.host.view)
        try await waitUntil { fixture.state.reads > 0 }
        try await pollAgain(fixture, offers: [imageOffer("replacement.png")])
        try await waitUntil { fixture.state.cancelledReads > 0 }
        fixture.state.slowRead = false
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
        let controller = try #require(quickLook(in: fixture.host.presentedViewController))
        let url = try #require(controller.dataSource?.previewController(controller, previewItemAt: 0).previewItemURL)
        #expect(url.lastPathComponent == "replacement.png")
        try await pollAgain(fixture, offers: [imageOffer("newest.png")])
        try await waitUntil {
            guard let next = quickLook(in: fixture.host.presentedViewController), next !== controller else { return false }
            return next.dataSource?.previewController(next, previewItemAt: 0).previewItemURL?.lastPathComponent == "newest.png"
        }
    }

    @Test("@spec IMAGE-2.6: If a mobile image is unavailable or cannot be downloaded or natively previewed, then the application shall show an actionable image error and allow a later retry.", .timeLimit(.minutes(1)), arguments: [false, true])
    func imageDownloadFailureExplainsRetry(unsupportedPreview: Bool) async throws {
        let fixture = try makeButtonFixture(owner: true, image: true)
        defer { close(fixture) }
        fixture.state.failRead = !unsupportedPreview
        fixture.state.unsupportedPreview = unsupportedPreview
        // This test exercises the manual Preview action. Fresh offers would
        // otherwise start a second download independently of the tap.
        if unsupportedPreview {
            try await pollAgain(fixture, offers: [imageOffer("image.graftty-unknown-preview")], autoPreview: false)
        }
        try await waitForImages(fixture, filename: unsupportedPreview ? "image.graftty-unknown-preview" : "image.png")
        try activateImages(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController is UIAlertController }
        let alert = try #require(fixture.host.presentedViewController as? UIAlertController)
        #expect(alert.message?.contains("graftty preview") == true)
        #expect(alert.message?.contains(unsupportedPreview ? "supported file" : "download") == true)
        try await finishPresentation(in: fixture)
        fixture.state.failRead = false
        fixture.state.unsupportedPreview = false
        if unsupportedPreview { try await pollAgain(fixture, offers: [imageOffer()], autoPreview: false) }
        try await waitForImages(fixture, filename: "image.png")
        try activateImages(in: fixture.host.view)
        try await waitUntil { quickLook(in: fixture.host.presentedViewController) != nil }
    }

    @Test("Image downloads cancel when the originating pane loses focus or its worktree changes", .timeLimit(.minutes(1)), arguments: [false, true])
    func imageDownloadCancelsAfterScopeChange(worktreeChanges: Bool) async throws {
        let fixture = try makeButtonFixture(owner: true, image: true)
        defer { close(fixture) }
        fixture.state.slowRead = true
        try await waitForImages(fixture)
        try activateImages(in: fixture.host.view)
        try await waitUntil { fixture.state.reads > 0 }
        if worktreeChanges { fixture.state.worktree = "/other" }
        else { fixture.state.focused = false }
        try await waitUntil { fixture.state.cancelledReads == 1 }
        #expect(fixture.host.presentedViewController == nil)
    }

    private func imageOffer(_ name: String = "image.png") -> RemoteOpenOffer {
        .init(id: UUID(), filename: name, byteCount: imageBytes.count, paneSessionName: "pane",
              previewKind: "image", previewOwnerDeviceID: .init(value: "fixture-phone"))
    }
    private var imageBytes: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
    }
    private func quickLook(in controller: UIViewController?) -> QLPreviewController? {
        guard let controller else { return nil }
        if let preview = controller as? QLPreviewController { return preview }
        for child in controller.children { if let preview = quickLook(in: child) { return preview } }
        return nil
    }
    private func waitForImages(_ fixture: ButtonFixture, filename: String? = nil) async throws {
        try await waitUntil {
            fixture.host.view.layoutIfNeeded()
            return accessibilityObjects(in: fixture.host.view).contains {
                $0.accessibilityLabel == "Preview" && (filename == nil || $0.accessibilityValue == filename)
            }
        }
    }
    private func activateImages(in view: UIView) throws {
        let button = try #require(accessibilityObjects(in: view).first { $0.accessibilityLabel == "Preview" })
        try #require(button.accessibilityActivate())
    }

    @Test("A mounted browser survives scene pauses and remains retryable after its actual host is removed", .timeLimit(.minutes(1)))
    func mountedFreshHostRetainsSheetDuringScenePause() async throws {
        let fixture = try makeButtonFixture(owner: true, authentication: false)
        defer { close(fixture) }
        try await waitForBadge(fixture)
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        try await waitForMountedBrowser(in: sheet)
        fixture.state.active = false
        try await Task.sleep(for: .milliseconds(500))
        fixture.state.active = true
        try await Task.sleep(for: .milliseconds(500))
        #expect(Bool(fixture.host.presentedViewController === sheet))
        // Remove the browser source through SwiftUI, as pane navigation does.
        fixture.state.visible = false
        try await waitUntil { fixture.host.presentedViewController == nil }
        fixture.state.visible = true
        try await waitForBadge(fixture)
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let retry = try #require(fixture.host.presentedViewController)
        try await waitUntil { !retry.isBeingPresented && retry.view.window != nil }
        try await waitUntil("the page opens on the device") {
            (retry.presentedViewController as? SFSafariViewController).map { !$0.isBeingPresented } == true
        }
        #expect(Bool(fixture.host.presentedViewController === retry), "Safari must not abandon its underlying browser")
        let safari = try #require(retry.presentedViewController as? SFSafariViewController)
        #expect(safari.delegate?.safariViewController?(safari, activityItemsFor: URL(string: "https://provider.invalid/page")!, title: nil)
            .map(\.activityTitle) == ["Open on Fixture Mac"])
        safari.delegate?.safariViewControllerDidFinish?(safari)
        try await waitUntil("Done returns to the terminal") { fixture.host.presentedViewController == nil }
    }
    @Test("@spec CHROME-2.18: While the terminal browser control is visible, the application shall use the same primary glyph and plain button styling as Back, with Liquid Glass on iOS 26 and newer and translucent material on earlier versions while preserving its available-resource badge, busy indication and accessibility.", arguments: [0, 3])
    func browserUsesSharedFloatingStyle(availableCount: Int) async throws {
        let image = try await render(RemoteOpenButton.floatingControl(
            availableCount: availableCount, isBusy: false, action: {}), name: "browser-\(availableCount)")
        let pixels = try glyphPixels(image)
        if availableCount == 0 {
            let back = try await render(TerminalFloatingGlyphButton(
                systemName: "chevron.left", accessibilityLabel: "Back", action: {}), name: "back")
            let reference = try glyphPixels(back)
            #expect(pixels.blue == reference.blue)
            #expect(reference.visible >= 4)
        }
        #expect(pixels.blue == 0, "Browser glyph must use Back's primary foreground, not accent blue")
        #expect(pixels.visible >= 4, "The rendered globe must be visible")
        #expect(availableCount == 0 ? pixels.totalBlue == 0 : pixels.totalBlue >= 4,
                "Only a nonempty resource badge uses the accent tint")
    }

    @Test("The busy browser control keeps its shared foreground and resource badge")
    func busyControlKeepsSharedForeground() async throws {
        let image = try await render(RemoteOpenButton.floatingControl(
            availableCount: 3, isBusy: true, action: {}), name: "browser-busy")
        let pixels = try glyphPixels(image)
        #expect(pixels.blue == 0)
        #expect(pixels.visible >= 4, "The busy indicator must be visible")
        #expect(pixels.totalBlue >= 4, "The resource badge remains visible while busy")
    }

    @Test("@spec CHROME-2.22: When the badged browser control has an abandoned presentation reservation, the application shall allow an authorized retry to present the originating browser after foreground or follower-to-owner transitions.", .timeLimit(.minutes(1)), arguments: [false, true])
    func interruptedBadgedButtonRemainsRetryable(followerFirst: Bool) async throws {
        let fixture = try makeButtonFixture(owner: !followerFirst, pending: true)
        defer { close(fixture) }
        try await waitForBadge(fixture)
        if followerFirst {
            fixture.state.owner = true
            try await waitForBadge(fixture)
        }
        try activateBrowser(in: fixture.host.view)
        // Remove the retained hosting controller synchronously, before the
        // SwiftUI update can mount the requested sheet and owe onDismiss.
        fixture.host.willMove(toParent: nil)
        fixture.host.view.removeFromSuperview()
        fixture.host.removeFromParent()
        fixture.state.active = false
        try await Task.sleep(for: .milliseconds(150))
        #expect(fixture.host.presentedViewController == nil)
        fixture.state.active = true
        attach(fixture)
        try await waitForBadge(fixture)
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let sheet = try #require(fixture.host.presentedViewController)
        #expect(!(sheet is UIAlertController), "Retry must present the browser rather than silently return")
        try await waitForMountedBrowser(in: sheet)
        fixture.state.owner = false
        try await waitUntil { fixture.host.presentedViewController == nil }
        // UIKit removes the controller before SwiftUI delivers its dismissal
        // callback and installs the newly authorized button action.
        try await Task.sleep(for: .milliseconds(100))
        fixture.state.owner = true
        try await waitForBadge(fixture)
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let retry = try #require(fixture.host.presentedViewController)
        try await waitForMountedBrowser(in: retry)
        try await finishPresentation(in: fixture)
    }

    @Test("@spec CHROME-2.21: If a manual browser action is rejected for unavailable presentation or stale pane authorization, then the application shall display actionable feedback instead of silently ignoring the tap.", .timeLimit(.minutes(1)), arguments: [true, false])
    func unavailableBadgedButtonExplainsRejection(unowned: Bool) async throws {
        let fixture = try makeButtonFixture(owner: !unowned)
        fixture.state.ready = unowned
        defer { close(fixture) }
        try await waitForBadge(fixture)
        try activateBrowser(in: fixture.host.view)
        try await waitUntil { fixture.host.presentedViewController != nil }
        let alert = try #require(fixture.host.presentedViewController as? UIAlertController)
        #expect(alert.title == "Could not open resource")
        #expect(alert.message?.contains(unowned ? "control" : "Reconnect") == true)
        try await finishPresentation(in: fixture)
    }

    @MainActor @Observable
    final class ButtonState {
        var owner: Bool
        var active = true
        var ready = true
        var hasSnapshot = true
        var gate: BiometricGate?
        var visible = true
        var renderedHidden = false
        let pollingClock = VirtualClock()
        var offerPolls = 0
        var offers: [RemoteOpenOffer] = []
        var slowRead = false
        var failRead = false
        var unsupportedPreview = false
        var reads = 0
        var cancelledReads = 0
        var worktree = "/fixture"
        var focused = true
        var terminalRequest: TerminalBrowserRequest?
        init(owner: Bool) { self.owner = owner }
    }
    private struct ButtonFixture {
        let window: UIWindow
        let parent: UIViewController
        let host: UIHostingController<AnyView>
        let state: ButtonState
        let coordinator: RemoteConnectionCoordinator
        let hostID: UUID
        let previous: UIWindow?
        let directory: URL
    }

    private func makeButtonFixture(owner: Bool, pending: Bool = false, authentication: Bool = true,
                                   image: Bool = false, imageInitiallyAvailable: Bool = true, paneWidth: CGFloat? = nil, autoPreview: Bool = false,
                                   previewLibrary: Bool = false) throws -> ButtonFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let coordinator = RemoteConnectionCoordinator(directory: directory, connectionsAllowedInitially: false)
        let host = Host(label: "Fixture Mac", baseURL: URL(string: "https://host.invalid")!)
        let device = RemoteDeviceID(value: "fixture-phone")
        let offer = RemoteOpenOffer(id: UUID(), filename: "Sign in", byteCount: 0,
            url: URL(string: authentication
                     ? "https://provider.invalid/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A43210%2Fcallback&state=unchanged"
                     : "https://provider.invalid/page"),
            paneSessionName: "pane", browserOwnerDeviceID: device)
        // Keep a real badge while suppressing automatic presentation. The
        // fixture exercises the user's explicit SwiftUI button action.
        coordinator.dismissAuthenticationOffer(offer.id)
        var presentation = ChromeOfferPresentation()
        // Explicitly begin a request without providing a sheet. This models
        // the abandoned reservation separately from SwiftUI's mount timing.
        if pending { _ = presentation.begin(offer.id) }
        let state = ButtonState(owner: owner)
        state.offers = image && !imageInitiallyAvailable ? [] : [image ? imageOffer() : offer]
        // Most fixtures exercise reopening a preview the user has already dismissed.
        if !autoPreview, image {
            for offer in state.offers { coordinator.completePreviewAutoOpen(offer.id) }
        }
        let button = ButtonFixtureView(state: state, coordinator: coordinator, host: host, imageBytes: imageBytes,
                                      device: device, initialPresentation: presentation, paneWidth: paneWidth, previewLibrary: previewLibrary)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let parent = UIViewController()
        parent.view.backgroundColor = .black
        window.rootViewController = parent
        window.makeKeyAndVisible()
        let fixture = ButtonFixture(window: window, parent: parent, host: UIHostingController(rootView: AnyView(button)),
                                    state: state, coordinator: coordinator, hostID: host.id, previous: previous, directory: directory)
        attach(fixture)
        if let paneWidth {
            fixture.host.view.frame = CGRect(x: 20, y: 100, width: paneWidth, height: 200)
            fixture.host.view.layoutIfNeeded()
        }
        return fixture
    }

    private struct ButtonFixtureView: View {
        let state: ButtonState
        let coordinator: RemoteConnectionCoordinator
        let host: Host
        let imageBytes: Data
        let device: RemoteDeviceID
        let initialPresentation: ChromeOfferPresentation
        let paneWidth: CGFloat?
        var previewLibrary = false
        var body: some View {
            if state.visible {
                let button = RemoteOpenButton(host: host, worktree: state.worktree, coordinator: coordinator, sessionName: "pane",
                    ownerDeviceID: state.owner ? device : nil, isActive: state.active,
                    managementTransport: { request, requestedHost in
                        #expect(requestedHost.id == host.id)
                        if case .openResource(_, .read) = request {
                            state.reads += 1
                            if state.slowRead {
                                do { try await Task.sleep(for: .seconds(4)) }
                                catch { state.cancelledReads += 1; throw error }
                            }
                            if state.failRead { return .error(code: "unavailable", message: "Unavailable", forceAllowed: false, shortStatus: nil) }
                            return .openResource(.chunk(state.unsupportedPreview ? Data(repeating: 0, count: imageBytes.count) : imageBytes))
                        }
                        state.offerPolls += 1
                        return .openResource(.offers(state.offers))
                    }, pollingClock: state.pollingClock, browserConnectionReady: state.ready, isPaneFocused: state.focused, hasOwnershipSnapshot: state.hasSnapshot,
                    showsPreviewLibrary: previewLibrary,
                    leadingControl: previewLibrary ? AnyView(AgentViewSwitch(mode: .chat, size: AgentViewSwitch.touchSize,
                                                                             foreground: .primary, onFlip: {})) : nil,
                    isPaneOwner: { state.owner }, canPresentAuthentication: { true }, terminalRequest: Bindable(state).terminalRequest, chromePresentation: initialPresentation)
                    .environment(\.scenePhase, state.active ? .active : .background)
                    .environment(\.accessibilityEnabled, true)
                    .environment(\.biometricGate, state.gate)
                    .environment(\.remoteConnectionCoordinator, coordinator)
                    .environment(\.openWorktreeContext, previewLibrary ? {} : nil)
                    // Keep the real sheet lifecycle and target/action dispatch,
                    // without waiting for UIKit transition animations.
                    .transaction { $0.disablesAnimations = true }
                if let paneWidth {
                    Color.black.frame(width: paneWidth, height: 200)
                        .overlay(alignment: .topTrailing) {
                            button.modifier(TerminalFloatingControlPlacement()).padding(.trailing, 12)
                        }
                        .clipped()
                        .accessibilityElement(children: .contain)
                } else { button }
            } else {
                // A covering sheet can also trigger the button's onDisappear.
                // Only this branch proves SwiftUI actually removed the button.
                Color.clear.onAppear { state.renderedHidden = true }
            }
        }
    }

    private func attach(_ fixture: ButtonFixture) {
        fixture.parent.addChild(fixture.host)
        fixture.parent.view.addSubview(fixture.host.view)
        fixture.host.view.frame = fixture.parent.view.bounds
        fixture.host.didMove(toParent: fixture.parent)
        fixture.host.view.layoutIfNeeded()
    }
    private func close(_ fixture: ButtonFixture) {
        fixture.host.dismiss(animated: false)
        fixture.window.isHidden = true
        fixture.window.rootViewController = nil
        fixture.previous?.makeKey()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    private func finishPresentation(in fixture: ButtonFixture) async throws {
        if let presented = fixture.host.presentedViewController {
            if presented is UIAlertController {
                try await waitUntil("mounted alert") {
                    !presented.isBeingPresented && presented.viewIfLoaded?.window != nil
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    presented.dismiss(animated: false) { continuation.resume() }
                }
                try await waitUntil("dismissed alert") { presented.viewIfLoaded?.window == nil }
            } else {
                if let image = quickLook(in: presented) {
                    try await waitUntil { image.view.window != nil && !presented.isBeingPresented }
                    let navigation = try #require(image.navigationController)
                    #expect(!navigation.isNavigationBarHidden)
                    let items = (image.navigationItem.leftBarButtonItems ?? []) + (image.navigationItem.rightBarButtonItems ?? [])
                    let done = try #require(items.first { $0.accessibilityLabel == "Done" })
                    #expect(done.title == "Done")
                    #expect(done.accessibilityLabel == "Done")
                    let action = try #require(done.action)
                    try #require(UIApplication.shared.sendAction(action, to: done.target, from: done, for: nil),
                                 "Dismiss through the mounted native bar button's target/action")
                } else {
                    try await waitUntil { accessibilityObjects(in: presented.view).contains { $0.accessibilityLabel == "Done" } }
                    let button = try #require(accessibilityObjects(in: presented.view).first { $0.accessibilityLabel == "Done" })
                    try #require(button.accessibilityActivate(), "Dismiss using the actual resource Done action")
                }
            }
        }
        try await waitUntil("resource dismissal") { fixture.host.presentedViewController == nil }
        // UIKit clears the controller before SwiftUI delivers onDismiss.
        try await Task.sleep(for: .milliseconds(50))
    }
    private func pollAgain(_ fixture: ButtonFixture, offers: [RemoteOpenOffer]? = nil, autoPreview: Bool = true) async throws {
        let clock = fixture.state.pollingClock
        try await waitUntil { clock.hasPendingSleep(for: 3) }
        let previous = fixture.state.offerPolls
        if let offers {
            if !autoPreview {
                for offer in offers where offer.isNativePreview { fixture.coordinator.completePreviewAutoOpen(offer.id) }
            }
            fixture.state.offers = offers
        }
        clock.advance(by: 3)
        try await waitUntil { fixture.state.offerPolls > previous && clock.hasPendingSleep(for: 3) }
        guard offers?.isEmpty != false else { return }
        // Preserve the original post-poll observation window for negative UI
        // assertions. Only the polling clock advances; UIKit still runs normally.
        try await Task.sleep(for: .milliseconds(200))
    }

    private func waitUntil(_ stage: String = "hosted browser condition", sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        // UIKit presentation and Quick Look's simulator extension still run
        // on real time; the offer polling clock is controlled by each fixture.
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), "Timed out waiting for \(stage)", sourceLocation: sourceLocation)
    }
    private func waitForBadge(_ fixture: ButtonFixture) async throws {
        do {
            try await waitUntil {
                fixture.host.view.layoutIfNeeded()
                return accessibilityObjects(in: fixture.host.view).contains {
                    $0.accessibilityLabel == "Browser" && $0.accessibilityValue == "1 available resources"
                }
            }
            // Let SwiftUI publish the action closure after an ownership change.
            try await Task.sleep(for: .milliseconds(30))
        } catch {
            print("Browser fixture accessibility:", accessibilityObjects(in: fixture.host.view).map {
                "\(type(of: $0)) label=\($0.accessibilityLabel ?? "nil") value=\($0.accessibilityValue ?? "nil")"
            })
            throw error
        }
    }
    private func waitForMountedBrowser(in sheet: UIViewController) async throws {
        try await waitUntil { !sheet.isBeingPresented && sheet.view.window != nil }
        // UIKit can finish presenting before SwiftUI mounts the sheet's content, most often on iPad.
        try await waitUntil("mounted browser Done control") {
            accessibilityObjects(in: sheet.view).contains { $0.accessibilityLabel == "Done" }
        }
    }
    private func activateBrowser(in view: UIView) throws {
        let button = try #require(accessibilityObjects(in: view).first { $0.accessibilityLabel == "Browser" })
        try #require(button.accessibilityActivate(), "Activate the actual SwiftUI browser button")
    }
    private func accessibilityObjects(in root: NSObject) -> [NSObject] {
        var result: [NSObject] = [], pending = [root], seen: Set<ObjectIdentifier> = []
        while let object = pending.popLast(), result.count < 4096 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            result.append(object)
            if let view = object as? UIView { pending.append(contentsOf: view.subviews) }
            pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
            pending.append(contentsOf: (object.automationElements ?? []).compactMap { $0 as? NSObject })
            let count = max(0, min(object.accessibilityElementCount(), 128))
            for index in 0..<count {
                if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
            }
        }
        return result
    }

    private func render(_ button: some View, name: String) async throws -> UIImage {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let parent = UIViewController()
        parent.view.backgroundColor = .black
        window.rootViewController = parent
        window.makeKeyAndVisible()
        let host = UIHostingController(rootView: button.padding(14).frame(width: 72, height: 72)
            .environment(\.colorScheme, .dark).tint(.blue))
        parent.addChild(host)
        parent.view.addSubview(host.view)
        host.view.frame = CGRect(x: 20, y: 100, width: 72, height: 72)
        host.didMove(toParent: parent)
        host.view.backgroundColor = .black
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            #expect(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-browser-control-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #require(image.pngData()).write(to: directory.appendingPathComponent(name + ".png"))
        return image
    }

    private func glyphPixels(_ image: UIImage) throws -> (blue: Int, visible: Int, totalBlue: Int) {
        let cgImage = try #require(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: cgImage.width, height: cgImage.height,
                bitsPerComponent: 8, bytesPerRow: cgImage.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        }
        var blue = 0, visible = 0, totalBlue = 0
        for index in stride(from: 0, to: bytes.count, by: 4) {
            if Int(bytes[index + 2]) > Int(bytes[index]) + 40,
               Int(bytes[index + 2]) > Int(bytes[index + 1]) + 25 { totalBlue += 1 }
        }
        // Ignore the deliberately tinted resource badge outside the glyph.
        for y in 26..<47 { for x in 26..<43 {
            let index = (y * cgImage.width + x) * 4
            let red = Int(bytes[index]), green = Int(bytes[index + 1]), value = Int(bytes[index + 2])
            if value > red + 40, value > green + 25 { blue += 1 }
            if max(red, green, value) > 130 { visible += 1 }
        } }
        return (blue, visible, totalBlue)
    }

    @Test("@spec PREVIEW-2.10: While a native preview covers a mobile terminal, the application shall preserve its live terminal channel and mounted session through presentation and dismissal, and perform normal pane cleanup only when the pane is actually removed.", .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func nativePreviewPreservesTerminalConnection(embedded: Bool, retained: Bool) async throws {
        let socket = PreviewLifecycleSocket()
        let client = SessionClient(sessionName: "preview-lifecycle", webSocketFactory: { socket })
        client.start()
        defer { client.stop() }
        try await waitUntil("live terminal") { client.isOwner }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let pairedHost = Host(label: "Mac", baseURL: URL(string: "https://mac.invalid")!)
        let pool = retained ? RetainedPaneClientPool<RetainedMobilePane>() : nil
        let key = RetainedPaneClientPool<RetainedMobilePane>.Key(hostID: pairedHost.id, sessionName: client.sessionName)
        _ = pool?.acquire(key) { RetainedMobilePane(client: client) }
        defer { pool?.stopAll() }
        func terminal() -> AnyView {
            AnyView(SingleSessionView(
                step: SessionStep(host: pairedHost,
                                  sessionName: "preview-lifecycle", title: "Shell"),
                navigationPath: .constant(NavigationPath()), isFullScreen: !embedded,
                isEmbeddedPane: embedded, retainedPanes: pool, initialClient: client,
                initialController: MobileTerminalControllerFactory.make(configText: "font-size = 14"))
                .id(UUID())
                .environment(\.scenePhase, .inactive)
                .environment(\.horizontalSizeClass, embedded ? .regular : .compact))
        }
        let host = UIHostingController(rootView: terminal())
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKeyAndVisible() }
        let session = client.session
        let container = try await terminalContainer(in: host.view)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("Preview without dropping the terminal".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = NativeImagePreview.Coordinator(url: url, dismiss: {})
        let preview = NativeImagePreview.makeController(coordinator: source)
        preview.modalPresentationStyle = .fullScreen
        host.present(preview, animated: false)
        try await waitUntil("native Quick Look presentation") { preview.view.window != nil }
        try #require(preview.topViewController is QLPreviewController)
        try await Task.sleep(for: .milliseconds(150))
        #expect(socket.closeCount == 0)
        #expect(client.isOwner)
        #expect(client.session === session)
        #expect(container.agentCompletion != nil)
        #expect(container.committedSoftwareInput != nil)
        preview.dismiss(animated: false)
        try await waitUntil("native Quick Look dismissal") { host.presentedViewController == nil }
        let returnedContainer = try await terminalContainer(in: host.view)
        #expect(returnedContainer === container)
        #expect(socket.closeCount == 0)
        if retained {
            let previousCompletion = try #require(container.agentCompletion)
            host.rootView = terminal()
            try await waitUntil("replacement terminal controls") {
                host.view.layoutIfNeeded()
                return container.agentCompletion != nil && container.agentCompletion !== previousCompletion
            }
            let replacementContainer = try await terminalContainer(in: host.view)
            #expect(replacementContainer === container)
            try await Task.sleep(for: .milliseconds(150))
            let replacementCompletion = try #require(container.agentCompletion)
            #expect(replacementCompletion !== previousCompletion)
            #expect(container.committedSoftwareInput != nil)
            #expect(socket.closeCount == 0)
        }
        host.rootView = AnyView(Color.clear)
        if retained {
            try await waitUntil("retained pane controls detached after removal") { container.agentCompletion == nil }
            #expect(socket.closeCount == 0)
        } else {
            try await waitUntil("channel closed after actual pane removal") { socket.closeCount == 1 }
        }
    }

    enum LocalhostLinkSource { case reported, openLink, openOnHost, chat }

    /// Receives the action a link inside the pane's Chat uses.
    private struct OpenURLProbe: View {
        let found: (OpenURLAction) -> Void
        @Environment(\.openURL) private var openURL
        var body: some View { Color.clear.onAppear { found(openURL) } }
    }

    /// Mounts panes that record each localhost link they send to their host.
    @MainActor
    fileprivate final class LinkPanes {
        let host: Host
        let feed = MultiHostFeed(coordinator: nil)
        let pool = RetainedPaneClientPool<RetainedMobilePane>()
        let gate = BiometricGate(idleTimeout: 0)
        let defaults: UserDefaults
        private(set) var opened: [MobileAgentLink] = []
        private let suite = "localhost-links-\(UUID())"
        private var clients: [SessionClient] = []
        private(set) var sockets: [PreviewLifecycleSocket] = []
        private(set) var window: UIWindow?
        private var previous: UIWindow?
        var controller: UIViewController { window!.rootViewController! }

        init(deviceID: RemoteDeviceID? = .init(value: "mini"), host: Host? = nil) throws {
            self.host = host ?? Host(label: "mini", baseURL: URL(string: "https://fixture.invalid")!, remoteDeviceID: deviceID)
            defaults = try #require(UserDefaults(suiteName: suite))
            feed.setHosts([self.host])
        }

        func report(_ rows: WorktreePanes...) {
            feed.receive(.frame(.snapshot(rows, sidebar: SidebarSnapshot(projects: []))), from: host)
        }

        /// `reportsControl` lets the host say which device controls the pane.
        func startClient(_ session: String, reportsControl: Bool = false,
                         clock: any GrafttyMobileKit.Clock = SessionClient.productionClock()) -> SessionClient {
            let socket = PreviewLifecycleSocket(supportsWebControlTextFrames: reportsControl)
            sockets.append(socket)
            let client = SessionClient(sessionName: session, webSocketFactory: { socket }, clock: clock)
            client.start()
            clients.append(client)
            _ = pool.acquire(.init(hostID: host.id, sessionName: session)) { RetainedMobilePane(client: client) }
            return client
        }

        /// `followsWindow` takes the width from the window, as the app does, so that `setWidth` can change it.
        func mount(_ content: some View, iPad: Bool, width: CGFloat? = nil, height: CGFloat? = nil,
                   coordinator: RemoteConnectionCoordinator? = nil, followsWindow: Bool = false) throws {
            gate.savedHostsChanged(.empty)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            previous = scene.windows.first { $0.isKeyWindow }
            let window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            if let width { window.frame.size.width = width }
            if let height { window.frame.size.height = height }
            self.window = window
            if followsWindow { setWidth(iPad ? .regular : .compact) }
            window.rootViewController = UIHostingController(rootView: content
                .environment(\.multiHostFeed, feed)
                .environment(\.retainedMobilePanes, pool)
                .environment(\.remoteConnectionCoordinator, coordinator ?? .init(connectionsAllowedInitially: false))
                .environment(\.biometricGate, gate)
                .environment(\.scenePhase, .active)
                .transformEnvironment(\.horizontalSizeClass) { if !followsWindow { $0 = iPad ? .regular : .compact } }
                .environment(\.accessibilityEnabled, true)
                .environment(\.agentPageTransport, .init(load: { [weak self] in
                    self?.opened.append($0)
                    throw AgentLink.Failure("Recorded")
                })))
            window.makeKeyAndVisible()
        }

        /// Resizes the window as the system does, with the new layout drawn in the same turn.
        func setWidth(_ sizeClass: UserInterfaceSizeClass) {
            guard let window else { return }
            let full = window.windowScene?.coordinateSpace.bounds.width ?? window.frame.width
            window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
            window.frame.size.width = sizeClass == .regular ? max(full, 1000) : min(full, 430)
            window.layoutIfNeeded()
        }

        func close() {
            window?.rootViewController?.dismiss(animated: false)
            window?.isHidden = true
            window?.rootViewController = nil
            previous?.makeKey()
            pool.stopAll()
            clients.forEach { $0.stop() }
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private func open(_ url: URL, from source: LocalhostLinkSource, in container: TerminalInputContainerView) throws {
        if source == .reported { return container.openURL(url) }
        container.longPressURL = url
        let title = source == .openLink ? "Open Link" : "Open on mini"
        let action = try #require(container.longPressMenuForTesting(hasPasteContent: false)
            .children.compactMap { $0 as? UIAction }.first { $0.title == title })
        let button = UIButton()
        button.addAction(action, for: .touchUpInside)
        button.sendActions(for: .touchUpInside)
    }

    @Test("@spec PORTS-5.70: When a user opens a link to localhost, ::1, a 127.0.0.0/8 address or an address that means something else on each machine from the terminal’s Open Link action, its action naming the host, or Chat, the application shall find the pane's worktree in its host's latest report at that moment, so the link opens the same way from an iPhone terminal and an iPad pane.", .timeLimit(.minutes(1)), arguments: [
        (false, LocalhostLinkSource.reported, "localhost"), (false, .openLink, "localhost"), (false, .openOnHost, "localhost"),
        (true, .reported, "localhost"), (true, .openLink, "localhost"), (true, .openOnHost, "localhost"), (true, .chat, "localhost"),
        (false, .reported, "[::1]"), (false, .openLink, "[::1]"), (false, .openOnHost, "[::1]"), (true, .chat, "[::1]"),
        (false, .reported, "127.0.0.10"), (false, .openLink, "127.0.0.10"), (false, .openOnHost, "127.0.0.10"),
        (false, .reported, "127.1"), (false, .openLink, "[::ffff:7f00:1]"), (true, .chat, "2130706433"),
        (false, .reported, "0.0.0.0"), (false, .openLink, "0"), (true, .chat, "0"),
    ])
    func localhostLinksOpenFromEveryPane(iPad: Bool, source: LocalhostLinkSource, address: String) async throws {
        let panes = try LinkPanes()
        defer { panes.close() }
        let client = panes.startClient("agent")
        try await waitUntil("live terminal") { client.isOwner }
        let agent = AgentSessionInfo(id: "agent", name: "Codex", provider: "codex", status: "running", sessionName: "agent", chatAvailable: true)
        func row(_ name: String) -> WorktreePanes {
            WorktreePanes(path: "/links", displayName: name, repoDisplayName: "App", displayBranch: "links",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "agent", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil), agents: [agent])
        }
        panes.report(row("First"))
        let url = try #require(URL(string: "http://\(address):3000/a?b=1&redirect_uri=http%3A%2F%2Flocalhost%3A9999%2Fcb"))
        var chatAction: OpenURLAction?
        let step = SessionStep(host: panes.host, worktreePath: "/links", sessionName: "agent", title: "Codex")
        let content: AnyView
        if source == .chat {
            content = AnyView(SingleSessionView(step: step, navigationPath: .constant(NavigationPath()), isFullScreen: false,
                isEmbeddedPane: true, embeddedPaneBanner: AnyView(OpenURLProbe { chatAction = $0 }),
                embeddedChatAgent: agent, embeddedChatModel: AgentChatModel(), retainedPanes: panes.pool, initialClient: client))
        } else if iPad {
            content = AnyView(MultiPaneDetailView(host: panes.host, worktree: row("First"), theme: .fallback, focusedPaneId: "agent",
                pendingFocusRequests: 0, onFocusRequestsConsumed: {},
                ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                onSelectPane: { _ in }, onBackToWorktrees: {}, workspaceStore: MobileWorkspaceStore(defaults: panes.defaults)))
        } else {
            content = AnyView(SingleSessionView(step: step, navigationPath: .constant(NavigationPath()), retainedPanes: panes.pool, initialClient: client))
        }
        try panes.mount(content, iPad: iPad)
        if source == .chat {
            try await waitUntil("Chat's link action") { chatAction != nil }
            panes.report(row("Second"))
            chatAction?(url)
        } else {
            let container = try await terminalContainer(in: panes.controller.view)
            panes.report(row("Second"))
            try open(url, from: source, in: container)
        }
        try await waitUntil("the host's check of the link") { !panes.opened.isEmpty }
        let link = try #require(panes.opened.first)
        #expect(link.url == url && link.host?.id == panes.host.id && link.session == "agent")
        #expect(link.worktree?.displayName == "Second")
        #expect(link.onHost == (source == .openOnHost))
    }

    /// Two terminals side by side. Selecting one focuses it, as the iPad's root view does.
    private struct SplitPanes: View {
        let panes: LinkPanes
        let worktree: WorktreePanes
        let store: MobileWorkspaceStore
        let selected: (String) -> Void
        @State private var focused = "left"
        var body: some View {
            MultiPaneDetailView(host: panes.host, worktree: worktree, theme: .fallback, focusedPaneId: focused,
                pendingFocusRequests: 0, onFocusRequestsConsumed: {},
                ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                onSelectPane: { focused = $0; selected($0) }, onBackToWorktrees: {}, workspaceStore: store)
        }
    }

    @Test("@spec PORTS-5.72: When a user opens a localhost link in an iPad pane that is not focused, the application shall focus the pane and open the link on the first try; if this device does not control that pane, then the application shall explain why instead of opening the link.", .timeLimit(.minutes(1)), arguments: [
        (LocalhostLinkSource.reported, true), (.openLink, true), (.openOnHost, true), (.reported, false), (.openLink, false),
    ])
    func unfocusedPaneOpensALinkOnTheFirstTry(source: LocalhostLinkSource, controlled: Bool) async throws {
        let panes = try LinkPanes()
        defer { panes.close() }
        let left = panes.startClient("left"), right = panes.startClient("right", reportsControl: !controlled)
        try await waitUntil("live terminals") { left.isOwner && right.connectionState == .live }
        let agents = ["left", "right"].map {
            AgentSessionInfo(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0)
        }
        func leaf(_ name: String) -> PaneLayoutNode {
            .leaf(sessionName: name, title: name, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        let row = WorktreePanes(path: "/links", displayName: "Links", repoDisplayName: "App", displayBranch: "links",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("left"), right: leaf("right")), agents: agents)
        panes.report(row)
        let store = MobileWorkspaceStore(defaults: panes.defaults)
        store.update(hostID: panes.host.id, worktree: row) { layout in
            guard let group = layout.group(containing: "left") else { return }
            layout.split("right", beside: group.id, edge: .right)
            layout.select("left")
        }
        var focused = "left"
        try panes.mount(SplitPanes(panes: panes, worktree: row, store: store) { focused = $0 }, iPad: true)
        var containers: [TerminalInputContainerView] = []
        func find(_ view: UIView) -> [TerminalInputContainerView] {
            (view as? TerminalInputContainerView).map { [$0] } ?? view.subviews.flatMap(find)
        }
        try await waitUntil("two mounted terminals") {
            panes.controller.view.layoutIfNeeded()
            containers = find(panes.controller.view).filter { ($0.terminalGridMetrics?.columns ?? 0) > 0 }
            return containers.count == 2
        }
        if !controlled {
            right.handleTextFrame(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
                sessionName: "right", ownerClientID: .init("desktop"), ownerKind: .mac, grid: .init(cols: 80, rows: 24), epoch: 1)).encoded())
        }
        try #require(right.isOwner == controlled)
        try await Task.sleep(for: .milliseconds(200))
        let unfocused = try #require(containers.max { $0.convert(CGPoint.zero, to: nil).x < $1.convert(CGPoint.zero, to: nil).x })
        #expect(focused == "left")
        unfocused.simulateAnyTouchBeganForTesting()
        #expect(focused == "right")
        // The finger lifts from a quick tap.
        try await Task.sleep(for: .milliseconds(50))
        try open(URL(string: "http://localhost:3000/a")!, from: source, in: unfocused)
        if controlled {
            try await waitUntil("the host's check of the link") { !panes.opened.isEmpty }
            #expect(panes.opened.map(\.session) == ["right"])
        } else {
            try await waitUntil("the reason") {
                (panes.controller.presentedViewController as? UIAlertController)?.message?.contains("take control") == true
            }
            #expect(panes.opened.isEmpty)
        }
    }

    @Test("@spec PORTS-5.73: If a user opens a localhost link from a terminal whose pane is missing from its host's latest report, then the application shall say so rather than ask the user to take control of the pane.", .timeLimit(.minutes(1)))
    func aPaneMissingFromTheHostsReportIsExplained() async throws {
        let panes = try LinkPanes()
        defer { panes.close() }
        let client = panes.startClient("agent")
        try await waitUntil("live terminal") { client.isOwner }
        panes.report()
        let step = SessionStep(host: panes.host, worktreePath: "/links", sessionName: "agent", title: "Codex")
        try panes.mount(SingleSessionView(step: step, navigationPath: .constant(NavigationPath()),
                                          retainedPanes: panes.pool, initialClient: client), iPad: false)
        let container = try await terminalContainer(in: panes.controller.view)
        container.openURL(URL(string: "http://localhost:3000/a")!)
        try await waitUntil("the reason") { panes.controller.presentedViewController is UIAlertController }
        #expect((panes.controller.presentedViewController as? UIAlertController)?.message
                == "This pane isn’t in the latest list from mini. Reopen its worktree and try again.")
        #expect(panes.opened.isEmpty)
    }

    @Test("@spec AGENT-6.375: While the application is in Chat mode, an iPad pane shall show the conversation of an agent that offers Chat.", .timeLimit(.minutes(1)))
    func iPadPaneShowsChat() async throws {
        let agent = AgentSessionInfo(id: "agent", name: "Codex", provider: "codex", status: "running", sessionName: "agent", chatAvailable: true)
        let row = WorktreePanes(path: "/chat", displayName: "Chat", repoDisplayName: "App", displayBranch: "chat",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "agent", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil), agents: [agent])
        let host = Host(label: "mini", baseURL: URL(string: "https://fixture.invalid")!)
        let suite = "ipad-chat-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MobileWorkspaceStore(defaults: defaults)
        let views = AgentViewStore(defaults: defaults)
        views.setMode(.chat, focusedAgentHasChat: true)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let controller = UIHostingController(rootView: MultiPaneDetailView(host: host, worktree: row, theme: .fallback, focusedPaneId: "agent",
                pendingFocusRequests: 0, onFocusRequestsConsumed: {},
                ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                onSelectPane: { _ in }, onBackToWorktrees: {}, workspaceStore: store, agentViews: views)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        // Without a host connection, Chat offers its own way back to the terminal.
        try await waitUntil("Chat in the iPad pane") {
            controller.view.layoutIfNeeded()
            return accessibilityObjects(in: controller.view).contains { $0.accessibilityLabel == "Show Terminal" }
        }
    }

    /// Ends the two seconds that a visit outlives its prompt when a test says so.
    @MainActor
    private final class VisitClock {
        private(set) var visitWaits = 0
        var visitsEnd = false
        func sleep(_ duration: Duration) async throws {
            guard duration == .seconds(AgentTerminalVisit.clearedLifetime) else { return try await Task.sleep(for: duration) }
            visitWaits += 1
            while !visitsEnd { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    /// Keeps a resize waiting until the test lets it go, however slowly the layout moves.
    @MainActor
    private final class ResizeClock: GrafttyMobileKit.Clock {
        var holdsResizes = false
        nonisolated var now: Date { Date() }
        func sleep(for duration: TimeInterval) async throws {
            try await Task.sleep(for: .seconds(duration))
            guard [SessionClient.ownerResizeQuietWindow, SessionClient.ownerResizeQuietWindowAfterShowing].contains(duration) else { return }
            while holdsResizes { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    /// The iPad's detail column over a live agent and shell, with Chat supplied.
    @MainActor
    private final class AgentPage: AgentTerminalPage {
        let panes: LinkPanes
        let state: MobileAppModel
        let chats = MobileChatTab.makeStore()
        /// Panes the page asked to select, as a tap on one does.
        private(set) var selected: [String] = []
        let agentClient: SessionClient
        /// Whether Chat reaches the agent. Without it Chat has no message field.
        private let connects: Bool
        private let items: [AgentChatItem]
        private var isAsking = false

        private let emoji: String?

        init(mode: AgentViewMode, chatAvailable: Bool = true, connects: Bool = true, reportsControl: Bool = false,
             items: [AgentChatItem] = [], clock: VisitClock? = nil,
             resizeClock: any GrafttyMobileKit.Clock = SessionClient.productionClock(), emoji: String? = nil) throws {
            self.connects = connects
            self.emoji = emoji
            self.items = items
            let panes = try LinkPanes()
            self.panes = panes
            let views = clock.map { AgentViewStore(defaults: panes.defaults, sleep: $0.sleep) } ?? AgentViewStore(defaults: panes.defaults)
            state = MobileAppModel(defaults: panes.defaults, agentViews: views)
            state.agentViews.setMode(mode, focusedAgentHasChat: true)
            agentClient = panes.startClient("agent", reportsControl: reportsControl, clock: resizeClock)
            _ = panes.startClient("shell")
            show(chatAvailable: chatAvailable)
            state.select(hostID: panes.host.id, worktreePath: "/agents", paneID: "agent")
        }

        var tab: AgentTabKey { .init(hostID: panes.host.id, worktreePath: "/agents", session: "agent") }
        var row: WorktreePanes { state.latestWorktrees[0] }

        func show(chatAvailable: Bool = true, asking: Bool = false) {
            isAsking = asking
            func leaf(_ name: String, asking: Bool = false) -> PaneLayoutNode {
                .leaf(sessionName: name, title: name, attentionText: asking ? "Pick a color?" : nil, isBusy: false,
                      attentionSource: asking ? .agentStop : nil)
            }
            let agent = AgentSessionInfo(id: "agent", name: "Codex", provider: "codex", status: "running", sessionName: "agent",
                                         chatAvailable: chatAvailable)
            let row = WorktreePanes(path: "/agents", displayName: "Agents", repoDisplayName: "App", displayBranch: "agents",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("agent", asking: asking), right: leaf("shell")),
                sidebar: emoji.map { .init(id: "agents", projectID: "app", emoji: $0) }, agents: [agent])
            panes.report(row)
            state.latestWorktrees = [row]
        }

        func mount(width: CGFloat = 1000) throws {
            try panes.mount(NavigationStack {
                IPadDetailColumn(host: panes.host, appState: state, paneEnvironment: .empty, previewTheme: .fallback,
                    ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                    onSelectPane: { [weak self] session in
                        guard let self else { return }
                        selected.append(session)
                        IPadRootLayout.applyWorkspaceSelection(session, hostID: panes.host.id, worktree: row, appState: state)
                    }, onBackToWorktrees: {})
            }
            .modifier(AgentStage(window: state, tabs: { [state] in state.tabsOnStage }, sizeClass: .regular))
            .environment(\.mobileChatModels, chats)
            .environment(\.mobileAgentChatConnection, connects ? suppliedChat(asking: isAsking, items: items) : nil), iPad: true, width: width)
        }
    }

    @Test("@spec IPAD-1.50: While an iPad worktree with an emoji or drawing shows a row with Back to Chat or a waiting question above an agent, the application shall keep the header's watermark off that row, so that its words stay readable at every width, and shall still draw the watermark over the terminal below.", .timeLimit(.minutes(1)), arguments: [600.0, 834, 1000, 1366], RowAboveAgent.allCases)
    func theWatermarkLeavesRowsReadable(width: Double, row kind: RowAboveAgent) async throws {
        var rows: [Data] = [], below: [Data] = []
        for emoji in [nil, "\u{1F511}"] as [String?] {
            let page = try AgentPage(mode: kind == .questionOverTerminal ? .terminal : .chat, emoji: emoji)
            defer { page.panes.close() }
            if kind != .backToChat { page.show(asking: true) }
            try page.mount(width: width)
            if kind == .backToChat { page.state.agentViews.visit(page.tab, reason: .chosen, needsInput: false) }
            let title = kind == .backToChat ? "Back to Chat" : "Pick a color?"
            try await waitUntil("the row") { button(title, in: page) != nil && page.terminals.isEmpty == (kind == .questionOverChat) }
            try await Task.sleep(for: .milliseconds(700))
            let view = page.panes.controller.view!
            let words = try #require(button(title, in: page)).accessibilityFrame
            let row = CGRect(x: 0, y: words.minY, width: width, height: words.height)
            func pixels(_ area: CGRect) throws -> Data {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let image = UIGraphicsImageRenderer(size: area.size, format: format).image { _ in
                    view.drawHierarchy(in: view.bounds.offsetBy(dx: -area.minX, dy: -area.minY), afterScreenUpdates: true)
                }
                return try #require(image.cgImage?.dataProvider?.data) as Data
            }
            rows.append(try pixels(row))
            below.append(try pixels(row.offsetBy(dx: 0, dy: row.height + 8)))
        }
        #expect(rows[0] == rows[1], "The watermark covers the row at \(width) points")
        // The watermark ends within the taller row of a question.
        if kind == .backToChat { #expect(below[0] != below[1], "No watermark was drawn at \(width) points") }
    }
    enum RowAboveAgent: CaseIterable { case backToChat, questionOverChat, questionOverTerminal }

    private func trailingButtons(in view: UIView) -> [UIBarButtonItem] {
        func find(_ view: UIView) -> UINavigationBar? { (view as? UINavigationBar) ?? view.subviews.lazy.compactMap(find).first }
        view.layoutIfNeeded()
        return find(view)?.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? []
    }

    /// Labels of the trailing toolbar buttons, split where a space separates them.
    private func toolbarGroups(in view: UIView) -> [[String]] {
        trailingButtons(in: view).split { $0.accessibilityLabel == nil && $0.title == nil }.map { $0.map { $0.accessibilityLabel ?? $0.title ?? "" } }
    }

    private func button(_ label: String, in page: some AgentPageViews) -> NSObject? {
        page.panes.controller.view.layoutIfNeeded()
        return accessibilityObjects(in: page.panes.controller.view).first { $0.accessibilityLabel == label }
    }
    private func backToChat(in page: some AgentPageViews) -> NSObject? { button("Back to Chat", in: page) }

    @Test("@spec AGENT-6.501: When the mode changes on iPad, the application shall move the keyboard to the focused agent's new view, keep an unsent message, take the hidden terminal off screen so that it takes no keys, and select no pane.", .timeLimit(.minutes(1)))
    func aChangeOfModeMovesOnlyTheKeyboard() async throws {
        let page = try AgentPage(mode: .terminal)
        defer { page.panes.close() }
        try page.mount()
        let selectedBefore = page.selected
        page.state.requestActiveTerminal()
        try await waitUntil("the agent's terminal has the keyboard") { page.focusedTerminal != nil }
        let terminal = try #require(page.focusedTerminal)
        let draft = page.chats.model(for: .init(hostID: page.panes.host.id, worktreePath: "/agents", sessionName: "agent"))
        draft.draft = "Half a thought"

        page.state.flipAgentView()
        try await waitUntil("Chat's composer has the keyboard") { page.focusedComposer != nil }
        #expect(page.terminals.isEmpty && !terminal.terminalView.isFirstResponder && terminal.window == nil)
        #expect(page.state.pendingFocusRequests == 0)

        page.state.flipAgentView()
        try await waitUntil("the terminal has the keyboard back") { page.focusedTerminal != nil }
        #expect(draft.draft == "Half a thought")
        #expect(page.selected == selectedBefore)
        #expect(page.state.worktreeList.selectionGeneration == 0)
    }

    @Test("@spec AGENT-6.502: While the application is in Chat mode, the iPad application shall show a terminal for every shell and for an agent running in the terminal drawer.", .timeLimit(.minutes(1)), arguments: [false, true])
    func shellsAndDrawerAgentsStayTerminals(agentInDrawer: Bool) async throws {
        let page = try AgentPage(mode: .chat)
        defer { page.panes.close() }
        page.state.workspaceStore.update(hostID: page.panes.host.id, worktree: page.row) { layout in
            if agentInDrawer { layout.moveToDrawer("agent") }
            layout.drawerVisible = true
            layout.select(agentInDrawer ? "agent" : "shell")
        }
        page.state.focusedPaneId = agentInDrawer ? "agent" : "shell"
        try page.mount()
        try await waitUntil("one terminal, in the drawer") {
            page.terminals.count == 1 && page.find(UITextView.self).isEmpty == agentInDrawer
        }
        #expect(page.state.agentViews.state.mode == .chat)
    }

    @Test("@spec AGENT-6.503: While an agent that offers Chat shows its terminal in Chat mode on iPad, the application shall show the strip with Back to Chat above that terminal, and return to Chat when the user presses it.", .timeLimit(.minutes(1)))
    func aVisitShowsItsStrip() async throws {
        let page = try AgentPage(mode: .chat)
        defer { page.panes.close() }
        try page.mount()
        try await waitUntil("Chat") { !page.find(UITextView.self).isEmpty }
        page.state.agentViews.visit(page.tab, reason: .chosen, needsInput: false)
        try await waitUntil("the visited terminal and its strip") {
            page.focusedTerminal != nil && backToChat(in: page) != nil
        }
        _ = backToChat(in: page)?.accessibilityActivate()
        try await waitUntil("Chat again") { page.terminals.isEmpty && page.focusedComposer != nil }
        #expect(page.state.agentViews.state.visits.isEmpty)
    }

    @Test("@spec AGENT-6.504: When the user presses Answer in Terminal in Chat on iPad, the application shall show that agent's terminal, report at once whether that agent waits for input, and report again whenever that changes, so that the visit ends two seconds after the prompt clears.", .timeLimit(.minutes(1)))
    func aPromptVisitEndsWithItsPrompt() async throws {
        let clock = VisitClock()
        let page = try AgentPage(mode: .chat, clock: clock)
        defer { page.panes.close() }
        page.show(asking: true)
        try page.mount()
        try await waitUntil("the prompt") { button("Answer in Terminal", in: page) != nil }
        #expect(page.terminals.isEmpty)
        _ = button("Answer in Terminal", in: page)?.accessibilityActivate()
        let visit = try #require(page.state.agentViews.state.visits[page.tab])
        #expect(visit.reason == .prompt && visit.phase == .asking)
        try await waitUntil("the terminal with the keyboard") { page.focusedTerminal != nil }
        page.show(asking: false)
        try await waitUntil("the two seconds start") { clock.visitWaits == 1 }
        #expect(page.state.agentViews.state.visits[page.tab] != nil)
        clock.visitsEnd = true
        try await waitUntil("the visit ends after its prompt") { page.state.agentViews.state.visits.isEmpty && page.terminals.isEmpty }
    }

    @Test("@spec AGENT-6.510: When the user presses Show Terminal in Chat on iPad, the application shall show that agent's terminal until the user goes back to Chat, whether or not the agent waits for input.", .timeLimit(.minutes(1)))
    func aChosenVisitStays() async throws {
        let clock = VisitClock()
        clock.visitsEnd = true
        let page = try AgentPage(mode: .chat, connects: false, clock: clock)
        defer { page.panes.close() }
        page.show(asking: true)
        try page.mount()
        try await waitUntil("Chat without a connection") { button("Show Terminal", in: page) != nil }
        #expect(page.terminals.isEmpty)
        _ = button("Show Terminal", in: page)?.accessibilityActivate()
        let visit = try #require(page.state.agentViews.state.visits[page.tab])
        #expect(visit.reason == .chosen && visit.phase == .staying)
        try await waitUntil("the terminal with the keyboard") { page.focusedTerminal != nil }
        page.show(asking: false)
        // Long enough for the page to report the answered prompt, which starts no wait.
        try await Task.sleep(for: .milliseconds(300))
        #expect(clock.visitWaits == 0)
        #expect(page.state.agentViews.state.visits[page.tab] != nil && page.terminals.count == 1)
    }

    @Test("@spec AGENT-6.511: If an agent on iPad returns to its terminal or loses focus before its Chat could take the keyboard, then the application shall drop that request, so that Chat does not open the keyboard later.", .timeLimit(.minutes(1)))
    func aStaleKeyboardRequestIsDropped() async throws {
        let page = try AgentPage(mode: .terminal, connects: false)
        defer { page.panes.close() }
        try page.mount()
        try await waitUntil("the terminal") { !page.terminals.isEmpty }
        let chat = page.chats.model(for: .init(hostID: page.panes.host.id, worktreePath: "/agents", sessionName: "agent"))
        page.state.flipAgentView()
        // Chat has no message field without a connection, so the request waits.
        try await waitUntil("Chat wants the keyboard") { page.terminals.isEmpty && chat.wantsKeyboard }
        page.state.flipAgentView()
        try await waitUntil("the terminal is back") { !page.terminals.isEmpty }
        #expect(!chat.wantsKeyboard)

        page.state.flipAgentView()
        try await waitUntil("Chat wants the keyboard again") { page.terminals.isEmpty && chat.wantsKeyboard }
        page.state.focusedPaneId = "shell"
        try await waitUntil("the shell takes focus") { !page.terminals.isEmpty }
        #expect(!chat.wantsKeyboard)
    }

    @Test("@spec AGENT-6.512: When the mode changes on iPad, the application shall leave control of the agent's terminal with the device that has it, and send the terminal no input, no resize and no request for control, only whether it is visible.", .timeLimit(.minutes(1)), arguments: [true, false])
    func aChangeOfModeKeepsTerminalControl(isOwner: Bool) async throws {
        let clock = ResizeClock()
        let page = try AgentPage(mode: .terminal, reportsControl: true, resizeClock: clock)
        defer { page.panes.close() }
        let client = page.agentClient, socket = page.agentSocket
        try await reportOwner(isOwner ? .thisDevice : .anotherDevice, in: page)
        try page.mount()
        try await waitUntil("the terminal") { !page.terminals.isEmpty && page.hostSeesTerminal }
        if isOwner {
            try await waitUntil("the first layout's resize") { page.hostHasTerminalSize }
            // A flip brings the keyboard to the terminal, so it starts there.
            let open = page.terminalSize
            try #require(page.terminals.first?.terminalView.becomeFirstResponder() == true)
            try await waitUntil("the keyboard's resize") { page.terminalSize != open && page.hostHasTerminalSize }
            try await Task.sleep(for: .milliseconds(400))
            try await waitUntil("the last of its resizes") { page.hostHasTerminalSize }
        }
        clock.holdsResizes = true
        for mode in [AgentViewMode.chat, .terminal, .chat, .terminal] {
            let sent = try await sentDuring(socket) {
                page.state.flipAgentView()
                try await waitUntil("\(mode)") { page.terminals.isEmpty == (mode == .chat) }
            }
            #expect(sent == [.visibility(mode == .chat ? .hidden : .visible)], "to \(mode)")
        }
        if isOwner {
            try await waitUntil("the keyboard at the terminal") { page.focusedTerminal != nil }
            try await Task.sleep(for: .milliseconds(400))
            try await waitUntil("the size from before") { page.hostHasTerminalSize }
        }
        let sent = try await sentDuring(socket) { clock.holdsResizes = false }
        #expect(sent.isEmpty)
        #expect(client.isOwner == isOwner)
    }

    enum PageCloses: CaseIterable { case afterTheSwitch, justBeforeIt }

    @Test("@spec AGENT-6.546: If a terminal on iPhone or iPad is waiting for an open page to close before it takes the keyboard when the user switches to Chat, then the application shall drop that request, so that the terminal does not take the keyboard from Chat.", .timeLimit(.minutes(1)), arguments: [true, false], PageCloses.allCases)
    func aTerminalBehindAPageDoesNotTakeChatsKeyboard(iPad: Bool, closes: PageCloses) async throws {
        func check(_ page: some AgentTerminalPage, flip: () -> Void, request: () async throws -> Void) async throws {
            try await waitUntil("the terminal") { !page.terminals.isEmpty }
            let terminal = try #require(page.terminals.first)
            let cover = try await coverPage(page)
            try await request()
            try await Task.sleep(for: .milliseconds(400))
            #expect(!terminal.terminalView.isFirstResponder)
            if closes == .justBeforeIt { await uncover(cover) }
            flip()
            try await waitUntil("Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
            if closes == .afterTheSwitch { await uncover(cover) }
            if iPad { try await waitUntil("Chat's message field has the keyboard") { page.focusedComposer != nil } }
            let composer = try #require(page.find(UITextView.self).first)
            try #require(composer.becomeFirstResponder())
            try await Task.sleep(for: .milliseconds(700))
            #expect(page.focusedComposer != nil && !terminal.terminalView.isFirstResponder)
        }
        if iPad {
            let page = try AgentPage(mode: .terminal)
            defer { page.panes.close() }
            try page.mount()
            try await check(page, flip: page.state.flipAgentView) { page.state.requestActiveTerminal() }
            #expect(page.state.pendingFocusRequests == 0)
        } else {
            let page = try PhonePage(reportsControl: true)
            defer { page.panes.close() }
            try await reportOwner(.nobody, in: page)
            page.open("agent")
            try page.mount()
            try await check(page, flip: page.state.flipAgentView) { try await reportOwner(.thisDevice, in: page, epoch: 2) }
        }
    }

    @Test("@spec AGENT-6.547: When the mode changes to Terminal on iPhone or iPad while a page covers an agent's Chat, and Chat had the keyboard when the page opened, the application shall give the keyboard to the agent's terminal once the page closes.", .timeLimit(.minutes(1)), arguments: [true, false])
    func aTerminalTakesTheKeyboardOnceThePageCloses(iPad: Bool) async throws {
        func check(_ page: some AgentTerminalPage, flip: () -> Void) async throws {
            try await waitUntil("Chat") { !page.find(UITextView.self).isEmpty }
            try #require(page.find(UITextView.self).first?.becomeFirstResponder() == true)
            let cover = try await coverPage(page)
            flip()
            try await waitUntil("the terminal") { !page.terminals.isEmpty }
            try await Task.sleep(for: .milliseconds(600))
            #expect(page.focusedTerminal == nil)
            await uncover(cover)
            try await waitUntil("the terminal has the keyboard") { page.focusedTerminal != nil }
        }
        if iPad {
            let page = try AgentPage(mode: .chat)
            defer { page.panes.close() }
            try page.mount()
            try await check(page, flip: page.state.flipAgentView)
        } else {
            let page = try PhonePage(mode: .chat)
            defer { page.panes.close() }
            page.open("agent")
            try page.mount()
            try await check(page, flip: page.state.flipAgentView)
        }
    }

    /// A page with a field of its own, which takes the keyboard.
    private func coverPage(_ page: some AgentPageViews) async throws -> UIViewController {
        let cover = UIViewController(), field = UITextField(frame: CGRect(x: 20, y: 80, width: 200, height: 40))
        cover.view.addSubview(field)
        await withCheckedContinuation { done in page.panes.controller.present(cover, animated: false) { done.resume() } }
        try #require(field.becomeFirstResponder())
        return cover
    }
    private func uncover(_ cover: UIViewController) async {
        await withCheckedContinuation { done in cover.dismiss(animated: false) { done.resume() } }
    }

    @Test("@spec AGENT-6.513: While two iPad windows are side by side, when the mode changes, the application shall move the keyboard only in the active window.", .timeLimit(.minutes(1)))
    func onlyTheActiveWindowTakesTheKeyboard() async throws {
        let page = try AgentPage(mode: .terminal)
        defer { page.panes.close() }
        try page.mount()
        let window = try #require(page.panes.window)
        try await waitUntil("the terminal") { !page.terminals.isEmpty }
        page.find(UIView.self) { $0.isFirstResponder }.forEach { $0.resignFirstResponder() }
        // The trait iPadOS clears in the window the user is not working in.
        window.traitOverrides.activeAppearance = .inactive
        window.updateTraitsIfNeeded()
        page.state.requestActiveTerminal()
        page.state.flipAgentView()
        try await waitUntil("Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        #expect(page.focusedComposer == nil && page.state.pendingFocusRequests == 0)
        page.state.flipAgentView()
        try await waitUntil("the terminal again") { !page.terminals.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        #expect(page.focusedTerminal == nil && page.state.pendingFocusRequests == 0)

        window.traitOverrides.activeAppearance = .active
        window.updateTraitsIfNeeded()
        page.state.flipAgentView()
        try await waitUntil("the active window's message field has the keyboard") { page.focusedComposer != nil }
    }

    @Test("@spec AGENT-6.505: When Chat becomes available on iPad for an agent whose terminal the user has been typing in, the application shall keep that terminal in place, with the strip that offers Chat above it.", .timeLimit(.minutes(1)))
    func typingKeepsTheTerminal() async throws {
        let page = try AgentPage(mode: .chat, chatAvailable: false)
        defer { page.panes.close() }
        try page.mount()
        try await waitUntil("the agent's terminal") { (page.terminals.first?.terminalGridMetrics?.columns ?? 0) > 0 }
        let terminal = try #require(page.terminals.first)
        page.panes.report(page.row)
        #expect(page.state.agentViews.state.visits.isEmpty)
        terminal.terminalView.isKeyboardInputEnabled = true
        terminal.terminalView.insertText("a")
        #expect(page.state.agentViews.state.visits[page.tab]?.reason == .typing)
        page.show(chatAvailable: true)
        try await waitUntil("the strip") { backToChat(in: page) != nil }
        #expect(page.terminals.first === terminal)
    }

    /// Reading the clipboard needs an app, so this part of AGENT-6.500 is here.
    @Test("A system paste counts as typing only when the clipboard has text and this device controls the terminal", .timeLimit(.minutes(1)))
    func aPasteCountsWhenItLands() async throws {
        let page = try AgentPage(mode: .chat, chatAvailable: false)
        defer { page.panes.close(); UIPasteboard.general.items = [] }
        try page.mount()
        try await waitUntil("the agent's terminal") { (page.terminals.first?.terminalGridMetrics?.columns ?? 0) > 0 }
        let terminal = try #require(page.terminals.first)
        func visit() -> AgentTerminalVisit? { page.state.agentViews.state.visits[page.tab] }
        UIPasteboard.general.items = []
        terminal.terminalView.paste(nil)
        #expect(visit() == nil)
        UIPasteboard.general.string = "pasted"
        terminal.isTerminalOwner = false
        terminal.terminalView.paste(nil)
        #expect(visit() == nil)
        terminal.isTerminalOwner = true
        terminal.terminalView.paste(nil)
        #expect(visit()?.reason == .typing)
    }

    @Test("@spec AGENT-6.506: While an iPad window is open, the application shall count as on stage only the tabs in the visible stage panes of its selected worktree, keep counting them in the background, and count none after the window closes.", .timeLimit(.minutes(1)))
    func aClosedWindowGivesUpItsStage() async throws {
        let page = try AgentPage(mode: .chat)
        defer { page.panes.close() }
        try page.mount()
        try await waitUntil("the stage") { !page.find(UITextView.self).isEmpty }
        #expect(page.state.tabsOnStage == [page.tab])
        page.state.agentViews.visit(page.tab, reason: .chosen, needsInput: false)
        let scene = try #require(page.panes.controller.view.window?.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        NotificationCenter.default.post(name: UIScene.didDisconnectNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        // Another window's report rechecks every visit against all stages.
        page.state.agentViews.setStage([], owner: UUID())
        #expect(page.state.agentViews.state.visits[page.tab] != nil)
        NotificationCenter.default.post(name: UIScene.didDisconnectNotification, object: scene)
        #expect(page.state.agentViews.state.visits.isEmpty)

        page.state.putOnStage([page.tab], by: UUID())
        page.state.agentViews.visit(page.tab, reason: .chosen, needsInput: false)
        page.state.select(hostID: page.panes.host.id, worktreePath: nil, paneID: nil)
        try await waitUntil("leaving the worktree ends its visits") { page.state.agentViews.state.visits.isEmpty }
    }

    @Test("@spec AGENT-6.507: When the mode changes on iPad, the application shall acknowledge none of the host's notifications, which opening an agent's request does.", .timeLimit(.minutes(1)))
    func aChangeOfModeAcknowledgesNothing() async throws {
        let panes = try LinkPanes()
        defer { panes.close() }
        var requests = 0
        panes.feed.providerForTesting = { _ in { await MainActor.run { requests += 1 }; return nil } }
        let store = HostStore(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json"))
        let host = try store.add(panes.host)
        let state = MobileAppModel(defaults: panes.defaults, agentViews: AgentViewStore(defaults: panes.defaults))
        for session in ["agent", "other"] { _ = panes.startClient(session) }
        func row(_ name: String) -> WorktreePanes {
            WorktreePanes(path: "/\(name)", displayName: name, repoDisplayName: "App", displayBranch: name,
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: name, title: name, attentionText: "Look here", isBusy: false,
                              attentionSource: .userNotify, attentionTimestamp: Date()),
                sidebar: .init(id: name, projectID: "app"),
                agents: [AgentSessionInfo(id: name, name: name, provider: "codex", status: "running", sessionName: name, chatAvailable: true)])
        }
        let project = SidebarProject(id: "app", repositoryID: "/app", name: "App", supportsWorktreeEditing: true)
        let rows = [row("agent"), row("other")]
        panes.feed.receive(.frame(.snapshot(rows, sidebar: SidebarSnapshot(projects: [project]))), from: host)
        state.latestWorktrees = rows
        state.select(hostID: host.id, worktreePath: "/agent", paneID: "agent")
        try panes.mount(IPadRootLayout(hostStore: store, appState: state), iPad: true, width: 1000)
        try await waitUntil("the worktree list") {
            panes.controller.view.layoutIfNeeded()
            return !accessibilityObjects(in: panes.controller.view).isEmpty && !state.tabsOnStage.isEmpty
        }
        try await Task.sleep(for: .milliseconds(500))
        requests = 0
        let generation = state.worktreeList.selectionGeneration
        for _ in 0..<4 {
            state.flipAgentView()
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(requests == 0)
        #expect(state.worktreeList.selectionGeneration == generation && state.focusedPaneId == "agent")

        // Opening the other agent's request does acknowledge, through the same provider.
        IPadRootLayout.openNextPendingWorktree(appState: state, liveRows: panes.feed.state.liveRows,
                                               hostID: { panes.feed.state.hostID(for: $0) })
        try await waitUntil("an acknowledgement") { requests > 0 }
    }

    @Test("@spec PREVIEW-4.2: While a worktree on iPad has no previews, the application shall leave the Preview button out of the toolbar, keep listing the worktree's previews, and show the button when one arrives.", .timeLimit(.minutes(1)))
    func previewAppearsWithTheFirstPreview() async throws {
        let panes = try LinkPanes()
        defer { panes.close() }
        let state = MobileAppModel(defaults: panes.defaults, agentViews: AgentViewStore(defaults: panes.defaults))
        let row = WorktreePanes(path: "/previews", displayName: "Previews", repoDisplayName: "App", displayBranch: "previews",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        panes.report(row)
        state.latestWorktrees = [row]
        state.select(hostID: panes.host.id, worktreePath: row.path, paneID: nil)
        let offer = imageOffer()
        var offers: [RemoteOpenOffer] = [], lists = 0
        try panes.mount(NavigationStack {
            IPadDetailColumn(host: panes.host, appState: state, paneEnvironment: .empty, previewTheme: .fallback,
                ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                onSelectPane: { _ in }, onBackToWorktrees: {},
                previewManagementTransport: { _, _ in lists += 1; return .openResource(.offers(offers)) })
        }, iPad: true, width: 1000)
        func showsPreview() -> Bool { toolbarGroups(in: panes.controller.view).joined().contains("Worktree previews") }
        try await waitUntil("two listings with nothing to show") { lists >= 2 }
        #expect(!showsPreview())
        // The switch stands alone, before the group with the sidebar button.
        #expect(toolbarGroups(in: panes.controller.view) == [["Agent view"], ["Agents and context", "Terminal"]])
        offers = [offer]
        try await waitUntil("the Preview button") { showsPreview() }
        let listed = lists
        offers = []
        try await waitUntil("the button hides again") { lists > listed && !showsPreview() }
    }

    @Test("@spec IPAD-1.49: While a worktree is open on iPad, the application shall show in the toolbar's terminal drawer button whether the drawer is open.", .timeLimit(.minutes(1)))
    func theDrawerButtonShowsWhetherTheDrawerIsOpen() async throws {
        let page = try AgentPage(mode: .terminal)
        defer { page.panes.close() }
        try page.mount()
        for isOpen in [false, true, false] {
            page.state.workspaceStore.update(hostID: page.panes.host.id, worktree: page.row) { $0.drawerVisible = isOpen }
            try await waitUntil("the button, open \(isOpen)") {
                trailingButtons(in: page.panes.controller.view).contains {
                    $0.accessibilityLabel == "Terminal" && $0.accessibilityValue == (isOpen ? "Open" : "Closed")
                        && $0.image?.description.contains("(system: \(TerminalDrawerIcon.symbol(isOpen: false)))") == !isOpen
                }
            }
        }
    }

    enum ShellAgent: CaseIterable { case startedByHand, launchedByGraftty }

    /// The iPhone's session screen in its navigation stack.
    @MainActor @Observable
    fileprivate final class PhonePage: AgentTerminalPage {
        static let path = "/agents"
        @ObservationIgnored fileprivate let panes: LinkPanes
        @ObservationIgnored let chats = MobileChatTab.makeStore()
        @ObservationIgnored let state: MobileAppModel
        var agentViews: AgentViewStore { state.agentViews }
        @ObservationIgnored private(set) var clients: [String: SessionClient] = [:]
        var agentClient: SessionClient { clients["agent"]! }
        @ObservationIgnored private(set) var chatBuilds = 0
        /// How often the page listed the worktree's previews.
        @ObservationIgnored private(set) var lists = 0
        /// Whether Chat reaches the agent. Without it Chat has no message field.
        @ObservationIgnored private let connects: Bool
        @ObservationIgnored private let items: [AgentChatItem]
        private var isAsking = false
        var navigation = NavigationPath()
        var offers: [RemoteOpenOffer] = []
        var scenePhase = ScenePhase.active
        var rows: [WorktreePanes] { state.latestWorktrees }

        init(mode: AgentViewMode = .terminal, connects: Bool = true, reportsControl: Bool = false, items: [AgentChatItem] = []) throws {
            self.connects = connects
            self.items = items
            panes = try LinkPanes()
            state = MobileAppModel(defaults: panes.defaults, agentViews: AgentViewStore(defaults: panes.defaults))
            state.agentViews.setMode(mode, focusedAgentHasChat: true)
            for session in ["agent", "other", "shell"] { clients[session] = panes.startClient(session, reportsControl: reportsControl) }
            show()
        }

        func tab(_ session: String) -> AgentTabKey { .init(hostID: panes.host.id, worktreePath: Self.path, session: session) }

        /// `agents` false leaves only the shell in the worktree. `shellAgent` is an agent in that shell.
        func show(title: String = "agent", chatAvailable: Bool = true, asking: Bool = false, agents: Bool = true, shellAgent: ShellAgent? = nil) {
            isAsking = asking
            func leaf(_ name: String, title: String, asking: Bool = false) -> PaneLayoutNode {
                .leaf(sessionName: name, title: title, attentionText: asking ? "Pick a color?" : nil, isBusy: false,
                      attentionSource: asking ? .agentStop : nil)
            }
            func agent(_ name: String, title: String, launched: Bool? = nil) -> AgentSessionInfo {
                var agent = AgentSessionInfo(id: name, name: title, provider: "codex", status: "running", sessionName: name,
                                             launched: launched, chatAvailable: chatAvailable)
                agent.chatConversationID = "thread-\(name)"
                return agent
            }
            let shell = leaf("shell", title: "shell")
            let finished = AgentSessionInfo(id: "done", name: "done", provider: "codex", status: "closed", sessionName: nil,
                                            completionID: "c", result: "Done.", retainedSessionName: "done")
            state.latestWorktrees = [WorktreePanes(path: Self.path, displayName: "sample-worktree", repoDisplayName: "App", displayBranch: "agents",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: !agents ? shell : .split(direction: .horizontal, ratio: 0.5, left: leaf("agent", title: title, asking: asking),
                    right: .split(direction: .horizontal, ratio: 0.5, left: leaf("other", title: "other"), right: shell)),
                agents: (agents ? [agent("agent", title: title), agent("other", title: "other"), finished] : [])
                    + (shellAgent.map { [agent("shell", title: "shell", launched: $0 == .launchedByGraftty)] } ?? []))]
            panes.report(rows[0])
        }

        /// Replaces the screen, as choosing an agent does. Nil goes back to the list.
        /// `takesControl` opens it as a swipe on its card does.
        func open(_ session: String?, takesControl: Bool = false) {
            state.select(hostID: panes.host.id, worktreePath: session.map { _ in Self.path }, paneID: session)
            navigation = NavigationPath(session.map {
                [SessionStep(host: panes.host, worktreePath: Self.path, sessionName: $0, title: $0, takesControl: takesControl,
                             continuesWorktreeVisit: true)]
            } ?? [])
        }

        func mount(width: CGFloat? = nil, height: CGFloat? = nil, textSize: DynamicTypeSize = .large,
                   coordinator: RemoteConnectionCoordinator? = nil) throws {
            try panes.mount(Screen(page: self).environment(\.dynamicTypeSize, textSize), iPad: false, width: width, height: height,
                            coordinator: coordinator)
        }

        private func connection(_ agent: AgentSessionInfo) -> AgentChatConnection {
            chatBuilds += 1
            // Nothing else can stop an endless layout: it never gives up the main thread.
            if chatBuilds > 5000 { fatalError("The iPhone's session page keeps laying itself out") }
            return suppliedChat(asking: isAsking, items: items)(agent)
        }

        private func listing() -> WorktreeManagementResponse {
            lists += 1
            return .openResource(.offers(offers))
        }

        private struct Screen: View {
            @Bindable var page: PhonePage
            var body: some View {
                NavigationStack(path: $page.navigation) {
                    Text("Worktrees").navigationDestination(for: SessionStep.self) { step in
                        SingleSessionView(step: step, navigationPath: $page.navigation, retainedPanes: page.panes.pool,
                                          attentionWorktrees: page.rows, appState: page.state,
                                          previewManagementTransport: { [page] _, _ in page.listing() })
                            .id(step.paneIdentity)
                    }
                }
                .environment(\.mobileChatModels, page.chats)
                .environment(\.mobileAgentChatConnection, page.connects ? { [page, isAsking = page.isAsking] in _ = isAsking; return page.connection($0) } : nil)
                .environment(\.scenePhase, page.scenePhase)
            }
        }
    }

    /// What the host is sent while `change` runs and the page settles.
    private func sentDuring(_ socket: PreviewLifecycleSocket, _ change: () async throws -> Void) async throws -> [PreviewLifecycleSocket.Sent] {
        let before = socket.sent.count
        try await change()
        try await Task.sleep(for: .milliseconds(400))
        return Array(socket.sent.dropFirst(before))
    }

    @Test("@spec AGENT-6.544: While the application is in Chat mode, when a person starts an agent in a shell of a worktree that iPhone has already opened, the iPhone application shall keep showing its terminal, as the terminal drawer does on Mac and iPad. When Graftty launched the agent itself, the application shall show its Chat.",
          .timeLimit(.minutes(1)), arguments: ShellAgent.allCases)
    func anAgentStartedInAPhoneShellStaysATerminal(_ agent: ShellAgent) async throws {
        let page = try PhonePage(mode: .chat)
        defer { page.panes.close() }
        page.show(agents: false)
        page.open("shell")
        try page.mount()
        try await waitUntil("the shell") { !page.terminals.isEmpty }
        for hasOtherAgents in [false, true] {
            page.show(agents: hasOtherAgents, shellAgent: agent)
            if agent == .launchedByGraftty {
                try await waitUntil("its Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
            } else {
                try await waitUntil("its terminal") { !page.terminals.isEmpty }
                try await Task.sleep(for: .milliseconds(300))
                #expect(!page.terminals.isEmpty && page.find(UITextView.self).isEmpty && backToChat(in: page) == nil)
            }
            // It is the same when opened again.
            page.open(nil)
            try await waitUntil("the list") { page.terminals.isEmpty && button("Agents and context", in: page) == nil }
            page.open("shell")
        }
        page.open("agent")
        try await waitUntil("another agent's Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
    }

    /// AGENT-6.279: it has no Chat to open, but its host can still answer.
    @Test("An agent that a person started in an iPhone shell offers Why? for text selected in its terminal", .timeLimit(.minutes(1)))
    func anAgentInAPhoneShellOffersWhy() async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.show(agents: false)
        page.open("shell")
        try page.mount()
        try await waitUntil("the shell") { !page.terminals.isEmpty }
        #expect(page.terminals.first?.onExplainSelection == nil)
        page.show(agents: false, shellAgent: .startedByHand)
        try await waitUntil("Why?") { page.terminals.first?.onExplainSelection != nil }
    }

    enum TerminalOwner: CaseIterable { case thisDevice, anotherDevice, nobody }

    /// Says who controls the agent's terminal, as its host does. Each change needs a later `epoch`.
    private func reportOwner(_ owner: TerminalOwner, in page: some AgentTerminalPage, epoch: UInt64 = 1) async throws {
        try await reportOwner(owner, of: page.agentClient, over: page.agentSocket, epoch: epoch)
    }

    private func reportOwner(_ owner: TerminalOwner, of client: SessionClient, over socket: PreviewLifecycleSocket, epoch: UInt64 = 1) async throws {
        try await waitUntil("a live terminal") { client.connectionState == .live && socket.clientID != nil }
        let id: DisplayClientID? = switch owner {
        case .thisDevice: try #require(socket.clientID)
        case .anotherDevice: .init("desktop")
        case .nobody: nil
        }
        client.handleTextFrame(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: client.sessionName, ownerClientID: id, ownerKind: id.map { _ in owner == .thisDevice ? .ios : .mac },
            grid: .init(cols: 80, rows: 24), epoch: epoch)).encoded())
        try #require(client.isOwner == (owner == .thisDevice) && client.canTakeControl == (owner != .thisDevice))
    }

    private func agentViewSwitch(in page: some AgentPageViews) -> NSObject? { button("Agent view", in: page) }
    /// Presses the switch in the header, as the user does.
    private func flip(_ page: some AgentPageViews) throws {
        try #require(try #require(agentViewSwitch(in: page)).accessibilityActivate())
    }

    @Test("@spec AGENT-6.516: When the user opens an agent on iPhone, the application shall show it in the current Chat or Terminal mode and start no terminal visit, and when the user presses the Agent view switch, every agent that offers Chat shall follow.", .timeLimit(.minutes(1)))
    func everyPhoneAgentFollowsTheMode() async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.open("agent")
        try page.mount()
        try await waitUntil("the agent's terminal") { !page.terminals.isEmpty && agentViewSwitch(in: page) != nil }
        #expect(agentViewSwitch(in: page)?.accessibilityValue == "Terminal")

        try flip(page)
        try await waitUntil("the agent's Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
        #expect(agentViewSwitch(in: page)?.accessibilityValue == "Chat")
        page.open("other")
        try await waitUntil("the other agent's Chat") {
            button("other, sample-worktree · mini", in: page) != nil && page.terminals.isEmpty && !page.find(UITextView.self).isEmpty
        }

        try flip(page)
        try await waitUntil("the other agent's terminal") { !page.terminals.isEmpty }
        page.open("agent")
        try await waitUntil("the first agent's terminal") {
            button("agent, sample-worktree · mini", in: page) != nil && !page.terminals.isEmpty
        }
        #expect(page.agentViews.state.visits.isEmpty)
    }

    struct ShortPage: CustomTestStringConvertible {
        var width: CGFloat = 375, height: CGFloat = 667
        var asking = false
        var textSize = DynamicTypeSize.large
        let heightsAboveKeyboard: [CGFloat]
        var testDescription: String { "\(Int(width))x\(Int(height))\(asking ? " asking" : "") \(textSize)" }
    }

    private func raiseKeyboard(leaving room: CGFloat, in page: PhonePage) throws {
        let window = try #require(page.panes.controller.view.window), screen = UIScreen.main.bounds
        let height = window.bounds.height - window.safeAreaInsets.top - room
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: CGRect(x: 0, y: screen.maxY - height, width: screen.width, height: height))])
    }

    @Test("@spec IOS-4.87: While an agent is open on iPhone, the application shall keep its header just below the status bar and the message field above the keyboard, however little height the keyboard, a waiting question and the text size leave.", .timeLimit(.minutes(1)), arguments: [
        ShortPage(heightsAboveKeyboard: [170, 150]), ShortPage(asking: true, heightsAboveKeyboard: [320, 250, 190]),
        ShortPage(asking: true, textSize: .accessibility3, heightsAboveKeyboard: [400, 250]),
        ShortPage(width: 440, height: 956, asking: true, heightsAboveKeyboard: [320, 300]), ShortPage(width: 667, height: 375, asking: true, heightsAboveKeyboard: [190]),
    ])
    func theHeaderStaysBelowTheStatusBar(shape: ShortPage) async throws {
        let page = try PhonePage(mode: .chat)
        defer { page.panes.close() }
        page.show(asking: shape.asking)
        page.open("agent")
        try page.mount(width: shape.width, height: shape.height, textSize: shape.textSize)
        try await waitUntil("Chat") { !page.find(UITextView.self).isEmpty && agentViewSwitch(in: page) != nil }
        let statusBar = try #require(page.panes.controller.view.window).safeAreaInsets.top
        for room in shape.heightsAboveKeyboard {
            try raiseKeyboard(leaving: room, in: page)
            try await Task.sleep(for: .milliseconds(500))
            let control = try #require(agentViewSwitch(in: page)).accessibilityFrame
            #expect(control.minY >= statusBar && control.minY <= statusBar + 16, "\(room) points: \(control)")
            if shape.textSize == .large {
                let field = try #require(page.find(UITextView.self).first)
                let frame = field.convert(field.bounds, to: nil)
                #expect(frame.minY >= control.maxY && frame.maxY <= statusBar + room + 0.5, "\(room) points: \(frame)")
            }
        }
    }

    @Test("@spec AGENT-6.545: When the user returns from Terminal to Chat on iPhone while the keyboard is up, the application shall show Chat and the switch's new position without laying the page out again and again, even where Chat does not fit above the keyboard.", .timeLimit(.minutes(1)), arguments: [
        ShortPage(heightsAboveKeyboard: [170]), ShortPage(asking: true, heightsAboveKeyboard: [320]), ShortPage(asking: true, heightsAboveKeyboard: [300]), ShortPage(width: 440, height: 956, asking: true, heightsAboveKeyboard: [300]),
    ])
    func returningToChatSettles(shape: ShortPage) async throws {
        let page = try PhonePage(mode: .chat)
        defer { page.panes.close() }
        page.offers = [RemoteOpenOffer(id: UUID(), filename: "plan.png", byteCount: 10, previewKind: "image")]
        page.show(asking: shape.asking)
        page.open("agent")
        try page.mount(width: shape.width, height: shape.height)
        try await waitUntil("Chat with Preview") { !page.find(UITextView.self).isEmpty && button("Preview", in: page) != nil }
        page.agentChat.draft = "Half a thought"
        for room in shape.heightsAboveKeyboard {
            for _ in 0..<3 {
                try flip(page)
                try await waitUntil("the terminal") { !page.terminals.isEmpty }
                try raiseKeyboard(leaving: room, in: page)
                try await Task.sleep(for: .milliseconds(300))
                let before = page.chatBuilds
                try flip(page)
                try await waitUntil("Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
                try await Task.sleep(for: .milliseconds(400))
                #expect(page.chatBuilds - before <= 20, "\(room) points: built \(page.chatBuilds - before) times")
                #expect(agentViewSwitch(in: page)?.accessibilityValue == "Chat")
            }
        }
    }

    enum PhoneStage: CaseIterable { case agent, agentWithoutChat, finishedAgent, shell }

    @Test("@spec AGENT-6.517: While a session is open on iPhone without the shell sheet over it, the application shall show the whole Agent view switch, 72 by 44 points, in the header, whether an agent with or without Chat, a finished agent or a shell is open, and shall keep it before the sidebar button and shorten the agent's name rather than either control.", .timeLimit(.minutes(1)), arguments: PhoneStage.allCases, [false, true])
    func theSwitchStaysInTheHeader(stage: PhoneStage, hasResources: Bool) async throws {
        let page = try PhonePage(mode: .chat)
        defer { page.panes.close() }
        page.show(title: "Restore terminal scrollback after reconnecting", chatAvailable: stage != .agentWithoutChat, agents: stage != .shell)
        if hasResources {
            page.offers = [RemoteOpenOffer(id: UUID(), filename: "plan.png", byteCount: 10, previewKind: "image"),
                           RemoteOpenOffer(id: UUID(), filename: "localhost:3000", byteCount: 0, url: URL(string: "http://localhost:3000"))]
        }
        page.open([PhoneStage.finishedAgent: "done", .shell: "shell"][stage] ?? "agent")
        try page.mount(width: 375)
        // A finished agent has no live pane, so it offers no Browser. A shell
        // in a worktree without agents has no sidebar and no name.
        let resource = stage == .shell || stage == .agent ? "Browser" : "Preview"
        try await waitUntil("the header") {
            agentViewSwitch(in: page) != nil && (stage == .shell || button("Agents and context", in: page) != nil)
                && (!hasResources || button(resource, in: page) != nil)
        }
        let control = try #require(agentViewSwitch(in: page)).accessibilityFrame
        #expect(abs(control.width - 72) < 0.5 && abs(control.height - 44) < 0.5, "\(control)")
        #expect(control.minX >= 12 && control.maxX <= 375 - 12 + 0.5, "\(control)")
        if stage != .shell {
            let sidebar = try #require(button("Agents and context", in: page)).accessibilityFrame
            #expect(sidebar.width >= 44 - 0.001 && sidebar.height >= 44 - 0.001, "\(sidebar)")
            #expect(control.maxX <= sidebar.minX + 0.5 && sidebar.maxX <= 375 - 12 + 0.5, "\(control) \(sidebar)")
            let name = try #require(accessibilityObjects(in: page.panes.controller.view).first { $0.accessibilityLabel?.hasSuffix("sample-worktree · mini") == true })
            #expect(name.accessibilityFrame.width >= 44 && name.accessibilityFrame.maxX <= control.minX, "\(name.accessibilityFrame)")
        }
        #expect(page.terminals.isEmpty == (stage == .agent || stage == .finishedAgent))
    }

    @Test("@spec PREVIEW-4.3: While an iPhone session's worktree has no previews, the application shall leave the Preview button out of the session's header, keep listing the worktree's previews, and show the button when one arrives.", .timeLimit(.minutes(1)))
    func previewAppearsInThePhoneHeader() async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.open("agent")
        try page.mount(width: 375)
        try await waitUntil("two listings with nothing to show") { page.lists >= 2 && button("Agents and context", in: page) != nil }
        #expect(button("Preview", in: page) == nil)
        page.offers = [RemoteOpenOffer(id: UUID(), filename: "plan.png", byteCount: 10, previewKind: "image")]
        try await waitUntil("the Preview button") { button("Preview", in: page) != nil }
        page.offers = []
        try await waitUntil("the button hides again") { button("Preview", in: page) == nil }
    }

    @Test("@spec AGENT-6.518: When the mode changes on iPhone, the application shall leave the on-screen keyboard down if it was down, and if it was up shall keep it up for the agent's new view.", .timeLimit(.minutes(1)))
    func aPhoneFlipKeepsTheKeyboardAsItWas() async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.open("agent")
        try page.mount()
        try await waitUntil("the terminal") { (page.terminals.first?.terminalGridMetrics?.columns ?? 0) > 0 && agentViewSwitch(in: page) != nil }
        page.terminals.first?.terminalView.resignFirstResponder()
        func noKeyboard() -> Bool { page.find(UIView.self) { $0.isFirstResponder && $0 is UITextInput }.isEmpty }
        for _ in 0..<2 {
            try flip(page)
            try await waitUntil("Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            #expect(noKeyboard(), "Chat opened the keyboard")
            try flip(page)
            try await waitUntil("the terminal again") { !page.terminals.isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            #expect(noKeyboard(), "The terminal opened the keyboard")
        }

        let terminal = try #require(page.terminals.first)
        try #require(terminal.terminalView.becomeFirstResponder())
        try flip(page)
        try await waitUntil("Chat's message field takes the keyboard over") { page.focusedComposer != nil }
        #expect(!terminal.terminalView.isFirstResponder && terminal.window == nil)
        try flip(page)
        try await waitUntil("the terminal takes it back") { page.focusedTerminal != nil }
    }

    @Test("@spec AGENT-6.519: When the user presses Answer in Terminal in Chat on iPhone, the application shall show that agent's terminal below a strip with Back to Chat, and end the visit when the user presses it, or two seconds after the prompt clears.", .timeLimit(.minutes(1)), arguments: [false, true])
    func aPhonePromptVisit(goesBack: Bool) async throws {
        let page = try PhonePage(mode: .chat)
        defer { page.panes.close() }
        page.show(asking: true)
        page.open("agent")
        try page.mount()
        try await waitUntil("the prompt") { button("Answer in Terminal", in: page) != nil }
        _ = button("Answer in Terminal", in: page)?.accessibilityActivate()
        let visit = try #require(page.agentViews.state.visits[page.tab("agent")])
        #expect(visit.reason == .prompt && visit.phase == .asking)
        try await waitUntil("the terminal and its strip") {
            (page.terminals.first?.terminalGridMetrics?.columns ?? 0) > 0 && backToChat(in: page) != nil
        }
        let strip = try #require(backToChat(in: page)).accessibilityFrame
        try await waitUntil("the terminal below the strip") {
            page.terminals.first.map { $0.convert($0.bounds, to: nil).minY >= strip.maxY } ?? false
        }
        #expect(agentViewSwitch(in: page)?.accessibilityValue == "Chat")
        if goesBack { _ = backToChat(in: page)?.accessibilityActivate() } else { page.show(asking: false) }
        try await waitUntil("Chat again") { page.agentViews.state.visits.isEmpty && page.terminals.isEmpty }
    }

    enum PhoneDeparture: CaseIterable { case anotherAgent, worktreeList }

    @Test("@spec AGENT-6.520: When the user leaves an agent on iPhone for another agent or another screen, the application shall end the visit to its terminal, and when the application goes to the background or locks, it shall keep the visit.", .timeLimit(.minutes(1)), arguments: PhoneDeparture.allCases)
    func leavingAnAgentEndsItsPhoneVisit(to departure: PhoneDeparture) async throws {
        let page = try PhonePage(mode: .chat, connects: false)
        defer { page.panes.close() }
        page.open("agent")
        try page.mount()
        try await waitUntil("Chat without a connection") { button("Show Terminal", in: page) != nil }
        _ = button("Show Terminal", in: page)?.accessibilityActivate()
        #expect(page.agentViews.state.visits[page.tab("agent")]?.phase == .staying)
        try await waitUntil("the terminal") { !page.terminals.isEmpty }

        page.scenePhase = .background
        page.panes.gate.savedHostsChanged(.saved)
        page.panes.gate.applicationDidEnterBackground()
        page.panes.gate.applicationWillEnterForeground()
        #expect(page.panes.gate.state == .locked)
        let scene = try #require(page.panes.window?.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        try await Task.sleep(for: .milliseconds(300))
        // Another window's report rechecks every visit against all stages.
        page.agentViews.setStage([], owner: UUID())
        #expect(page.agentViews.state.visits[page.tab("agent")] != nil)
        page.panes.gate.savedHostsChanged(.empty)
        page.scenePhase = .active

        page.open(departure == .anotherAgent ? "other" : nil)
        try await waitUntil("the visit ends") { page.agentViews.state.visits.isEmpty }
        if departure == .anotherAgent {
            page.open("agent")
            try await waitUntil("the agent is back in Chat") { button("Show Terminal", in: page) != nil && page.terminals.isEmpty }
        }
    }

    @Test("@spec AGENT-6.521: When Chat becomes available on iPhone for an agent whose terminal the user has been typing in, the application shall keep that terminal in place, with the strip that offers Chat above it.", .timeLimit(.minutes(1)))
    func typingKeepsThePhoneTerminal() async throws {
        let page = try PhonePage(mode: .chat)
        defer { page.panes.close() }
        page.show(chatAvailable: false)
        page.open("agent")
        try page.mount()
        try await waitUntil("the agent's terminal") { (page.terminals.first?.terminalGridMetrics?.columns ?? 0) > 0 }
        let terminal = try #require(page.terminals.first)
        #expect(page.agentViews.state.visits.isEmpty)
        terminal.terminalView.isKeyboardInputEnabled = true
        terminal.terminalView.insertText("a")
        #expect(page.agentViews.state.visits[page.tab("agent")]?.reason == .typing)
        page.show(chatAvailable: true)
        try await waitUntil("the strip") { backToChat(in: page) != nil }
        #expect(page.terminals.first === terminal)
    }

    @Test("@spec AGENT-6.522: When the mode changes on iPhone, the application shall acknowledge nothing, leave control of the agent's terminal with the device that has it, send the terminal no input, no resize and no request for control, only whether it is visible, and keep an unsent message.", .timeLimit(.minutes(1)), arguments: [true, false])
    func aPhoneFlipIsNotATap(isOwner: Bool) async throws {
        let page = try PhonePage(reportsControl: true)
        defer { page.panes.close() }
        var requests = 0
        page.panes.feed.providerForTesting = { _ in { await MainActor.run { requests += 1 }; return nil } }
        let client = page.agentClient, socket = page.agentSocket
        try await reportOwner(isOwner ? .thisDevice : .anotherDevice, in: page)
        page.open("agent")
        try page.mount()
        try await waitUntil("the terminal") { !page.terminals.isEmpty && agentViewSwitch(in: page) != nil }
        let draft = page.chats.model(for: .init(hostID: page.panes.host.id, worktreePath: PhonePage.path, sessionName: "agent"))
        draft.draft = "Half a thought"
        try await waitUntil("the host to see the terminal") { page.hostSeesTerminal }
        if isOwner { try await waitUntil("the first layout's resize") { page.hostHasTerminalSize } }
        let requested = requests
        for mode in [AgentViewMode.chat, .terminal, .chat, .terminal] {
            let sent = try await sentDuring(socket) {
                try flip(page)
                try await waitUntil("\(mode)") { page.terminals.isEmpty == (mode == .chat) }
            }
            #expect(sent == [.visibility(mode == .chat ? .hidden : .visible)], "to \(mode)")
        }
        #expect(requests == requested)
        #expect(client.isOwner == isOwner && draft.draft == "Half a thought")
    }

    @Test("@spec AGENT-6.523: When the user changes the mode on iPhone, the application shall show the notice under the session's header without moving the page, and shall say when the open agent has no Chat.", .timeLimit(.minutes(1)), arguments: [true, false])
    func thePhoneNotice(chatAvailable: Bool) async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.show(chatAvailable: chatAvailable)
        page.open("agent")
        try page.mount()
        try await waitUntil("the header") { agentViewSwitch(in: page) != nil && !page.terminals.isEmpty }
        let header = try #require(agentViewSwitch(in: page)).accessibilityFrame
        try flip(page)
        let text = chatAvailable ? "All agents now open in Chat" : "This agent has no Chat. Others now open in Chat."
        try await waitUntil("the notice") { button(text, in: page) != nil }
        let notice = try #require(button(text, in: page)).accessibilityFrame
        #expect(notice.minY >= header.maxY && agentViewSwitch(in: page)?.accessibilityFrame == header)
    }

    /// What the phone knows before it opens an agent.
    enum KnownWorktrees: CaseIterable { case all, hostOnly, nothing, anotherHost }

    /// The app's own root view over a live agent, in a window whose width can change.
    @MainActor @Observable
    fileprivate final class WindowPage: AgentPageViews {
        @ObservationIgnored fileprivate let panes: LinkPanes
        @ObservationIgnored let state: MobileAppModel
        @ObservationIgnored private let gate = BiometricGate(authenticator: BrowserUnlockAuthenticator())
        @ObservationIgnored private let hosts: HostStore
        @ObservationIgnored let notifications: MobileAgentNotifications
        enum Answers { case none, onlyLastRequest, all }
        /// Which requests for a host's worktrees are answered.
        @ObservationIgnored var answers = Answers.all
        @ObservationIgnored private(set) var requests = 0
        @ObservationIgnored private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        @ObservationIgnored let row: WorktreePanes
        @ObservationIgnored private(set) var clients: [String: SessionClient] = [:]
        @ObservationIgnored private let sizeClass: UserInterfaceSizeClass

        /// `asking` is the agent with a question, and `knowsPane` whether the host says which pane it is in.
        init(mode: AgentViewMode, sizeClass: UserInterfaceSizeClass, asking: AttentionRecap? = nil, knowsPane: Bool = true,
             history: WorktreeHistory? = nil, host: Host? = nil, reportsControl: Bool = false) throws {
            self.sizeClass = sizeClass
            row = Self.row(asking: asking, knowsPane: knowsPane, history: history)
            // A host with a device ID would ask for permission to notify.
            panes = try LinkPanes(deviceID: nil, host: host)
            // No notice runs out by itself, however slow the run is.
            let views = AgentViewStore(defaults: panes.defaults, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
            views.setMode(mode, focusedAgentHasChat: true)
            state = MobileAppModel(defaults: panes.defaults, agentViews: views)
            hosts = HostStore(storeURL: folder.appendingPathComponent("hosts.json"))
            try hosts.add(panes.host)
            notifications = MobileAgentNotifications(defaults: panes.defaults)
            for session in ["agent", "other"] { clients[session] = panes.startClient(session, reportsControl: reportsControl) }
            state.selectedHostId = panes.host.id
            state.latestWorktrees = [row]
        }

        private func worktrees(of host: Host) async throws -> [WorktreePanes] {
            requests += 1
            let request = requests
            while answers == .none || (answers == .onlyLastRequest && request != requests) { try await Task.sleep(for: .milliseconds(20)) }
            return host.id == panes.host.id ? [row] : []
        }

        private func forgetWorktrees(except known: KnownWorktrees) throws {
            guard known != .all else { return }
            state.latestWorktrees = []
            state.selectedHostId = known == .hostOnly ? panes.host.id : nil
            guard known == .anotherHost else { return }
            let second = Host(label: "studio", baseURL: URL(string: "https://other.invalid")!)
            try hosts.add(second)
            state.selectedHostId = second.id
        }

        private static func row(asking: AttentionRecap?, knowsPane: Bool, history: WorktreeHistory?) -> WorktreePanes {
            let stop = SidebarAgentStop(agentName: "other", stoppedAt: Date(), recap: asking ?? .init(title: "Agents", completed: "Ready", next: "Review"),
                                        paneSlotID: knowsPane ? "slot-other" : "gone", providerSessionKey: "other-key")
            func leaf(_ name: String) -> PaneLayoutNode {
                .leaf(sessionName: name, title: name, attentionText: nil, isBusy: false, attentionSource: nil)
            }
            return WorktreePanes(path: "/agents", displayName: "sample-worktree", repoDisplayName: "App", displayBranch: "agents",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("agent"), right: leaf("other")),
                sidebar: .init(id: "/agents", projectID: "app", paneIDs: ["agent": "slot-agent", "other": "slot-other"],
                               unseenAgentStop: asking == nil ? nil : stop, lastAgentStop: stop, history: history),
                agents: ["agent", "other"].map {
                    AgentSessionInfo(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0, chatAvailable: true)
                })
        }
        func tab(_ session: String) -> AgentTabKey { .init(hostID: panes.host.id, worktreePath: "/agents", session: session) }

        /// SwiftUI builds the controls inside a sheet's scroll view only while the
        /// system's own automation setting is on, whatever the environment says. The
        /// simulator keeps the setting, and toolbar buttons refuse presses while it is on.
        private func setAutomation(_ isOn: Bool) {
            dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled")
                .map { unsafeBitCast($0, to: (@convention(c) (Int32) -> Void).self)(isOn ? 1 : 0) }
        }

        /// Shows the agent, or the list of worktrees. `opensSheets` is for a test
        /// that presses something inside one.
        func mount(opening session: String? = "agent", opensSheets: Bool = false, knowing known: KnownWorktrees = .all) async throws {
            gate.applicationWillEnterForeground()
            await gate.authenticateOnActivation()
            state.select(hostID: panes.host.id, worktreePath: session.map { _ in "/agents" }, paneID: session)
            try forgetWorktrees(except: known)
            setAutomation(opensSheets)
            try panes.mount(Screen(page: self), iPad: sizeClass == .regular, followsWindow: true)
        }

        func close() {
            panes.close()
            setAutomation(false)
            try? FileManager.default.removeItem(at: folder)
        }

        private struct Screen: View {
            let page: WindowPage
            var body: some View {
                RootView(hostStore: page.hosts, gate: page.gate, notifications: page.notifications,
                         appState: page.state, notificationIO: .init(fetch: page.worktrees, reopen: { _, _ in }),
                         retainedPanes: page.panes.pool)
            }
        }
    }

    @Test("@spec AGENT-6.525: When an iPad window changes between regular and compact width, the application shall keep the visit to the agent's terminal and the notice about a change of mode.", .timeLimit(.minutes(1)))
    func aVisitSurvivesAChangeOfWidth() async throws {
        let page = try WindowPage(mode: .terminal, sizeClass: .regular)
        defer { page.close() }
        try await page.mount()
        try await waitUntil("the iPad layout") { agentViewSwitch(in: page) != nil && !page.terminals.isEmpty }
        try flip(page)
        let notice = "All agents now open in Chat"
        try await waitUntil("Chat and the notice") { button("Show Terminal", in: page) != nil && button(notice, in: page) != nil }
        _ = button("Show Terminal", in: page)?.accessibilityActivate()
        try await waitUntil("the visit") { backToChat(in: page) != nil && !page.terminals.isEmpty }
        #expect(page.state.agentViews.state.visits.keys.map(\.session) == ["agent"])

        for sizeClass in [UserInterfaceSizeClass.compact, .regular, .compact] {
            page.panes.setWidth(sizeClass)
            try await waitUntil("the other layout") { layout(of: page) == sizeClass && shownTerminal(in: page) != nil }
            // The layout that left gives up its stage in a later task.
            try await Task.sleep(for: .milliseconds(500))
            #expect(page.state.agentViews.state.visits[page.tab("agent")]?.reason == .chosen, "\(sizeClass)")
            #expect(backToChat(in: page) != nil && shownTerminal(in: page) != nil, "\(sizeClass)")
            #expect(button(notice, in: page) != nil, "\(sizeClass)")
        }
    }

    /// Which layout the page shows. Only the compact one has this button.
    private func layout(of page: WindowPage) -> UserInterfaceSizeClass? {
        guard agentViewSwitch(in: page) != nil else { return nil }
        return button("Agents and context", in: page) == nil ? .regular : .compact
    }

    /// The agent's terminal, if the window really shows it.
    private func shownTerminal(_ session: String = "agent", in page: WindowPage) -> TerminalInputContainerView? {
        page.terminals.first { terminal in
            terminal === page.panes.pool.cached(.init(hostID: page.panes.host.id, sessionName: session))?.container
                && sequence(first: terminal as UIView, next: \.superview).allSatisfy { !$0.isHidden && $0.alpha > 0.01 }
                && terminal.bounds.width > 100 && terminal.bounds.height > 100
                && page.panes.controller.view.bounds.contains(terminal.convert(terminal.bounds, to: page.panes.controller.view))
        }
    }

    @Test("@spec IPAD-2.34: When an iPad window changes between regular and compact width while its agent shows the terminal, the application shall show the same terminal in the new layout, where it can take the keyboard.", .timeLimit(.minutes(2)))
    func theTerminalSurvivesAChangeOfWidth() async throws {
        let page = try WindowPage(mode: .terminal, sizeClass: .regular, reportsControl: true)
        defer { page.close() }
        let client = try #require(page.clients["agent"]), socket = page.panes.sockets[0]
        try await reportOwner(.thisDevice, of: client, over: socket)
        try await page.mount()
        try await waitUntil("the iPad layout") { layout(of: page) == .regular && shownTerminal(in: page) != nil }
        let terminal = try #require(shownTerminal(in: page))
        // Hiding a terminal drops unsent typing and cancels an upload, so no crossing may hide it.
        let hidden = client.droppedInputCount, sizesBefore = socket.resizes.count
        for sizeClass in (0..<12).map({ $0.isMultiple(of: 2) ? UserInterfaceSizeClass.compact : .regular }) {
            let before = socket.sent.count
            page.panes.setWidth(sizeClass)
            try await waitUntil("the other layout") { layout(of: page) == sizeClass }
            // The layout that left can still take the terminal with it.
            try await Task.sleep(for: .milliseconds(500))
            let sent = socket.sent.dropFirst(before)
            #expect(!sent.contains(.visibility(.hidden)) && client.droppedInputCount == hidden, "\(sizeClass)")
            #expect(try #require(shownTerminal(in: page)) === terminal, "\(sizeClass)")
            // The next change comes while the terminal has the keyboard.
            #expect(terminal.terminalView.becomeFirstResponder(), "\(sizeClass)")
        }
        // One size for each layout, and none for a layout on its way in or out.
        let sizes = Array(socket.resizes.dropFirst(sizesBefore))
        #expect(client.isOwner && !sizes.isEmpty && sizes.count <= 12 && Set(sizes).count == 2, "\(sizes)")
    }

    @Test("@spec IPAD-2.35: When an iPad window becomes compact before its terminal has taken the keyboard that the user asked for, the application shall give the terminal the keyboard once the window is wide again.", .timeLimit(.minutes(1)))
    func aKeyboardRequestSurvivesAChangeOfWidth() async throws {
        let page = try WindowPage(mode: .terminal, sizeClass: .regular)
        defer { page.close() }
        try await page.mount()
        try await waitUntil("the terminal") { layout(of: page) == .regular && shownTerminal(in: page) != nil }
        page.state.requestActiveTerminal()
        page.panes.setWidth(.compact)
        try await waitUntil("the compact layout") { layout(of: page) == .compact }
        #expect(page.state.pendingFocusRequests == 1)
        page.panes.setWidth(.regular)
        try await waitUntil("the keyboard") { layout(of: page) == .regular && shownTerminal(in: page)?.terminalView.isFirstResponder == true }
        try await Task.sleep(for: .milliseconds(500))
        #expect(shownTerminal(in: page)?.terminalView.isFirstResponder == true && page.state.pendingFocusRequests == 0)
    }

    @Test("@spec IPAD-2.36: While two iPad windows show the same agent, when one of them changes width, the application shall keep a terminal in each window.", .timeLimit(.minutes(1)))
    func twoWindowsShowOneAgent() async throws {
        // Each window keeps its own terminals, as each root view of the app does.
        let first = try WindowPage(mode: .terminal, sizeClass: .regular)
        defer { first.close() }
        try await first.mount()
        let second = try WindowPage(mode: .terminal, sizeClass: .regular, host: first.panes.host)
        defer { second.close() }
        try await second.mount()
        try await waitUntil("both terminals") { shownTerminal(in: first) != nil && shownTerminal(in: second) != nil }
        for (page, sizeClass) in [(first, UserInterfaceSizeClass.compact), (second, .compact), (first, .regular)] {
            page.panes.setWidth(sizeClass)
            try await waitUntil("the other layout") { layout(of: page) == sizeClass }
            try await Task.sleep(for: .milliseconds(500))
            #expect(shownTerminal(in: first) != nil && shownTerminal(in: second) != nil)
        }
    }

    @Test("@spec IOS-4.83: When the user leaves an agent's page on iPhone and opens it again, the application shall show the agent's terminal again, ready for the keyboard.", .timeLimit(.minutes(1)))
    func aReopenedPageShowsItsTerminal() async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        try page.mount()
        for session in ["agent", "agent", "other", "agent"] {
            page.open(session)
            try await waitUntil("the terminal of \(session)") {
                page.terminals.first { $0 === page.panes.pool.cached(.init(hostID: page.panes.host.id, sessionName: session))?.container }
                    .map { $0.window != nil && $0.bounds.width > 100 && $0.terminalView.becomeFirstResponder() } == true
            }
            // Going from one agent to another replaces the page without the list between them.
            guard session == "agent" else { continue }
            page.open(nil)
            try await waitUntil("the list") { page.terminals.isEmpty }
        }
    }

    /// Every control in the window, with those of a sheet or popover over the page.
    private func controls(in page: WindowPage) -> [NSObject] {
        var roots: [UIView] = [], controller: UIViewController? = page.panes.controller
        while let next = controller { roots.append(next.view); controller = next.presentedViewController }
        roots.forEach { $0.layoutIfNeeded() }
        return roots.flatMap { accessibilityObjects(in: $0) }
    }
    private func press(_ label: String, in page: WindowPage, last: Bool = false) async throws {
        func matches() -> [NSObject] { controls(in: page).filter { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) } }
        try await waitUntil(label) { !matches().isEmpty }
        _ = (last ? matches().last : matches().first)?.accessibilityActivate()
    }

    /// Presses a toolbar button of the sheet over the page, which UIKit draws and sends.
    private func pressBarButton(_ label: String, in page: WindowPage) async throws {
        func bars(_ view: UIView) -> [UINavigationBar] { (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(bars) }
        func item() -> UIBarButtonItem? {
            page.panes.controller.presentedViewController.map { bars($0.view) }?
                .flatMap { $0.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? [] }
                .first { $0.accessibilityLabel == label || $0.title == label }
        }
        try await waitUntil(label) { item()?.action != nil }
        let button = try #require(item())
        try #require(UIApplication.shared.sendAction(try #require(button.action), to: button.target, from: button, for: nil))
    }

    enum HomeControl: CaseIterable { case row, rowWithoutItsPane, sheet, sheetOpen }

    @Test("@spec AGENT-6.527: While the application is in Chat mode, when the user presses Open terminal on iPhone Home, the application shall open the agent in its terminal as a visit, which ends with the prompt if the agent needs input and stays until the user ends it otherwise, and keep the mode.",
          .enabled(if: UIDevice.current.userInterfaceIdiom == .phone), .timeLimit(.minutes(1)), arguments: HomeControl.allCases)
    func homeOpensTheTerminal(from control: HomeControl) async throws {
        let inSheet = control == .sheet || control == .sheetOpen
        let question = inSheet ? "Is the preview right?" : "Which color?"
        let page = try WindowPage(mode: .chat, sizeClass: .compact,
                                  asking: .init(title: "Agents", completed: "Ready", next: "Review", need: question),
                                  knowsPane: control != .rowWithoutItsPane)
        defer { page.close() }
        try await page.mount(opening: nil, opensSheets: true)
        try await waitUntil("the question") { controls(in: page).contains { $0.accessibilityLabel == question } }
        // Home ignores a press on a row that has only just arrived.
        try await Task.sleep(for: SidebarPointerGuard.settling + .milliseconds(200))
        try await press(question, in: page)
        if control == .sheet { try await pressBarButton("Open terminal", in: page) }
        if control == .sheetOpen { try await press("Open", in: page) }
        // Without its pane, the first agent opens, and it has no prompt to answer.
        let session = control == .rowWithoutItsPane ? "agent" : "other"
        try await waitUntil("the agent's page") { button("Agents and context", in: page) != nil && page.state.focusedPaneId == session }
        try await Task.sleep(for: .milliseconds(500))
        let visits = page.state.agentViews.state.visits
        switch control {
        case .row, .sheet: #expect(visits[page.tab(session)]?.reason == .prompt && visits[page.tab(session)]?.phase == .asking)
        case .rowWithoutItsPane: #expect(visits[page.tab(session)]?.reason == .chosen)
        case .sheetOpen: #expect(visits.isEmpty)
        }
        #expect(page.terminals.isEmpty == (control == .sheetOpen) && (backToChat(in: page) == nil) == (control == .sheetOpen))
        #expect(page.state.agentViews.state.mode == .chat)
    }

    /// How an agent is opened while another host, or none, is selected.
    enum PhoneRoute: CaseIterable { case notification, list }

    @Test("@spec AGENT-6.543: While the application is in Chat mode, when a notification or the list of worktrees opens an agent on iPhone before its host is selected or has reported its worktrees, the application shall show the agent's Chat without showing its terminal first, and shall not take control of the terminal or resize it.",
          .enabled(if: UIDevice.current.userInterfaceIdiom == .phone), .timeLimit(.minutes(1)),
          arguments: KnownWorktrees.allCases.map { (PhoneRoute.notification, $0) } + KnownWorktrees.allCases.dropFirst().map { (.list, $0) })
    func chatOpensBeforeTheTerminal(from route: PhoneRoute, knowing known: KnownWorktrees) async throws {
        let question = "Is the preview right?"
        let page = try WindowPage(mode: .chat, sizeClass: .compact,
                                  asking: .init(title: "Agents", completed: "Ready", next: "Review", need: question), reportsControl: true)
        defer { page.close() }
        let socket = page.panes.sockets[1]
        try await reportOwner(.nobody, of: try #require(page.clients["other"]), over: socket)
        let before = socket.sent.count
        if route == .notification { page.answers = .none }
        try await page.mount(opening: nil, opensSheets: route == .list, knowing: known)
        switch route {
        case .notification:
            // The list asks every host first, so that the last request is the notification's own.
            try await waitUntil("the list's requests") { page.requests == (known == .anotherHost ? 2 : 1) }
            page.notifications.open(MobileAgentNotifications.request(for: .init(
                identifier: "tap", pushDelivery: nil, timestamp: Date(), title: "Agents", subtitle: "", body: question,
                route: .init(hostID: page.panes.host.id, worktreePath: "/agents", worktreeID: nil, originDeviceID: nil, paneID: "other"))))
            try await Task.sleep(for: .milliseconds(500))
            // A host that never answers leaves the person on the list.
            #expect(page.terminals.isEmpty && button("Agents and context", in: page) == nil)
            // While the list still waits for its rows.
            page.answers = .onlyLastRequest
        case .list:
            try await waitUntil("the question") { controls(in: page).contains { $0.accessibilityLabel == question } }
            try await Task.sleep(for: SidebarPointerGuard.settling + .milliseconds(200))
            try await press(question, in: page)
            try await press("Open", in: page)
        }
        var showedTerminal = false
        try await waitUntil("Chat") {
            showedTerminal = showedTerminal || !page.terminals.isEmpty
            return button("Show Terminal", in: page) != nil && page.state.focusedPaneId == "other"
        }
        page.answers = .all
        try await Task.sleep(for: .milliseconds(500))
        #expect(!showedTerminal && page.terminals.isEmpty)
        // The pane keeps the terminal view that it builds, even behind Chat.
        #expect(page.panes.pool.cached(.init(hostID: page.panes.host.id, sessionName: "other"))?.container == nil)
        let sent = socket.sent.dropFirst(before)
        #expect(!sent.contains { [.control, .resize, .input, .visibility(.visible)].contains($0) }, "\(sent)")
        #expect(page.state.agentViews.state.visits.isEmpty)
    }

    enum HistoryControl: CaseIterable { case line, button }

    private static let sentMessage = "Restore the scrollback after reconnecting"

    /// A page whose agent "other" holds the message far up its terminal, and its worktree's report.
    private func messagePage(_ mode: AgentViewMode, sizeClass: UserInterfaceSizeClass, control: HistoryControl,
                             host: Host? = nil, reportsControl: Bool = false) throws -> WindowPage {
        var history = WorktreeHistory()
        history.record(.init(text: control == .line ? Self.sentMessage
            : "<graftty-peer-message agent=\"/repo/layout#claude\">\(Self.sentMessage)</graftty-peer-message>", at: Date()))
        // The phone's Home lists only worktrees with a question.
        let page = try WindowPage(mode: mode, sizeClass: sizeClass, asking: sizeClass == .regular ? nil
            : .init(title: "Agents", completed: "Ready", next: "Review", need: "Which color?"), history: history, host: host, reportsControl: reportsControl)
        let filler = String(repeating: "Working on the next step\r\n", count: 120)
        page.clients["other"]?.session.receive(Data((filler + "> \(Self.sentMessage)\r\n" + filler).utf8))
        return page
    }

    /// Opens the worktree's report and chooses the message in it.
    private func chooseMessage(with control: HistoryControl, in page: WindowPage) async throws {
        func report() -> UIAccessibilityCustomAction? {
            controls(in: page).lazy.compactMap { $0.accessibilityCustomActions?.first { $0.name == "Show report" } }.first
        }
        try await waitUntil("the worktree's row") { report() != nil }
        let action = try #require(report())
        if let handler = action.actionHandler { _ = handler(action) }
        else { _ = (action.target as? NSObject)?.perform(action.selector, with: action) }
        if control == .line {
            try await press(Self.sentMessage, in: page)
        } else {
            func peer() -> NSObject? { controls(in: page).first { $0.accessibilityLabel?.contains(Self.sentMessage) == true } }
            try await waitUntil("the message") { peer() != nil }
            _ = peer()?.accessibilityActivate()
            try await press("Show in terminal", in: page, last: true)
        }
    }

    private func waitForMessageAtTop(in page: WindowPage) async throws {
        try await waitUntil("the message at the top of the terminal") {
            guard let scrollbar = shownTerminal("other", in: page)?.snapshotScrollView.scrollbar else { return false }
            return scrollbar.offset > 0 && scrollbar.offset + scrollbar.len < scrollbar.total
        }
    }

    /// Where the user is before choosing the message of "other", which shows Chat, in the report.
    enum ChatReportOrigin: CaseIterable { case home, iPad, iPadWithTheAgentOnStage }

    @Test("@spec AGENT-6.528: When the user chooses Show in terminal, or a message you sent, in a worktree's report on iPad or iPhone while its agent shows Chat, the application shall open that agent's terminal as a visit, close the report and scroll the terminal to the message once it is there, and keep the mode.", .timeLimit(.minutes(1)),
          arguments: ChatReportOrigin.allCases, HistoryControl.allCases)
    func theReportShowsAMessageInTheTerminal(from origin: ChatReportOrigin, control: HistoryControl) async throws {
        let page = try messagePage(.chat, sizeClass: origin == .home ? .compact : .regular, control: control)
        defer { page.close() }
        try await page.mount(opening: origin == .home ? nil : origin == .iPad ? "agent" : "other", opensSheets: true)
        if origin == .iPadWithTheAgentOnStage {
            try await waitUntil("the agent's Chat") { button("Show Terminal", in: page) != nil && page.state.focusedPaneId == "other" }
            #expect(page.terminals.isEmpty)
        }
        try await chooseMessage(with: control, in: page)
        try await waitUntil("the agent's terminal") { !page.terminals.isEmpty && page.state.focusedPaneId == "other" }
        #expect(page.state.agentViews.state.visits[page.tab("other")]?.reason == .chosen)
        try await waitForMessageAtTop(in: page)
        try await waitUntil("the report closes") { page.panes.controller.presentedViewController == nil }
        #expect(page.state.agentViews.state.mode == .chat && page.state.agentViews.state.visits.count == 1)
    }

    /// Where the user is before choosing the message of "other" in the report.
    enum ReportOrigin: CaseIterable { case home, homeAfterAnotherAgent, homeAfterTheAgent, iPad, iPadWithTheAgentOnScreen }

    @Test("@spec AGENT-6.539: While the application is in Terminal mode, when the user chooses Show in terminal, or a message you sent, in a worktree's report on iPad or iPhone, the application shall open that agent's terminal and close the report unless the terminal is already on screen, scroll it to the message, start no visit and leave control of the terminal where it is.", .timeLimit(.minutes(1)),
          arguments: ReportOrigin.allCases, HistoryControl.allCases)
    func theReportOpensItsAgentInTerminalMode(from origin: ReportOrigin, control: HistoryControl) async throws {
        let isPhone = origin != .iPad && origin != .iPadWithTheAgentOnScreen
        let page = try messagePage(.terminal, sizeClass: isPhone ? .compact : .regular, control: control, reportsControl: true)
        defer { page.close() }
        try await reportOwner(.anotherDevice, of: #require(page.clients["other"]), over: page.panes.sockets[1])
        let steps = SidebarStepController(sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        page.state.stepController = steps
        try await page.mount(opening: isPhone ? nil : origin == .iPad ? "agent" : "other", opensSheets: true)
        if origin == .homeAfterAnotherAgent || origin == .homeAfterTheAgent {
            // A terminal that left the screen stays ready behind Home.
            let session = origin == .homeAfterTheAgent ? "other" : "agent"
            page.panes.setWidth(.regular)
            page.state.select(hostID: page.panes.host.id, worktreePath: "/agents", paneID: session)
            try await waitUntil("the iPad layout") { shownTerminal(session, in: page) != nil }
            page.panes.setWidth(.compact)
            try await waitUntil("the phone's page") { layout(of: page) == .compact && shownTerminal(session, in: page) != nil }
            func back() -> NSObject? { controls(in: page).first { $0.accessibilityLabel?.hasPrefix("Back to worktrees") == true } }
            try await waitUntil("the Back button") { back() != nil }
            _ = back()?.accessibilityActivate()
        }
        if isPhone {
            try await waitUntil("Home") { page.terminals.isEmpty }
            // Home ignores a press on a row that has only just arrived.
            try await Task.sleep(for: SidebarPointerGuard.settling + .milliseconds(200))
        } else {
            try await waitUntil("the agent on screen") { shownTerminal(origin == .iPad ? "agent" : "other", in: page) != nil }
        }
        // Opening the agent ends a move through the sidebar with Command and the arrow keys.
        if origin == .iPad {
            steps.step(forward: true)
            #expect(steps.isStepping)
        }
        try await chooseMessage(with: control, in: page)
        try await waitForMessageAtTop(in: page)
        #expect(!steps.isStepping)
        #expect(page.state.focusedPaneId == "other" && page.state.agentViews.state.visits.isEmpty)
        #expect(page.state.agentViews.state.mode == .terminal && !page.panes.sockets[1].sent.contains(.control))
        if origin == .iPadWithTheAgentOnScreen {
            #expect(page.panes.controller.presentedViewController != nil)
        } else {
            try await waitUntil("the report closes") { page.panes.controller.presentedViewController == nil }
        }
    }

    @Test("@spec AGENT-6.541: While two iPad windows show the same agent's terminal, when the user chooses Show in terminal, or a message you sent, in the report of one window, the application shall scroll the terminal only in that window.", .timeLimit(.minutes(1)), arguments: HistoryControl.allCases)
    func onlyTheWindowThatAskedScrolls(control: HistoryControl) async throws {
        let asking = try messagePage(.terminal, sizeClass: .regular, control: control)
        defer { asking.close() }
        try await asking.mount(opening: "other", opensSheets: true)
        let second = try messagePage(.terminal, sizeClass: .regular, control: control, host: asking.panes.host)
        defer { second.close() }
        try await second.mount(opening: "other", opensSheets: true)
        func isAtBottom(_ page: WindowPage) -> Bool {
            guard let scrollbar = shownTerminal("other", in: page)?.snapshotScrollView.scrollbar else { return false }
            return scrollbar.offset > 0 && scrollbar.offset + scrollbar.len == scrollbar.total
        }
        try await waitUntil("both terminals") { isAtBottom(asking) && isAtBottom(second) }
        try await chooseMessage(with: control, in: asking)
        try await waitForMessageAtTop(in: asking)
        #expect(isAtBottom(second))
    }

    /// The chord UIKit would find from the page, without the simulator's own key events.
    private func pressSwitchChord(in page: some AgentPageViews) throws {
        var responders: [UIResponder] = page.find(UIView.self), pending: [UIViewController] = [page.panes.controller]
        while let next = pending.popLast() { responders.append(next); pending += next.children }
        func chord(of responder: UIResponder) -> UIKeyCommand? {
            responder.keyCommands?.first { $0.input == "t" && $0.modifierFlags == [.control, .command] }
        }
        // A focused terminal answers before the page does.
        let responder = try #require(responders.first { chord(of: $0) != nil && $0.isFirstResponder } ?? responders.last { chord(of: $0) != nil })
        let command = try #require(chord(of: responder))
        let action = try #require(command.action)
        let target = try #require(responder.target(forAction: action, withSender: command))
        try #require(UIApplication.shared.sendAction(action, to: target, from: command, for: nil))
    }

    @Test("@spec AGENT-6.524: When the user presses Control-Command-T while an agent is open on iPhone, the application shall change the mode once for each press, whether the terminal, Chat's message field or nothing has the keyboard.", .timeLimit(.minutes(1)), arguments: [false, true])
    func thePhoneChordFlipsTheMode(hasKeyboard: Bool) async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.open("agent")
        try page.mount()
        try await waitUntil("the terminal") { !page.terminals.isEmpty && agentViewSwitch(in: page) != nil }
        let terminal = try #require(page.terminals.first?.terminalView)
        if hasKeyboard {
            try await waitUntil("the keyboard") { terminal.isFirstResponder || terminal.becomeFirstResponder() }
        } else {
            terminal.resignFirstResponder()
        }
        try pressSwitchChord(in: page)
        #expect(page.agentViews.state.mode == .chat)
        try await waitUntil("Chat") {
            page.terminals.isEmpty && !page.find(UITextView.self).isEmpty && (page.focusedComposer != nil) == hasKeyboard
        }
        try pressSwitchChord(in: page)
        #expect(page.agentViews.state.mode == .terminal)
        try await waitUntil("the terminal again") { !page.terminals.isEmpty }
    }

    @Test("@spec AGENT-6.529: When the user closes the shell sheet over an agent's Chat on iPhone and then changes the mode, the application shall leave the on-screen keyboard down.", .timeLimit(.minutes(1)))
    func closingTheShellSheetOverChatAsksForNoKeyboard() async throws {
        let page = try PhonePage(mode: .chat, reportsControl: true)
        defer { page.panes.close() }
        let client = try #require(page.clients["agent"]), socket = page.panes.sockets[0]
        try await waitUntil("a live terminal") { client.connectionState == .live && socket.clientID != nil }
        client.handleTextFrame(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "agent", ownerClientID: try #require(socket.clientID), ownerKind: .ios,
            grid: .init(cols: 80, rows: 24), epoch: 1)).encoded())
        try #require(client.isOwner)
        page.open("agent")
        try page.mount()
        try await waitUntil("Chat") { button("Agents and context", in: page) != nil && page.terminals.isEmpty }
        _ = button("Agents and context", in: page)?.accessibilityActivate()
        try await waitUntil("the sidebar") { button("Terminal", in: page) != nil }
        _ = button("Terminal", in: page)?.accessibilityActivate()
        try await waitUntil("the shell sheet") { page.panes.controller.presentedViewController?.isBeingPresented == false }
        page.panes.controller.dismiss(animated: false)
        try await waitUntil("the sheet closes") { page.panes.controller.presentedViewController == nil }
        try await Task.sleep(for: .milliseconds(500))

        try flip(page)
        try await waitUntil("the terminal") { !page.terminals.isEmpty }
        try await Task.sleep(for: .milliseconds(700))
        #expect(page.find(UIView.self) { $0.isFirstResponder && $0 is UITextInput }.isEmpty)
    }

    @Test("@spec AGENT-6.530: While a window shows its notice about a change of mode on iPhone, when the user opens another agent in that window, the application shall keep showing the notice.", .timeLimit(.minutes(1)))
    func theNoticeFollowsToAnotherAgent() async throws {
        let page = try PhonePage()
        defer { page.panes.close() }
        page.open("agent")
        try page.mount()
        try await waitUntil("the header") { agentViewSwitch(in: page) != nil }
        try flip(page)
        try await waitUntil("the notice") { button("All agents now open in Chat", in: page) != nil }
        page.open("other")
        try await waitUntil("the other agent") { button("other, sample-worktree · mini", in: page) != nil }
        #expect(button("All agents now open in Chat", in: page) != nil)
    }

    @Test("@spec AGENT-6.532: The application shall describe opening an agent from its card and closing a decision without naming a terminal, because what they show follows the mode.")
    func controlsThatFollowTheModeDoNotNameATerminal() async throws {
        let panes = try LinkPanes(deviceID: nil)
        defer { panes.close() }
        let page = try PhonePage()
        defer { page.panes.close() }
        let row = try #require(page.rows.first)
        try panes.mount(VStack {
            MobileWorktreeOverviewView(host: panes.host, path: row.path, overview: .init(worktree: row), theme: .fallback, onSelect: { _ in })
            MobileWorktreeDecision(host: panes.host, context: .init(worktree: row), hide: {})
        }.environment(WorktreeDecisionStore()), iPad: false)
        func hints() -> [String] {
            panes.controller.view.layoutIfNeeded()
            return accessibilityObjects(in: panes.controller.view).compactMap { $0.accessibilityHint }.filter { !$0.isEmpty }
        }
        try await waitUntil("the card and the decision") {
            accessibilityObjects(in: panes.controller.view).contains { $0.accessibilityLabel == "Close decision" } && !hints().isEmpty
        }
        #expect(hints().contains("Opens this agent") && hints().contains("Close"), "\(hints())")
        #expect(!hints().contains { $0.localizedCaseInsensitiveContains("terminal") }, "\(hints())")
    }

    /// Opens the agent in Chat while `owner` controls its terminal.
    private func chatPage(iPad: Bool, owner: TerminalOwner, items: [AgentChatItem] = []) async throws -> any AgentTerminalPage {
        let page: any AgentTerminalPage
        if iPad {
            let pad = try AgentPage(mode: .chat, reportsControl: true, items: items)
            try await reportOwner(owner, in: pad)
            try pad.mount()
            page = pad
        } else {
            let phone = try PhonePage(mode: .chat, reportsControl: true, items: items)
            try await reportOwner(owner, in: phone)
            phone.open("agent")
            try phone.mount()
            page = phone
        }
        try await waitUntil("Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
        try await Task.sleep(for: .milliseconds(400))
        return page
    }

    @Test("@spec AGENT-6.533: While an agent shows Chat on iPhone or iPad, the application shall show neither Take Control nor the progress of a paste into its terminal nor an error from one, and when the terminal shows, the application shall show that progress or error, and Take Control if this device does not control the terminal.",
          .timeLimit(.minutes(1)), arguments: [false, true], [TerminalOwner.anotherDevice, .nobody])
    func chatNeverOffersControl(iPad: Bool, owner: TerminalOwner) async throws {
        let page = try await chatPage(iPad: iPad, owner: owner)
        defer { page.panes.close() }
        let pasteError = owner == .nobody ? "The image is too large." : "Image paste was interrupted because pane control changed."
        page.agentClient.imagePasteError = pasteError
        try await Task.sleep(for: .milliseconds(300))
        #expect(button("Take Control", in: page) == nil)
        #expect(button(pasteError, in: page) == nil)

        page.state.flipAgentView()
        try await waitUntil("the terminal's controls") {
            !page.terminals.isEmpty && button("Take Control", in: page) != nil && button(pasteError, in: page) != nil
        }
        page.state.flipAgentView()
        try await waitUntil("Chat without them") {
            page.terminals.isEmpty && button("Take Control", in: page) == nil && button(pasteError, in: page) == nil
        }
    }

    /// AGENT-6.533, for a paste that the host has yet to confirm.
    @Test("Chat on iPhone and iPad hides the progress of a paste into its terminal", .timeLimit(.minutes(1)), arguments: [false, true])
    func chatHidesAPasteInProgress(iPad: Bool) async throws {
        let page = try await chatPage(iPad: iPad, owner: .thisDevice)
        defer { page.panes.close() }
        let progress = "Pasting image…"
        page.state.flipAgentView()
        try await waitUntil("the terminal") { page.hostSeesTerminal && page.hostHasTerminalSize }
        page.agentClient.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        page.agentClient.sendImagePaste(Data([1]))
        try await waitUntil("the progress") { button(progress, in: page) != nil }

        page.state.flipAgentView()
        try await waitUntil("Chat") { page.terminals.isEmpty && !page.find(UITextView.self).isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        #expect(page.agentClient.imagePasteProgress == 1)
        #expect(button(progress, in: page) == nil)
        page.state.flipAgentView()
        try await waitUntil("the progress again") { !page.terminals.isEmpty && button(progress, in: page) != nil }
    }

    /// What happens to the terminal while Chat holds a request to control it.
    enum HeldRequest: CaseIterable { case followed, ownerless, taken, takenAndReleased, reconnected }

    @Test("@spec AGENT-6.534: When an agent opens on iPhone with a request to control its terminal while the application is in Chat mode, the application shall not ask for control while Chat shows, and when the user goes to the agent's terminal, the application shall report the terminal visible and then ask for control once. If another device gains control first, or controls the terminal after this device connects again, then the application shall drop the request.",
          .timeLimit(.minutes(1)), arguments: HeldRequest.allCases)
    func chatHoldsARequestForControl(_ held: HeldRequest) async throws {
        let page = try PhonePage(mode: .chat, connects: false, reportsControl: true)
        defer { page.panes.close() }
        let socket = page.agentSocket
        func requests() -> Int { socket.sent.filter { $0 == .control }.count }
        try await reportOwner(held == .ownerless ? .nobody : .anotherDevice, in: page)
        page.open("agent", takesControl: true)
        try page.mount()
        try await waitUntil("Chat without a connection") { button("Show Terminal", in: page) != nil }
        try await Task.sleep(for: .milliseconds(400))
        #expect(requests() == 0)

        switch held {
        case .followed, .ownerless: break
        case .taken: try await reportOwner(.anotherDevice, in: page, epoch: 2)
        case .takenAndReleased:
            try await reportOwner(.anotherDevice, in: page, epoch: 2)
            try await Task.sleep(for: .milliseconds(200))
            try await reportOwner(.nobody, in: page, epoch: 3)
        case .reconnected:
            // A host that restarted can repeat its epochs.
            page.agentClient.forceReconnectNow()
            try await waitUntil("a second connection") {
                socket.sent.filter { $0 == .hello(visible: false) }.count == 2
            }
            try await reportOwner(.anotherDevice, in: page)
        }
        if ![.followed, .ownerless].contains(held) {
            try await Task.sleep(for: .milliseconds(200))
            _ = button("Show Terminal", in: page)?.accessibilityActivate()
            try await waitUntil("the terminal") { !page.terminals.isEmpty && button("Take Control", in: page) != nil }
            try await Task.sleep(for: .milliseconds(400))
            #expect(requests() == 0, "The request overrode the other device")
            // The view behind the button has the same label.
            let takeControl = accessibilityObjects(in: page.panes.controller.view)
                .first { $0.accessibilityLabel == "Take Control" && $0.accessibilityTraits.contains(.button) }
            #expect(try #require(takeControl).accessibilityActivate())
            try await waitUntil("the user's own request") { requests() > 0 }
            try await Task.sleep(for: .milliseconds(200))
            #expect(requests() == 1)
            return
        }

        _ = button("Show Terminal", in: page)?.accessibilityActivate()
        try await waitUntil("the request for control") { requests() > 0 && !page.terminals.isEmpty }
        // The host refuses control to a device that it thinks shows no terminal.
        let before = socket.sent.prefix { $0 != .control }
        #expect(before.last { if case .visibility = $0 { true } else { false } } == .visibility(.visible))

        try await reportOwner(.thisDevice, in: page, epoch: 2)
        try await reportOwner(.anotherDevice, in: page, epoch: 3)
        _ = backToChat(in: page)?.accessibilityActivate()
        try await waitUntil("Chat again") { page.terminals.isEmpty && button("Show Terminal", in: page) != nil }
        _ = button("Show Terminal", in: page)?.accessibilityActivate()
        try await waitUntil("the terminal again") { !page.terminals.isEmpty }
        try await Task.sleep(for: .milliseconds(400))
        #expect(requests() == 1)
    }

    @Test("@spec AGENT-6.535: When an agent opens in Chat on iPhone or iPad, the application shall leave its terminal with the device that controls it, or with none, by reporting the terminal hidden from its first message to the host and sending no input, no resize and no request for control.",
          .timeLimit(.minutes(1)), arguments: [false, true], TerminalOwner.allCases)
    func openingChatLeavesControlAlone(iPad: Bool, owner: TerminalOwner) async throws {
        let page = try await chatPage(iPad: iPad, owner: owner)
        defer { page.panes.close() }
        // The host gives a terminal to the next device that reports it visible.
        #expect(page.agentSocket.sent.contains(.hello(visible: false)))
        #expect(page.agentSocket.sent.allSatisfy { [.hello(visible: false), .visibility(.hidden)].contains($0) }, "\(page.agentSocket.sent)")
        #expect(page.agentClient.isOwner == (owner == .thisDevice) && page.agentClient.isOwnerless == (owner == .nobody))
    }

    @Test("@spec AGENT-6.536: While an agent shows Chat on iPhone or iPad, when control of its terminal changes, the application shall keep the unsent message, the keyboard, the focus and the scroll position of Chat.",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func aChangeOfControlLeavesChatAlone(iPad: Bool) async throws {
        let items = (0..<60).map { AgentChatItem(id: "\($0)", turnID: nil, kind: $0 % 2 == 0 ? .user : .agent, text: "Message \($0)", isComplete: true) }
        let page = try await chatPage(iPad: iPad, owner: .thisDevice, items: items)
        defer { page.panes.close() }
        page.agentChat.draft = "Half a thought"
        let composer = try #require(page.find(UITextView.self) { $0.isEditable }.first)
        try #require(composer.becomeFirstResponder())
        func conversation() -> UIScrollView? {
            page.find(UIScrollView.self) { !($0 is UITextView) }.max { $0.contentSize.height < $1.contentSize.height }
        }
        let list = try #require(conversation())
        try #require(list.contentSize.height > list.bounds.height * 1.5)
        try await Task.sleep(for: .milliseconds(600))
        list.setContentOffset(.init(x: 0, y: list.contentSize.height / 3), animated: false)
        try await Task.sleep(for: .milliseconds(600))
        let offset = list.contentOffset, sent = page.agentSocket.sent.count

        for (epoch, owner) in zip(UInt64(2)..., [TerminalOwner.anotherDevice, .nobody, .thisDevice, .anotherDevice]) {
            try await reportOwner(owner, in: page, epoch: epoch)
            try await Task.sleep(for: .milliseconds(300))
            #expect(page.focusedComposer === composer, "\(owner)")
            #expect(composer.text == "Half a thought" && page.agentChat.draft == "Half a thought", "\(owner)")
            #expect(conversation() === list && abs(list.contentOffset.y - offset.y) < 1, "\(owner)")
        }
        #expect(page.agentSocket.sent.count == sent)
    }

    @Test("A file goes out from Chat while another device controls the terminal, and the terminal is left alone",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func chatSendsAFileWithoutControl(iPad: Bool) async throws {
        let page = try await chatPage(iPad: iPad, owner: .anotherDevice)
        defer { page.panes.close() }
        let chat = page.agentChat
        let owner = page.agentClient.ownershipSnapshot
        try await waitUntil("the conversation") { chat.snapshot != nil }
        let sent = try await sentDuring(page.agentSocket) {
            chat.draftDocuments = [.init(name: "notes.txt", data: Data("hello".utf8))]
            // Let the page react to the file.
            try await Task.sleep(for: .milliseconds(300))
            #expect(chat.canSend)
            await chat.send()
        }
        #expect(chat.draftDocuments.isEmpty)
        #expect(page.agentClient.ownershipSnapshot == owner)
        #expect(sent == [])
    }

    @Test("@spec AGENT-6.538: When the user flips to Chat as soon as an agent's terminal opens on iPhone or iPad, the application shall send the terminal no resize while Chat shows, and when the terminal shows again and this device still controls it, shall give it the size it has on screen.",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func flippingAtOnceKeepsTheResizeForTheTerminal(iPad: Bool) async throws {
        let page: any AgentTerminalPage
        if iPad {
            let pad = try AgentPage(mode: .terminal, reportsControl: true)
            try await reportOwner(.thisDevice, in: pad)
            try pad.mount()
            page = pad
        } else {
            let phone = try PhonePage(reportsControl: true)
            try await reportOwner(.thisDevice, in: phone)
            phone.open("agent")
            try phone.mount()
            page = phone
        }
        defer { page.panes.close() }
        let socket = page.agentSocket
        try await waitUntil("the first layout") { page.terminalSize != nil }
        let sent = try await sentDuring(socket) {
            page.state.flipAgentView()
            try await waitUntil("Chat") { page.terminals.isEmpty }
        }
        #expect(sent.drop { $0 != .visibility(.hidden) } == [.visibility(.hidden)])

        page.state.flipAgentView()
        try await waitUntil("the terminal's size") { page.hostHasTerminalSize }
    }

    private func terminalContainer(in root: UIView) async throws -> TerminalInputContainerView {
        var container: TerminalInputContainerView?
        func find(_ view: UIView) -> TerminalInputContainerView? {
            (view as? TerminalInputContainerView) ?? view.subviews.lazy.compactMap { find($0) }.first
        }
        try await waitUntil("mounted terminal") {
            root.layoutIfNeeded()
            container = find(root)
            container?.layoutIfNeeded()
            return (container?.terminalGridMetrics?.columns ?? 0) > 0
        }
        return try #require(container)
    }

}

/// A page of agents over live terminals, as a test sees it.
@MainActor
private protocol AgentPageViews {
    var panes: RemoteBrowserButtonTests.LinkPanes { get }
}

/// A page whose worktree has an agent called "agent", on iPhone or iPad.
@MainActor
private protocol AgentTerminalPage: AgentPageViews {
    var state: MobileAppModel { get }
    var chats: AgentChatModelStore<MobileChatTab> { get }
    var agentClient: SessionClient { get }
}

private extension AgentTerminalPage {
    var agentSocket: PreviewLifecycleSocket { panes.sockets[0] }
    /// The grid that the terminal on screen has room for. Nil before its first layout.
    var terminalSize: TerminalSize? {
        // Ghostty starts at 31x10 until it is laid out.
        terminals.first?.terminalGridMetrics.flatMap {
            $0.columns > 31 ? .init(cols: Int($0.columns), rows: Int($0.rows)) : nil
        }
    }
    /// The page connects while its terminal is still off screen, so the host hears that it is visible later.
    var hostSeesTerminal: Bool {
        agentSocket.sent.last { if case .visibility = $0 { true } else { false } } == .visibility(.visible)
    }
    var hostHasTerminalSize: Bool { terminalSize != nil && agentSocket.resizes.last == terminalSize }
    var agentChat: AgentChatModel { chats.model(for: .init(hostID: panes.host.id, worktreePath: "/agents", sessionName: "agent")) }
}

private extension AgentPageViews {
    /// Views on screen, looking through every subview.
    func find<T: UIView>(_ type: T.Type, where matches: (T) -> Bool = { _ in true }) -> [T] {
        func walk(_ view: UIView) -> [T] { ((view as? T).map { matches($0) ? [$0] : [] } ?? []) + view.subviews.flatMap(walk) }
        panes.controller.view.layoutIfNeeded()
        return walk(panes.controller.view)
    }
    var terminals: [TerminalInputContainerView] { find(TerminalInputContainerView.self) }
    var focusedTerminal: TerminalInputContainerView? { terminals.first { $0.terminalView.isFirstResponder } }
    var focusedComposer: UITextView? { find(UITextView.self) { $0.isFirstResponder }.first }
}

/// Chat that attaches at once, with a prompt it cannot answer while `asking`.
private func suppliedChat(asking: Bool, items: [AgentChatItem] = []) -> (AgentSessionInfo) -> AgentChatConnection {
    { agent in
        let request = AgentChatPendingRequest(id: "1", kind: .other, summary: "Pick a color?", canAnswerInChat: false)
        var snapshot = AgentChatSnapshot(binding: .init(agentID: agent.id, assignmentID: "A", conversationID: "C"), items: items,
                                         requests: asking ? [request] : [])
        snapshot.supportsDocuments = true
        let (updates, _) = AsyncStream<AgentChatUpdate>.makeStream()
        return AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .accepted }, answer: { _, _, _ in true })
    }
}

private struct TerminalSize: Hashable { let cols, rows: Int }

private final class PreviewLifecycleSocket: WebSocketClient, @unchecked Sendable {
    /// One thing this device told the host about the terminal.
    enum Sent: Equatable { case input, resize, control, hello(visible: Bool), pause, resume, credit, visibility(TerminalVisibility) }

    private let lock = NSLock()
    private var closes = 0
    private var log: [Sent] = []
    private var client: DisplayClientID?
    private var sizes: [TerminalSize] = []
    let supportsWebControlTextFrames: Bool
    init(supportsWebControlTextFrames: Bool = false) { self.supportsWebControlTextFrames = supportsWebControlTextFrames }
    var closeCount: Int { lock.withLock { closes } }
    /// What this device calls itself.
    var clientID: DisplayClientID? { lock.withLock { client } }
    /// Everything the host was sent, in order.
    var sent: [Sent] { lock.withLock { log } }
    /// The sizes that this device gave the terminal, in order.
    var resizes: [TerminalSize] { lock.withLock { sizes } }
    private func record(_ sent: Sent) { lock.withLock { log.append(sent) } }

    func send(_ frame: WebSocketFrame) async throws { record(.input) }
    func receive() async throws -> WebSocketFrame {
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }
    func sendHello(clientID: DisplayClientID, kind: DisplayClientKind, role: DisplayClientRole, visible: Bool, cols: Int, rows: Int) async {
        lock.withLock { client = clientID }
        record(.hello(visible: visible))
    }
    func resize(cols: Int, rows: Int) async { record(.resize) }
    func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {
        lock.withLock { sizes.append(.init(cols: cols, rows: rows)) }
        record(.resize)
    }
    func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async { record(.control) }
    func sendVisibility(_ visibility: TerminalVisibility) async { record(.visibility(visibility)) }
    func sendPause() async { record(.pause) }
    func sendResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async { record(.resume) }
    func acknowledgeOutputConsumed(bytes: Int, processingNanoseconds: UInt64?) { record(.credit) }
    func close() { lock.withLock { closes += 1 } }
}
#endif
