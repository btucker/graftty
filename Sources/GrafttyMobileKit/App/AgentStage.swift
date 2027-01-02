#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import UIKit

/// Tells the window's model which agents a screen shows. A visit to an agent's
/// terminal lasts only while some window shows that agent. Going to the
/// background or under a sheet keeps the stage; closing the window gives it up.
struct AgentStage: ViewModifier {
    let window: MobileAppModel
    /// Read in this modifier's own body, so a change of tabs doesn't redraw the
    /// whole screen around it.
    let tabs: () -> Set<AgentTabKey>
    /// The window width whose layout this screen belongs to.
    let sizeClass: UserInterfaceSizeClass
    @State private var screen = UUID()

    func body(content: Content) -> some View {
        let tabs = tabs()
        content
            .background { WindowCloseObserver(onClose: window.closeStage).accessibilityHidden(true) }
            .background { ViewAttachmentObserver(didDetach: { window.leaveStage(screen, of: sizeClass) }).frame(width: 0, height: 0) }
            .onAppear { window.putOnStage(tabs, by: screen) }
            .onChange(of: tabs) { _, tabs in window.putOnStage(tabs, by: screen) }
    }
}

/// Reports that the window holding it has closed, which SwiftUI does not: a
/// closed scene's views may never disappear.
private struct WindowCloseObserver: UIViewRepresentable {
    let onClose: () -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ anchor: Anchor, context: Context) { anchor.onClose = onClose }

    final class Anchor: UIView {
        var onClose: () -> Void = {}
        private weak var scene: UIWindowScene?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            NotificationCenter.default.addObserver(self, selector: #selector(sceneDidDisconnect),
                                                   name: UIScene.didDisconnectNotification, object: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        // The window may already be gone when the notification arrives.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let current = window?.windowScene { scene = current }
        }

        @objc private func sceneDidDisconnect(_ notification: Notification) {
            if let scene, notification.object as? UIScene === scene { onClose() }
        }
    }
}
#endif
