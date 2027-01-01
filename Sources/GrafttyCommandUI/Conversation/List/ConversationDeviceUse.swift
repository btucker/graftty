import SwiftUI

/// Whether someone can have seen what the list shows: it is visible, and the device was used in the last minute.
@MainActor enum ConversationDeviceUse {
    private static let recent: TimeInterval = 60

    #if os(macOS)
    static func isUsed(_ view: NSView) -> Bool {
        guard view.window?.occlusionState.contains(.visible) == true, let any = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) < recent
    }
    #else
    static func isUsed(_ view: UIView) -> Bool {
        view.window?.windowScene?.activationState == .foregroundActive && Date.now.timeIntervalSince(lastUsed) < recent
    }

    private static var lastUsed = Date.distantPast
    private static let observers = [UIScene.didActivateNotification, UITextField.textDidChangeNotification, UITextView.textDidChangeNotification].map {
        NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { _ in MainActor.assumeIsolated { lastUsed = .now } }
    }

    /// UIKit does not say when the screen was last touched.
    static func watch(_ window: UIWindow) {
        _ = observers
        lastUsed = .now
        guard window.gestureRecognizers?.contains(where: { $0 is TouchWatcher }) != true else { return }
        window.addGestureRecognizer(TouchWatcher())
    }

    private final class TouchWatcher: UIGestureRecognizer {
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            ConversationDeviceUse.lastUsed = .now
            state = .failed
        }
    }
    #endif
}
