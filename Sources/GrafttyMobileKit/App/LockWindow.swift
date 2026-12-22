#if canImport(UIKit)
import SwiftUI
import UIKit

/// Shows the lock in a window above the scene's own. A sheet or alert is
/// presented over the root view, where an overlay cannot cover it. Taking key
/// status also stops the keyboard from typing into what is covered.
struct LockWindow<Cover: View>: UIViewRepresentable {
    let isLocked: Bool
    @ViewBuilder let cover: () -> Cover

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.cover = isLocked ? cover() : nil
        anchor.update()
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.cover = nil
        anchor.update()
    }

    /// Finds the window scene that this root belongs to.
    final class Anchor: UIView {
        var cover: Cover?
        private var lockWindow: UIWindow?
        private weak var coveredKeyWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            update()
        }

        func update() {
            guard let cover, let scene = window?.windowScene else {
                guard let lockWindow, !lockWindow.isHidden else { return }
                let wasKey = lockWindow.isKeyWindow
                lockWindow.isHidden = true
                if wasKey { coveredKeyWindow?.makeKey() }
                return
            }
            let lockWindow = lockWindow.flatMap { $0.windowScene === scene ? $0 : nil } ?? makeWindow(in: scene, cover)
            self.lockWindow = lockWindow
            (lockWindow.rootViewController as? UIHostingController<Cover>)?.rootView = cover
            guard lockWindow.isHidden else { return }
            coveredKeyWindow = scene.keyWindow ?? window
            lockWindow.makeKeyAndVisible()
        }

        private func makeWindow(in scene: UIWindowScene, _ cover: Cover) -> UIWindow {
            let host = UIHostingController(rootView: cover)
            host.view.backgroundColor = .clear
            host.view.accessibilityViewIsModal = true
            let lockWindow = UIWindow(windowScene: scene)
            lockWindow.windowLevel = .alert + 1
            lockWindow.rootViewController = host
            return lockWindow
        }
    }
}
#endif
