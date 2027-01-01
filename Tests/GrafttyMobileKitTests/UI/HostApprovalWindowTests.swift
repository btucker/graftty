#if canImport(UIKit)
import GrafttyProtocol
import SwiftUI
import Testing
import UIKit
@testable import GrafttyMobileKit

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostApprovalWindowTests {
    enum Covering: CaseIterable { case sheet, alert }

    @Test("@spec IOS-13.64: While another sheet or an alert is open, when an approval card opens, the application shall show it above them and below the app lock, and when the card closes it shall leave them open.",
          arguments: Covering.allCases)
    func opensAboveWhatIsAlreadyOpen(covering: Covering) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let approvals = HostApprovalsModel(send: { _, _, _ in .hostApprovals([]) })
        let host = Host(label: "Studio \(UUID())", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "studio"))
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: CoveredApp(approvals: approvals, covering: covering))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        try await wait("the \(covering) opens") { window.rootViewController?.presentedViewController?.view.window != nil }
        let covered = try #require(window.rootViewController?.presentedViewController)

        let entry = HostApprovalsModel.Entry(host: host, card: HostApprovalCard(
            id: UUID(), title: "Approve agent launch?", reason: "Launch Claude.", scope: nil, offersRemember: true,
            rememberByDefault: false, source: "graftty / fix-login", commandIsWaiting: true))
        approvals.open(entry)
        try await wait("the approval opens") { approvalWindow(titled: host.label, in: scene) != nil }
        let approval = try #require(approvalWindow(titled: host.label, in: scene))
        #expect(approval.windowLevel > window.windowLevel)
        #expect(approval.windowLevel < .appLock)
        #expect(approval.isKeyWindow)
        #expect(window.rootViewController?.presentedViewController === covered)

        approvals.dismiss(entry.id)
        try await wait("the approval closes") { approval.isHidden && window.isKeyWindow }
        #expect(window.rootViewController?.presentedViewController === covered)
        #expect(!covered.isBeingDismissed)
    }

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

    private func approvalWindow(titled title: String, in scene: UIWindowScene) -> UIWindow? {
        func showsApproval(_ view: UIView) -> Bool {
            (view as? UINavigationBar)?.topItem?.title == title || view.subviews.contains(where: showsApproval)
        }
        return scene.windows.first { !$0.isHidden && showsApproval($0) }
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        let happened = condition()
        try #require(happened, "Timed out before \(what)")
    }
}
#endif
