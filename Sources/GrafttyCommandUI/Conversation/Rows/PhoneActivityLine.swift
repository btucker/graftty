import GrafttyProtocol
import SwiftUI

/// The working line on iPhone.
struct PhoneActivityLine: View {
    let group: ConversationStepGroup
    let since: Date?
    let context: ConversationRowContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: ConversationMetrics.activitySpacing) {
            WorkingDots(context: context, reduceMotion: reduceMotion)
            VStack(alignment: .leading, spacing: 0) {
                Text(ConversationActivity.text(group)).conversationText(context.metrics.body).foregroundStyle(context.palette.text)
                    .lineLimit(2).multilineTextAlignment(.leading)
                if let since {
                    TimelineView(.periodic(from: since, by: 1)) { time in
                        Text(ConversationActivity.clock(time.date.timeIntervalSince(since))).monospacedDigit()
                    }
                    .conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(minHeight: ConversationMetrics.activityHeight)
        .leading()
        .contentShape(Rectangle())
    }
}

struct WorkingDots: View {
    let context: ConversationRowContext
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: ConversationMetrics.dotSpacing) {
            ForEach(0 ..< 3, id: \.self) { index in
                let dot = Circle().fill(context.palette.quiet).frame(width: ConversationMetrics.dotSize, height: ConversationMetrics.dotSize)
                if reduceMotion {
                    dot
                } else {
                    dot.keyframeAnimator(initialValue: 0.0, repeating: true) { dot, height in
                        dot.opacity(ConversationMotion.dimDot + (1 - ConversationMotion.dimDot) * height).offset(y: -ConversationMetrics.dotRise * height)
                    } keyframes: { _ in
                        let wait = Double(index) * ConversationMotion.dotDelay
                        LinearKeyframe(0, duration: wait)
                        CubicKeyframe(1, duration: ConversationMotion.dotUp)
                        CubicKeyframe(0, duration: ConversationMotion.dotDown)
                        LinearKeyframe(0, duration: ConversationMotion.dotRound - wait - ConversationMotion.dotUp - ConversationMotion.dotDown)
                    }
                }
            }
        }
        .padding(ConversationMetrics.dotsPadding)
        .background(context.palette.raised, in: RoundedRectangle(cornerRadius: ConversationMetrics.dotsRadius))
        .accessibilityHidden(true)
    }
}

extension ConversationMetrics {
    static let activitySpacing: CGFloat = 10
    static let activityHeight: CGFloat = 44
    static let dotSize: CGFloat = 8
    static let dotSpacing: CGFloat = 4
    static let dotRise: CGFloat = 2
    static let dotsPadding = EdgeInsets(top: 12, leading: 11, bottom: 12, trailing: 11)
    static let dotsRadius: CGFloat = 17
}

extension ConversationMotion {
    static let dotRound = 1.35
    static let dotUp = 0.378
    static let dotDown = 0.432
    static let dotDelay = 0.18
    static let dimDot = 0.55
}
