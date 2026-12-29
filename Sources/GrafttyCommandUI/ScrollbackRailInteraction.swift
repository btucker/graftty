import CoreGraphics
import SwiftUI

/// What the user is doing with an expanded scrollback map. Heights are in the card's coordinates.
enum ScrollbackRailInteraction: Equatable {
    case closed
    /// The cards stay up near this height until one is chosen or they are dismissed.
    case browsing(CGFloat)
    /// A finger or pointer is down on the map.
    case scrubbing(CGFloat)

    enum Event: Equatable {
        case tap(CGFloat)
        case hold(CGFloat)
        case drag(CGFloat)
        case release
        case dismiss
    }

    var focusY: CGFloat? {
        switch self {
        case .closed: nil
        case .browsing(let y), .scrubbing(let y): y
        }
    }

    /// Returns the height the page should scroll to. Only a drag scrolls to a height.
    mutating func handle(_ event: Event) -> CGFloat? {
        switch (self, event) {
        case (.closed, .tap(let y)), (.browsing, .tap(let y)):
            self = .browsing(y)
        case (.closed, .hold(let y)), (.browsing, .hold(let y)):
            self = .scrubbing(y)
        // A pointer resting on a closed map already shows its cards, so it can drag from there.
        case (_, .drag(let y)):
            self = .scrubbing(y)
            return y
        case (.scrubbing, .release), (_, .dismiss):
            self = .closed
        case (.closed, .release), (.browsing, .release), (.scrubbing, .tap), (.scrubbing, .hold):
            break
        }
        return nil
    }
}

private struct ScrollbackRailAcceptsTouchesKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    /// False while something in the same screen, such as the agents panel, covers the scrollback map.
    var scrollbackRailAcceptsTouches: Bool {
        get { self[ScrollbackRailAcceptsTouchesKey.self] }
        set { self[ScrollbackRailAcceptsTouchesKey.self] = newValue }
    }
}
