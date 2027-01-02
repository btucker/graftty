#if canImport(UIKit)
import SwiftUI
import UIKit

extension UIWindow.Level {
    static let hostApproval = UIWindow.Level.normal + 1
    static let appLock = UIWindow.Level.alert + 1
}

/// Shows content in a window above the scene's own. A sheet or alert is
/// presented over the root view, where an overlay cannot cover it. Taking key
/// status also stops the keyboard from typing into what is covered.
struct CoveringWindow<Cover: View>: UIViewRepresentable {
    let isShown: Bool
    let level: UIWindow.Level
    @ViewBuilder let cover: () -> Cover

    func makeUIView(context: Context) -> Anchor { Anchor(level: level) }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.cover = isShown ? cover() : nil
        anchor.style = context.environment.colorScheme == .dark ? .dark : .light
        anchor.update()
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.cover = nil
        anchor.update()
    }

    /// Finds the window scene that this root belongs to.
    final class Anchor: UIView {
        var cover: Cover?
        var style = UIUserInterfaceStyle.unspecified
        private let level: UIWindow.Level
        private var coveringWindow: UIWindow?
        private weak var coveredKeyWindow: UIWindow?

        init(level: UIWindow.Level) {
            self.level = level
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            update()
        }

        func update() {
            guard let cover, let scene = window?.windowScene else {
                close()
                return
            }
            if let coveringWindow, coveringWindow.windowScene === scene {
                coveringWindow.overrideUserInterfaceStyle = style
                (coveringWindow.rootViewController as? UIHostingController<Cover>)?.rootView = cover
                return
            }
            close()
            let coveringWindow = makeWindow(in: scene, cover)
            self.coveringWindow = coveringWindow
            coveredKeyWindow = scene.keyWindow ?? window
            coveringWindow.makeKeyAndVisible()
        }

        private func close() {
            guard let coveringWindow else { return }
            self.coveringWindow = nil
            let wasKey = coveringWindow.isKeyWindow
            coveringWindow.isHidden = true
            if wasKey { returnKeyStatus() }
        }

        private func returnKeyStatus() {
            let covered = coveredKeyWindow.flatMap { $0.isHidden ? nil : $0 }
            (covered ?? window)?.makeKey()
        }

        private func makeWindow(in scene: UIWindowScene, _ cover: Cover) -> UIWindow {
            let host = UIHostingController(rootView: cover)
            host.view.backgroundColor = .clear
            host.view.accessibilityViewIsModal = true
            let coveringWindow = UIWindow(windowScene: scene)
            coveringWindow.windowLevel = level
            coveringWindow.overrideUserInterfaceStyle = style
            coveringWindow.rootViewController = host
            return coveringWindow
        }
    }
}
#endif
