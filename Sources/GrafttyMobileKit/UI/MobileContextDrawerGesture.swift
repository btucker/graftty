import CoreGraphics

/// Gesture policy kept separate from the terminal's own selection and scrolling.
/// Horizontal values are measured inward, away from the panel's screen edge.
enum MobileContextDrawerGesture {
    /// How far from the panel's edge a swipe that opens it can start.
    static let edgeWidth: CGFloat = 24
    /// Beside the open panel, for tapping it away.
    static let minimumPageWidth: CGFloat = 64
    /// A release at least this fast, in points per second, settles in its own direction.
    static let flickSpeed: CGFloat = 300

    static func panelWidth(in screenWidth: CGFloat) -> CGFloat { min(420, max(0, screenWidth - minimumPageWidth)) }

    static func canStart(isOpen: Bool, distanceFromEdge: CGFloat) -> Bool {
        isOpen || (0...edgeWidth).contains(distanceFromEdge)
    }

    /// Whether a touch that has begun to move is dragging the panel rather than scrolling.
    static func shouldBegin(isOpen: Bool, inward: CGFloat, vertical: CGFloat) -> Bool {
        isOpen ? -inward > abs(vertical) : inward > abs(vertical) * 1.5
    }
}

/// The agents panel's position over the page.
enum MobileContextDrawerState: Equatable {
    case closed
    /// Following a finger, with this much of the panel showing.
    case dragging(shown: CGFloat, wasOpen: Bool)
    case open

    var isPresented: Bool { self != .closed }

    /// The user is in the panel. A drag counts as what it began from until it settles.
    var isVisit: Bool {
        switch self {
        case .closed: false
        case .dragging(_, let wasOpen): wasOpen
        case .open: true
        }
    }

    mutating func beginDrag(width: CGFloat) {
        switch self {
        case .closed: self = .dragging(shown: 0, wasOpen: false)
        case .open: self = .dragging(shown: width, wasOpen: true)
        case .dragging: break
        }
    }

    /// `inward` is the finger's whole movement since the drag began.
    mutating func drag(inward: CGFloat, width: CGFloat) {
        guard case .dragging(_, let wasOpen) = self else { return }
        self = .dragging(shown: min(width, max(0, (wasOpen ? width : 0) + inward)), wasOpen: wasOpen)
    }

    mutating func endDrag(inwardSpeed: CGFloat, width: CGFloat) {
        guard case .dragging(let shown, _) = self else { return }
        let opens = abs(inwardSpeed) >= MobileContextDrawerGesture.flickSpeed ? inwardSpeed > 0 : shown >= width / 2
        self = opens ? .open : .closed
    }

    mutating func cancelDrag() {
        guard case .dragging(_, let wasOpen) = self else { return }
        self = wasOpen ? .open : .closed
    }
}
