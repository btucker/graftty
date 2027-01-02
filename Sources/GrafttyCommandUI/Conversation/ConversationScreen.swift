import GrafttyProtocol
import SwiftUI

/// Places the parts of the conversation. The width decides the arrangement, and not the device.
public struct ConversationScreen: View {
    @Bindable private var model: ConversationModel
    private let slots: ConversationSlots
    private let theme: GhosttyThemeColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationPanelMovement) private var panelMovement
    @Environment(\.askHost) private var askHost
    @Environment(\.conversationWindowWidth) private var windowWidth
    @State private var readBack = ConversationReadBack()
    @State private var coveredHeight: CGFloat = 0

    public init(model: ConversationModel, slots: ConversationSlots, theme: GhosttyThemeColors) {
        self.model = model
        self.slots = slots
        self.theme = theme
    }

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size, arrangement = ConversationMetrics.arrangement(width: size.width)
            let hasRoom = arrangement == .sideBySide
            let hasSheet = !hasRoom && model.openAsk != nil && !askHost.folds(model)
            let isBeside = hasRoom && model.panel != nil
            let besideWidth = ConversationMetrics.conversationWidth(screen: size.width, window: windowWidth)
            VStack(spacing: 0) {
                slots.moments(model)
                ZStack(alignment: .topLeading) {
                    conversation(height: size.height, hasSheet: hasSheet).frame(width: isBeside ? besideWidth : size.width)
                    if hasRoom {
                        ZStack {
                            if isBeside {
                                slots.panel(model)
                                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(x: PanelMetrics.entrance)), removal: .identity))
                            }
                        }
                        .frame(width: size.width - besideWidth)
                        .frame(maxHeight: .infinity)
                        .padding(.leading, besideWidth)
                        .animation(movement, value: isBeside)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    if !hasRoom, model.panel != nil, !(hasSheet && isShownByQuestion) {
                        PanelSheet(limit: size.height - PanelMetrics.sheetTop, theme: theme, close: { model.panel = nil }) { slots.panel(model) }
                            .transition(.move(edge: .bottom))
                    }
                }
                .animation(movement, value: model.panel != nil)
            }
            .clipShape(ScreenArea(safeBottom: geometry.safeAreaInsets.bottom))
            .environment(\.conversationArrangement, arrangement)
        }
        .background(theme.background)
        #if os(macOS)
        .onExitCommand(perform: model.panel == nil ? nil : { model.panel = nil })
        #endif
    }

    private var movement: Animation? { reduceMotion ? nil : panelMovement }

    /// The question's own sheet holds its plan and its picture.
    private var isShownByQuestion: Bool { model.openAsk.map { [.plan($0.id), .ask($0.id)].contains(model.panel) } ?? false }

    private func conversation(height: CGFloat, hasSheet: Bool) -> some View {
        // One layout that changes keeps the question's state while it folds.
        let layout = hasSheet ? AnyLayout(ZStackLayout(alignment: .bottom)) : AnyLayout(VStackLayout(spacing: 0))
        return VStack(spacing: 0) {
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

/// The sheets color the safe area below the screen too.
private struct ScreenArea: Shape {
    let safeBottom: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + safeBottom))
    }
}

private struct ConversationWindowWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// Tests replace this to hold the panel where it starts.
    @Entry var conversationPanelMovement = ConversationMotion.animation(ConversationMotion.move, reduceMotion: false)
}

public extension EnvironmentValues {
    /// The width of the whole window with its sidebar. Without it, the conversation's share counts from its own width.
    var conversationWindowWidth: CGFloat? {
        get { self[ConversationWindowWidthKey.self] }
        set { self[ConversationWindowWidthKey.self] = newValue }
    }
}
