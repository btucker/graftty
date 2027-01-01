import GrafttyProtocol
import SwiftUI

/// Places the parts of the conversation. The width decides the arrangement, and not the device.
public struct ConversationScreen: View {
    @Bindable private var model: ConversationModel
    private let slots: ConversationSlots
    private let theme: GhosttyThemeColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: ConversationModel, slots: ConversationSlots, theme: GhosttyThemeColors) {
        self.model = model
        self.slots = slots
        self.theme = theme
    }

    public var body: some View {
        GeometryReader { geometry in
            let hasRoom = ConversationMetrics.arrangement(width: geometry.size.width) == .sideBySide
            HStack(spacing: 0) {
                conversation
                    .frame(width: hasRoom && model.panel != nil ? ConversationMetrics.conversationWidth(window: geometry.size.width) : nil)
                if hasRoom, model.panel != nil {
                    slots.panel(model).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .sheet(isPresented: Binding(get: { !hasRoom && model.panel != nil }, set: { if !$0 { model.panel = nil } })) {
                slots.panel(model)
            }
        }
        .background(theme.background)
        .animation(ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion), value: model.panel)
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            slots.moments(model)
            slots.list(model).frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.openAsk != nil { slots.question(model) }
            if model.openAsk == nil || model.isQuestionFolded { slots.box(model) }
        }
    }
}
