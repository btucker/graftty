#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import LocalAuthentication
import SwiftUI
import Testing
import UIKit
@testable import GrafttyMobileKit

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct HostApprovalsModelTests {
    @Test("@spec IOS-13.55: When a directly paired host reports a changed approval revision or reconnects, the application shall fetch that host's open approval cards without waking it, and when the host reports no revision it shall clear the cards without a request.")
    func revisionsDriveListing() async {
        let host = FakeHost()
        let card = Self.card()
        let revision = UUID()
        host.feed.receive(Self.frame(revision), from: host.studio)
        await host.reply(.hostApprovals([card]))
        #expect(host.sent == [.init(request: .list, host: host.studio, wakesHost: false)])
        #expect(host.model.entries.map(\.card) == [card])

        host.feed.receive(Self.frame(revision), from: host.studio)
        #expect(host.sent.count == 1)
        host.feed.receive(.frame(.snapshot([])), from: host.studio)
        #expect(host.model.entries.map(\.card) == [card])

        host.feed.receive(.unavailable, from: host.studio)
        #expect(host.model.entries.isEmpty)
        host.feed.receive(Self.frame(revision), from: host.studio)
        await host.reply(.hostApprovals([card]))
        #expect(host.model.entries.count == 1)

        host.model.hostIsReconnecting(host.studio.id)
        host.feed.receive(Self.frame(revision), from: host.studio)
        await host.reply(.hostApprovals([card]))
        #expect(host.sent.count == 3)

        host.feed.receive(Self.frame(nil), from: host.studio)
        #expect(host.model.entries.isEmpty)
        #expect(host.sent.count == 3)
    }

    @Test("@spec IOS-13.56: If an approval list reply arrives after a newer list was requested, then the application shall discard it, and if a connected host's list request fails, then the application shall request it again.")
    func supersededAndFailedLists() async {
        let host = FakeHost()
        let stale = Self.card(), current = Self.card()
        host.model.receive(revision: UUID(), from: host.studio)
        await host.waitForRequests(1)
        host.model.receive(revision: UUID(), from: host.studio)
        await host.waitForRequests(2)
        await host.reply(.hostApprovals([current]), toRequest: 1)
        await host.reply(.hostApprovals([stale]), toRequest: 0)
        #expect(host.model.entries.map(\.card) == [current])

        host.model.receive(revision: UUID(), from: host.studio)
        await host.fail()
        #expect(host.model.entries.map(\.card) == [current])
        await host.reply(.hostApprovals([stale]))
        #expect(host.model.entries.map(\.card) == [stale])
    }

    @Test("@spec IOS-13.57: When the user approves a card, the application shall authenticate the device owner every time and only then send the answer, remembering the approval only when the card offers it and the user left it on.",
          arguments: [(true, true, HostApprovalDecision.remember), (true, false, .once), (false, true, .once)])
    func approvalAuthenticatesFirst(offers: Bool, remember: Bool, expected: HostApprovalDecision) async {
        let host = FakeHost()
        let entry = await host.show(Self.card(offersRemember: offers))
        let approval = Task { await host.model.approve(entry.id, remember: remember) }
        await host.waitForPrompt()
        #expect(host.answers.isEmpty)
        host.finishAuthentication(.success(()))
        await host.reply(.hostApprovals([]))
        await approval.value
        #expect(host.answers == [.answer(id: entry.card.id, decision: expected)])
        #expect(host.model.presented == nil)
        #expect(host.model.entries.isEmpty)
    }

    @Test("@spec IOS-13.58: If device owner authentication fails, is cancelled, or is still pending when the application enters the background, then the application shall send no answer and keep the approval card.")
    func unconfirmedApprovalSendsNothing() async {
        let host = FakeHost()
        let entry = await host.show(Self.card())
        for (error, hasMessage) in [(LAError.Code.authenticationFailed, true), (.userCancel, false)] {
            let approval = Task { await host.model.approve(entry.id, remember: false) }
            await host.waitForPrompt()
            host.finishAuthentication(.failure(LAError(error)))
            await approval.value
            guard case .ready(let problem) = host.model.presented?.phase else {
                Issue.record("The card should accept another answer")
                return
            }
            #expect((problem != nil) == hasMessage)
        }

        let approval = Task { await host.model.approve(entry.id, remember: false) }
        await host.waitForPrompt()
        host.model.applicationDidEnterBackground()
        host.finishAuthentication(.success(()))
        await approval.value
        #expect(host.model.presented?.phase == .ready(problem: nil))
        #expect(host.answers.isEmpty)
        #expect(host.model.entries == [entry])
    }

    @Test("@spec IOS-13.59: When the user denies a card, the application shall send the denial without authenticating, and if the host cannot be reached it shall keep the card and explain the failure.")
    func denialSkipsAuthentication() async {
        let host = FakeHost()
        let entry = await host.show(Self.card())
        let failed = Task { await host.model.deny(entry.id) }
        await host.fail()
        await failed.value
        #expect(host.model.presented?.phase
            == .ready(problem: "Couldn't confirm your answer with Studio Mac. Try again."))

        let denial = Task { await host.model.deny(entry.id) }
        await host.reply(.hostApprovals([]))
        await denial.value
        #expect(host.answers == Array(repeating: .answer(id: entry.card.id, decision: .deny), count: 2))
        #expect(host.prompts == 0)
        #expect(host.model.presented == nil)
    }

    @Test("@spec IOS-13.60: If an approval card expired or was answered elsewhere, then the application shall remove it, say so in an open sheet, and send no approval for any other card.")
    func goneCards() async {
        let host = FakeHost()
        let entry = await host.show(Self.card())
        let denial = Task { await host.model.deny(entry.id) }
        await host.reply(.error(code: HostApprovalRequest.goneCode, message: "", forceAllowed: false, shortStatus: nil))
        await denial.value
        #expect(host.model.entries.isEmpty)
        #expect(host.model.presented?.phase == .closed(HostApprovalRequest.goneMessage))

        let second = await host.show(Self.card())
        let approval = Task { await host.model.approve(second.id, remember: false) }
        await host.waitForPrompt()
        let other = Self.card()
        host.model.receive(revision: UUID(), from: host.studio)
        await host.reply(.hostApprovals([other]))
        #expect(host.model.presented?.phase == .closed(HostApprovalRequest.goneMessage))
        host.finishAuthentication(.success(()))
        await approval.value
        await host.model.approve(Self.id(other, on: host.studio), remember: false)
        #expect(host.answers.count == 1)
        #expect(host.model.entries.map(\.card) == [other])
    }

    @Test("A list requested before an answer cannot bring the answered card back")
    func answerRestartsAnEarlierList() async {
        let host = FakeHost()
        let entry = await host.show(Self.card())
        host.model.receive(revision: UUID(), from: host.studio)
        await host.waitForRequests(2)
        let denial = Task { await host.model.deny(entry.id) }
        await host.waitForRequests(3)
        await host.reply(.hostApprovals([]), toRequest: 2)
        await denial.value
        await host.reply(.hostApprovals([entry.card]), toRequest: 1)
        #expect(host.model.entries.isEmpty)
        await host.reply(.hostApprovals([]))
        #expect(host.model.entries.isEmpty)
    }

    @Test("@spec IOS-13.61: When the user taps an approval notification, the application shall connect to the host that sent it and open the card it names, or say the request expired or was already answered, without opening a worktree.")
    func notificationOpensItsCard() async throws {
        let host = FakeHost()
        let card = Self.card()
        let notifications = MobileAgentNotifications(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let event = RemoteNotificationEvent(
            id: card.id, kind: .hostApproval,
            origin: .init(deviceID: .init(value: "studio"), deviceLabel: "Studio Mac", relayDepth: 0),
            worktreeID: "", paneID: nil, title: "Approve?", body: "", timestamp: .now)
        notifications.openPush(event)
        notifications.restorePush(event, hostID: host.studio.id)
        #expect(notifications.pendingRoute == nil)
        let route = try #require(notifications.pendingApproval)
        #expect(route.hostID == host.studio.id)
        #expect(route.cardID == card.id)

        host.model.open(cardID: route.cardID, on: host.studio)
        await host.waitForRequests(1)
        host.model.hostBecameUnavailable(host.studio.id)
        host.model.receive(revision: nil, from: host.studio)
        #expect(host.model.presented?.phase == .loading)
        await host.reply(.hostApprovals([Self.card(), card]))
        #expect(host.sent == [.init(request: .list, host: host.studio, wakesHost: true)])
        #expect(host.model.presented?.card == card)
        #expect(host.model.presented?.phase == .ready(problem: nil))

        host.model.open(cardID: UUID(), on: host.studio)
        await host.reply(.hostApprovals([card]))
        #expect(host.model.presented?.phase == .closed(HostApprovalRequest.goneMessage))

        host.model.open(cardID: card.id, on: host.studio)
        await host.fail()
        #expect(host.model.presented?.phase
            == .closed("Couldn't reconnect to Studio Mac. Open the host and try again."))
    }

    @Test("@spec IOS-13.62: While more than one host is paired, the application shall answer a card only on the host that listed it, and when a host is removed it shall clear only that host's cards.")
    func cardsStayWithTheirHost() async {
        let host = FakeHost()
        let shared = Self.card()
        for paired in [host.studio, host.laptop] {
            host.model.receive(revision: UUID(), from: paired)
            await host.reply(.hostApprovals([shared]))
        }
        #expect(host.model.entries.map(\.host) == [host.studio, host.laptop])

        host.model.open(HostApprovalsModel.Entry(host: host.laptop, card: shared))
        let denial = Task { await host.model.deny(Self.id(shared, on: host.laptop)) }
        await host.reply(.hostApprovals([]))
        await denial.value
        #expect(host.sent.last?.host == host.laptop)
        #expect(host.model.entries.map(\.host) == [host.studio])

        host.feed.setHosts([host.laptop])
        #expect(host.model.entries.isEmpty)
    }

    private static func id(_ card: HostApprovalCard, on host: Host) -> HostApprovalsModel.Entry.ID {
        .init(hostID: host.id, cardID: card.id)
    }

    private static func frame(_ revision: UUID?) -> RemoteWorktreeUpdate {
        .frame(.snapshot([], sidebar: SidebarSnapshot(projects: [], approvalRevision: revision)))
    }

    @Test("@spec IOS-13.64: While another sheet or an alert is open, when an approval card opens, the application shall show it above them and below the app lock, and when the card closes it shall leave them open.",
          arguments: Covering.allCases)
    func opensAboveWhatIsAlreadyOpen(covering: Covering) async throws {
        let host = FakeHost()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: CoveredApp(approvals: host.model, covering: covering))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Self.wait("the \(covering) opens") { window.rootViewController?.presentedViewController?.view.window != nil }
        let covered = try #require(window.rootViewController?.presentedViewController)

        let entry = await host.show(Self.card())
        try await Self.wait("the approval opens") { Self.approvalWindow(in: scene) != nil }
        let approval = try #require(Self.approvalWindow(in: scene))
        #expect(approval.windowLevel > window.windowLevel)
        #expect(approval.windowLevel <= .alert)
        #expect(approval.isKeyWindow)
        #expect(window.rootViewController?.presentedViewController === covered)

        host.model.dismiss(entry.id)
        try await Self.wait("the approval closes") { approval.isHidden && window.isKeyWindow }
        #expect(window.rootViewController?.presentedViewController === covered)
        #expect(!covered.isBeingDismissed)
    }

    enum Covering: CaseIterable { case sheet, alert }

    private struct CoveredApp: View {
        let approvals: HostApprovalsModel
        let covering: Covering

        var body: some View {
            Color.clear
                .sheet(isPresented: .constant(covering == .sheet)) { Text("Half-written form") }
                .alert("Delete?", isPresented: .constant(covering == .alert)) { Button("Cancel") {} }
                .modifier(HostApprovalSheetPresenter(approvals: approvals))
        }
    }

    private static func approvalWindow(in scene: UIWindowScene) -> UIWindow? {
        func showsApproval(_ view: UIView) -> Bool {
            (view as? UINavigationBar)?.topItem?.title == "Studio Mac" || view.subviews.contains(where: showsApproval)
        }
        return scene.windows.first { !$0.isHidden && showsApproval($0) }
    }

    private static func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        let happened = condition()
        try #require(happened, "Timed out before \(what)")
    }

    private static func card(offersRemember: Bool = true) -> HostApprovalCard {
        HostApprovalCard(id: UUID(), title: "Approve agent launch?", reason: "Launch Claude.", scope: nil,
                         offersRemember: offersRemember, rememberByDefault: false, source: "graftty / fix-login",
                         commandIsWaiting: true)
    }

    @MainActor
    private final class FakeHost {
        struct Sent: Equatable {
            let request: HostApprovalRequest
            let host: Host
            let wakesHost: Bool
        }
        struct Unreachable: Error {}

        let studio = Host(label: "Studio Mac", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "studio"))
        let laptop = Host(label: "Laptop", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "laptop"))
        private(set) var sent: [Sent] = []
        private(set) var prompts = 0
        private var replies: [Int: CheckedContinuation<WorktreeManagementResponse, Error>] = [:]
        private var prompt: CheckedContinuation<Result<Void, Error>, Never>?
        private(set) lazy var model = HostApprovalsModel(
            send: { [unowned self] request, host, wakesHost in
                sent.append(Sent(request: request, host: host, wakesHost: wakesHost))
                let index = sent.count - 1
                return try await withCheckedThrowingContinuation { self.replies[index] = $0 }
            },
            authenticate: { [unowned self] _ in
                prompts += 1
                return await withCheckedContinuation { self.prompt = $0 }
            },
            retryDelay: {})
        private(set) lazy var feed = MultiHostFeed(coordinator: nil, updates: { _ in nil }, approvals: model)

        init() { feed.setHosts([studio, laptop]) }

        var answers: [HostApprovalRequest] { sent.map(\.request).filter { $0 != .list } }

        func show(_ card: HostApprovalCard) async -> HostApprovalsModel.Entry {
            model.receive(revision: UUID(), from: studio)
            await reply(.hostApprovals([card]))
            let entry = HostApprovalsModel.Entry(host: studio, card: card)
            model.open(entry)
            return entry
        }

        func waitForRequests(_ count: Int) async {
            while sent.count < count || replies[count - 1] == nil { await Task.yield() }
        }

        func waitForPrompt() async {
            while prompt == nil { await Task.yield() }
        }

        func finishAuthentication(_ result: Result<Void, Error>) {
            prompt?.resume(returning: result)
            prompt = nil
        }

        func reply(_ response: WorktreeManagementResponse, toRequest index: Int? = nil) async {
            await finish(index) { $0.resume(returning: response) }
        }

        func fail() async {
            await finish(nil) { $0.resume(throwing: Unreachable()) }
        }

        private func finish(
            _ index: Int?, _ resume: (CheckedContinuation<WorktreeManagementResponse, Error>) -> Void
        ) async {
            while replies.isEmpty || (index.map { replies[$0] == nil } ?? false) { await Task.yield() }
            let index = index ?? replies.keys.max()!
            resume(replies.removeValue(forKey: index)!)
            // The resumed main-actor work is queued ahead of these turns.
            for _ in 0..<20 { await Task.yield() }
        }
    }
}

@MainActor
struct HostApprovalTextTests {
    @Test("@spec IOS-13.63: The approval card shall draw the whole text of a request, including one of the longest size a host sends.")
    func longestTextIsDrawnToItsEnd() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.overrideUserInterfaceStyle = .light
        let text = String(repeating: "delete the build folder ", count: 256 * 1_024 / 24)
        window.rootViewController = UIHostingController(
            rootView: ScrollView { LongText(text).fixedSize(horizontal: false, vertical: true) })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let scroll = try #require(Self.scrollView(in: window))
        let end = scroll.contentSize.height - scroll.bounds.height
        #expect(end > 80_000)
        for offset in [0, end / 2, end] {
            scroll.contentOffset.y = offset
            window.layoutIfNeeded()
            #expect(try Self.darkPixels(in: window) > 1_000, "Nothing is drawn at \(offset) of \(end)")
        }
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }

    private static func darkPixels(in window: UIWindow) throws -> Int {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let middle = window.bounds.insetBy(dx: 0, dy: 150)
        let image = UIGraphicsImageRenderer(bounds: middle, format: format).image {
            window.layer.render(in: $0.cgContext)
        }
        let drawing = try #require(image.cgImage)
        var gray = [UInt8](repeating: 255, count: drawing.width * drawing.height)
        let context = try #require(CGContext(
            data: &gray, width: drawing.width, height: drawing.height, bitsPerComponent: 8, bytesPerRow: drawing.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(drawing, in: CGRect(x: 0, y: 0, width: drawing.width, height: drawing.height))
        return gray.count { $0 < 128 }
    }
}
#endif
