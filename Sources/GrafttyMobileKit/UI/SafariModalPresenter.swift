#if canImport(UIKit)
import SafariServices
import SwiftUI
import UIKit

/// UIKit presents Safari modally, without embedding or overlaying its system chrome.
struct SafariModalPresenter: UIViewControllerRepresentable {
    /// One opening of a page. SwiftUI can remove a presenter after another has replaced it,
    /// so each reports only on the opening it belongs to.
    struct Page: Equatable {
        let id: UUID
        /// `nil` while the page is being prepared.
        var url: URL?
    }

    let page: Page?
    let onPresent: () -> Void
    /// Done, or Safari's own action that opens the page in the browser app.
    let onFinish: (UUID) -> Void
    let onFailure: (UUID) -> Void
    let onRemove: (UUID) -> Void
    /// Adds an action to Safari's share menu. `nil` while the host can't be used.
    let hostActivity: (title: String, open: () -> Void)?
    var makeSafari: @MainActor (URL) -> SFSafariViewController = { SFSafariViewController(url: $0) }

    func makeUIViewController(context: Context) -> Anchor { Anchor() }
    func updateUIViewController(_ anchor: Anchor, context: Context) {
        anchor.onPresent = onPresent
        anchor.onFinish = onFinish
        anchor.onFailure = onFailure
        anchor.onRemove = onRemove
        anchor.hostActivity = hostActivity
        anchor.makeSafari = makeSafari
        anchor.page = page
        anchor.presentIfReady()
    }
    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) {
        let page = anchor.page
        anchor.close()
        if let page { anchor.onRemove?(page.id) }
    }

    final class Anchor: UIViewController, SFSafariViewControllerDelegate {
        /// How often, and how many times, to check whether whatever covers the browser has closed.
        private static let retry = (every: Duration.milliseconds(100), limit: 50)
        var page: Page?
        var onPresent: (() -> Void)?
        var onFinish: ((UUID) -> Void)?
        var onFailure: ((UUID) -> Void)?
        var onRemove: ((UUID) -> Void)?
        var hostActivity: (title: String, open: () -> Void)?
        var makeSafari: @MainActor (URL) -> SFSafariViewController = { SFSafariViewController(url: $0) }
        private var safari: SFSafariViewController?
        private var presentedID: UUID?
        private var waiting: (id: UUID, task: Task<Void, Never>)?
        private var hasAppeared = false
        private var canPresent: Bool { hasAppeared && view.window != nil && presentedViewController == nil }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            hasAppeared = true
            presentIfReady()
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            hasAppeared = false
        }
        func presentIfReady() {
            guard let page, let url = page.url else { closeSafari(); return }
            if presentedID != page.id { closeSafari() }
            guard safari == nil else { return }
            guard canPresent else { waitToPresent(page.id); return }
            stopWaiting()
            let safari = makeSafari(url)
            safari.delegate = self
            safari.dismissButtonStyle = .done
            // The presenting browser must keep observing scene and transport readiness while Safari is open.
            safari.modalPresentationStyle = .overFullScreen
            self.safari = safari
            presentedID = page.id
            present(safari, animated: true) { [weak self, weak safari] in
                guard let self, let safari, self.safari === safari else { return }
                onPresent?()
            }
            Task { @MainActor [weak self, weak safari] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, let safari, self.safari === safari else { return }
                if safari.presentingViewController == nil { fail(page.id) }
            }
        }
        /// UIKit doesn't say when a covering view closes, and it may never close.
        private func waitToPresent(_ id: UUID) {
            guard waiting?.id != id else { return }
            stopWaiting()
            waiting = (id, Task { @MainActor [weak self] in
                var checks = 0
                while checks < Self.retry.limit {
                    try? await Task.sleep(for: Self.retry.every)
                    guard !Task.isCancelled, let self else { return }
                    if canPresent { presentIfReady(); return }
                    // Nothing can appear while the app is in the background.
                    if view.window?.windowScene?.activationState != .background { checks += 1 }
                }
                self?.fail(id)
            })
        }
        private func stopWaiting() {
            waiting?.task.cancel()
            waiting = nil
        }
        private func fail(_ id: UUID) {
            onFailure?(id)
            close()
        }
        func close() {
            page = nil
            closeSafari()
        }
        private func closeSafari() {
            stopWaiting()
            safari?.delegate = nil
            // Dismiss from the presenter so an open share menu closes with Safari.
            if let safari, !safari.isBeingDismissed { safari.presentingViewController?.dismiss(animated: false) }
            safari = nil
            presentedID = nil
        }
        private func finish() {
            if let presentedID { onFinish?(presentedID) }
            close()
        }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { finish() }
        func safariViewControllerWillOpenInBrowser(_ controller: SFSafariViewController) { finish() }
        func safariViewController(_ controller: SFSafariViewController, activityItemsFor url: URL, title: String?) -> [UIActivity] {
            guard let hostActivity else { return [] }
            return [OpenOnHostActivity(title: hostActivity.title, open: hostActivity.open)]
        }
    }
}

private final class OpenOnHostActivity: UIActivity {
    private let title: String
    private let open: () -> Void

    init(title: String, open: @escaping () -> Void) {
        self.title = title
        self.open = open
        super.init()
    }

    override class var activityCategory: UIActivity.Category { .action }
    override var activityType: UIActivity.ActivityType? { .init("net.graftty.open-on-host") }
    override var activityTitle: String? { title }
    override var activityImage: UIImage? { UIImage(systemName: "desktopcomputer") }
    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }
    override func perform() {
        activityDidFinish(true)
        open()
    }
}
#endif
