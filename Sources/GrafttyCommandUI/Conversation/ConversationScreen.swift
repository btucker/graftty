import GrafttyProtocol
import SwiftUI

/// Places the parts of the conversation. The width decides the arrangement, and not the device.
public struct ConversationScreen: View {
    @Bindable private var model: ConversationModel
    private let slots: ConversationSlots
    private let theme: GhosttyThemeColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.askHost) private var askHost
    @State private var readBack = ConversationReadBack()
    @State private var coveredHeight: CGFloat = 0

    public init(model: ConversationModel, slots: ConversationSlots, theme: GhosttyThemeColors) {
        self.model = model
        self.slots = slots
        self.theme = theme
    }

    public var body: some View {
        GeometryReader { geometry in
            let arrangement = ConversationMetrics.arrangement(width: geometry.size.width)
            let hasRoom = arrangement == .sideBySide
            let hasSheet = !hasRoom && model.openAsk != nil && !askHost.folds(model)
            HStack(spacing: 0) {
                conversation(height: geometry.size.height, hasSheet: hasSheet)
                    .frame(width: hasRoom && model.panel != nil ? ConversationMetrics.conversationWidth(window: geometry.size.width) : nil)
                if hasRoom, model.panel != nil {
                    slots.panel(model).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .environment(\.conversationArrangement, arrangement)
            .sheet(isPresented: Binding(get: { !hasRoom && model.panel != nil && !(hasSheet && isPlanOfOpenAsk) }, set: { if !$0 { model.panel = nil } })) {
                slots.panel(model)
            }
        }
        .background(theme.background)
        .animation(ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion), value: model.panel)
    }

    /// The question's sheet shows this plan itself.
    private var isPlanOfOpenAsk: Bool { model.openAsk.map { model.panel == .plan($0.id) } ?? false }

    private func conversation(height: CGFloat, hasSheet: Bool) -> some View {
        // One layout that changes keeps the question's state while it folds.
        let layout = hasSheet ? AnyLayout(ZStackLayout(alignment: .bottom)) : AnyLayout(VStackLayout(spacing: 0))
        return VStack(spacing: 0) {
            slots.moments(model)
            layout {
                slots.list(model).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.conversationBottomInset, hasSheet ? coveredHeight : 0)
                if model.openAsk != nil {
                    AskFit(limit: height * (1 - ConversationMetrics.minimumConversationHeightFraction), fills: hasSheet) { slots.question(model) }
                        .onPreferenceChange(ConversationCoveredHeightKey.self) { [$coveredHeight] in $coveredHeight.wrappedValue = $0 }
                        .layoutPriority(1)
                }
            }
            if model.openAsk == nil { AskOffer(model: model, theme: theme) }
            if model.openAsk == nil || askHost.folds(model) { slots.box(model) }
        }
        .environment(readBack)
    }
}
