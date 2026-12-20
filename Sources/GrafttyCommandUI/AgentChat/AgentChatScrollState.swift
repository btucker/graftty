import CoreGraphics

/// Pure state machine governing sticky-bottom scrolling in Agent Chat.
///
/// Streaming content growth keeps the view pinned to the bottom, while both
/// interactive scroll gestures and macOS non-gesture scrolls (scrollbar drag,
/// Page Up, discrete mouse wheel) unpin immediately when moving upward.
struct AgentChatScrollState: Equatable {
    private(set) var isPinnedToBottom = true
    private(set) var isScrolledUp = false
    private(set) var isUserInteracting = false
    private(set) var lastDistanceFromBottom: CGFloat = 0
    private var lastContentHeight: CGFloat = 0
    private var lastContainerHeight: CGFloat = 0
    private var lastVisibleMaxY: CGFloat = 0
    private var hasObservedGeometry = false

    static let pinThreshold: CGFloat = 32
    static let unpinThreshold: CGFloat = 48
    static let jumpButtonThreshold: CGFloat = 140

    mutating func updateGeometry(
        contentHeight: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat,
        visibleMaxY: CGFloat,
        containerHeight: CGFloat
    ) {
        let scrollable = contentHeight + topInset + bottomInset > containerHeight + 1
        defer {
            lastContentHeight = contentHeight
            lastContainerHeight = containerHeight
            lastVisibleMaxY = visibleMaxY
            hasObservedGeometry = true
        }
        guard scrollable else {
            lastDistanceFromBottom = 0
            isPinnedToBottom = true
            isScrolledUp = false
            return
        }
        let remaining = max(0, contentHeight + bottomInset - visibleMaxY)
        lastDistanceFromBottom = remaining
        let movedUpWithoutGrowth = hasObservedGeometry
            && abs(contentHeight - lastContentHeight) <= 1
            && abs(containerHeight - lastContainerHeight) <= 1
            && visibleMaxY < lastVisibleMaxY - 4
        if remaining <= Self.pinThreshold {
            isPinnedToBottom = true
        } else if (isUserInteracting || movedUpWithoutGrowth), remaining > Self.unpinThreshold {
            isPinnedToBottom = false
        }
        isScrolledUp = !isPinnedToBottom && remaining > Self.jumpButtonThreshold
    }

    mutating func scrollPhaseChanged(interacting: Bool) {
        isUserInteracting = interacting
        if interacting, lastDistanceFromBottom > Self.unpinThreshold {
            isPinnedToBottom = false
            isScrolledUp = lastDistanceFromBottom > Self.jumpButtonThreshold
        } else if !interacting, lastDistanceFromBottom <= Self.pinThreshold {
            isPinnedToBottom = true
            isScrolledUp = false
        }
    }

    mutating func pinToBottom() {
        isPinnedToBottom = true
        isScrolledUp = false
    }
}
