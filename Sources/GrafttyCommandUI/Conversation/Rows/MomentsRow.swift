import GrafttyProtocol
import SwiftUI

/// The key moments above the conversation. Choosing one takes the conversation there, and Now takes it back.
public struct MomentsRow: View {
    private let model: ConversationModel
    private let place: ConversationPlace
    private let palette: ConversationPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(macOS)
    private let metrics = ConversationMetrics.mac
    #else
    private let metrics = ConversationMetrics.phone
    #endif

    public init(model: ConversationModel, place: ConversationPlace, theme: GhosttyThemeColors) {
        self.model = model
        self.place = place
        palette = .init(theme: theme)
    }

    static func isShown(_ moments: [ConversationMoment]) -> Bool { moments.count > 1 }

    public var body: some View {
        let moments = model.view.moments, isShown = Self.isShown(moments)
        VStack(spacing: 0) {
            if isShown {
                row(moments).transition(.offset(y: -ConversationMetrics.momentsRise).combined(with: .opacity))
            }
        }
        .animation(ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion), value: isShown)
    }

    private func row(_ moments: [ConversationMoment]) -> some View {
        HStack(spacing: ConversationMetrics.momentGap) {
            arrow("chevron.left", "Earlier moment", -1, moments, isEnabled: place.momentID != moments.first?.id)
            track(moments)
            arrow("chevron.right", "Later moment", 1, moments, isEnabled: place.momentID != nil)
        }
        .padding(.horizontal, ConversationMetrics.blockSpacing)
        .padding(.vertical, ConversationMetrics.spaceAfterName)
        .overlay(alignment: .bottom) { palette.hairline.frame(height: ConversationMetrics.hairline) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Key moments")
        #if os(macOS)
        .onMoveCommand { direction in
            switch direction {
            case .left: place.step(-1, in: moments)
            case .right: place.step(1, in: moments)
            default: break
            }
        }
        #endif
    }

    private func track(_ moments: [ConversationMoment]) -> some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                LazyHStack(spacing: ConversationMetrics.momentGap) {
                    ForEach(moments) { moment in
                        point(when: moment.at?.formatted(date: .omitted, time: .shortened), title: moment.title, isCurrent: place.momentID == moment.id) { place.go(to: moment) }
                            .id(moment.id)
                    }
                    point(when: "Now", title: now.title, isCurrent: place.momentID == nil, needsYou: now.needsYou, action: place.goToNow).id(Self.now)
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { scroll.scrollTo(place.momentID ?? Self.now) }
            .onChange(of: place.momentID) { _, id in show(id, scroll) }
            .onChange(of: moments.count) { show(place.momentID, scroll) }
        }
    }

    private static let now = "now"

    private func show(_ id: String?, _ scroll: ScrollViewProxy) {
        withAnimation(ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion)) { scroll.scrollTo(id ?? Self.now) }
    }

    private var now: (title: String, needsYou: Bool) {
        switch model.view.requests.last?.state {
        case .needsYou: ("Needs you", true)
        case .working: ("Working", false)
        case .waitingToStart: ("Waiting to start", false)
        case .replied: ("Answered, still running tasks", false)
        case .stopped: ("Stopped", false)
        case .failed: ("Failed", false)
        case .done, .unknown, nil: ("Latest", false)
        }
    }

    private func arrow(_ symbol: String, _ label: String, _ direction: Int, _ moments: [ConversationMoment], isEnabled: Bool) -> some View {
        Button { place.step(direction, in: moments) } label: {
            Image(systemName: symbol).frame(width: ConversationMetrics.momentArrow.width, height: ConversationMetrics.momentArrow.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? palette.text : palette.dim)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
    }

    private func point(when: String?, title: String, isCurrent: Bool, needsYou: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Text(when ?? " ").conversationText(metrics.small).foregroundStyle(needsYou ? palette.needsYou : palette.quiet).lineLimit(1)
                Text(title).conversationText(metrics.small, weight: isCurrent ? ConversationMetrics.strong : .regular).foregroundStyle(palette.text)
                    .lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
            }
            .leading()
            .padding(ConversationMetrics.momentPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(MomentStyle(palette: palette, isCurrent: isCurrent))
        .containerRelativeFrame(.horizontal) { width, _ in ConversationMetrics.momentWidth(in: width) }
        .help(title)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

private struct MomentStyle: ButtonStyle {
    let palette: ConversationPalette
    let isCurrent: Bool
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(isCurrent ? palette.sunk : isHovered || configuration.isPressed ? palette.raised : .clear,
                        in: RoundedRectangle(cornerRadius: ConversationMetrics.momentRadius))
            .onHover { isHovered = $0 }
    }
}

extension ConversationMetrics {
    /// How far below the top edge a moment's row arrives.
    static let roomAboveMoment: CGFloat = 80
    static let momentsRise: CGFloat = 16
    static let momentGap: CGFloat = 4
    static let momentRadius: CGFloat = 8
    static let momentArrow = CGSize(width: 28, height: 44)
    static let momentPadding = EdgeInsets(top: 6, leading: 10, bottom: 7, trailing: 8)
    static let markMargin: CGFloat = 6
    static let markRadius: CGFloat = 3
    static let markOutline: CGFloat = 3

    /// A whole number of moments fits.
    static func momentWidth(in width: CGFloat) -> CGFloat {
        let count = max(1, ((width + momentGap) / (168 + momentGap)).rounded(.down))
        return max(0, min(260, (width + momentGap) / count - momentGap))
    }
}
