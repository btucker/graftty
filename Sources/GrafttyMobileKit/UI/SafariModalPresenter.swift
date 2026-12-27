#if canImport(UIKit)
import SafariServices
import SwiftUI
import UIKit

/// UIKit presents Safari modally, without embedding or overlaying its system chrome.
struct SafariModalPresenter: UIViewControllerRepresentable {
    let url: URL?
    let onPresent: () -> Void
    /// Done, or Safari's own action that opens the page in the browser app.
    let onFinish: () -> Void
    let onFailure: () -> Void
    let onRemove: () -> Void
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
        anchor.url = url
        anchor.presentIfReady()
    }
    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) {
        anchor.close()
        anchor.onRemove?()
    }

    final class Anchor: UIViewController, SFSafariViewControllerDelegate {
        var url: URL?
        var onPresent: (() -> Void)?
        var onFinish: (() -> Void)?
        var onFailure: (() -> Void)?
        var onRemove: (() -> Void)?
        var hostActivity: (title: String, open: () -> Void)?
        var makeSafari: @MainActor (URL) -> SFSafariViewController = { SFSafariViewController(url: $0) }
        private var safari: SFSafariViewController?
        private var hasAppeared = false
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
            guard let url else { close(); return }
            guard hasAppeared, safari == nil, view.window != nil, presentedViewController == nil else { return }
            let safari = makeSafari(url)
            safari.delegate = self
            safari.dismissButtonStyle = .done
            // The presenting browser must keep observing scene and transport readiness while Safari is open.
            safari.modalPresentationStyle = .overFullScreen
            self.safari = safari
            present(safari, animated: true) { [weak self, weak safari] in
                guard let self, let safari, self.safari === safari else { return }
                onPresent?()
            }
            Task { @MainActor [weak self, weak safari] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, let safari, self.safari === safari else { return }
                if safari.presentingViewController == nil { self.onFailure?(); self.close() }
            }
        }
        func close() {
            url = nil
            safari?.delegate = nil
            // Dismiss from the presenter so an open share menu closes with Safari.
            if let safari, !safari.isBeingDismissed { safari.presentingViewController?.dismiss(animated: false) }
            safari = nil
        }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { onFinish?(); close() }
        func safariViewControllerWillOpenInBrowser(_ controller: SFSafariViewController) { onFinish?(); close() }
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
