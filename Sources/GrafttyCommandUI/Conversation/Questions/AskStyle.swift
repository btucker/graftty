import GrafttyProtocol
import SwiftUI

/// What every part of a question draws with.
struct AskStyle {
    let metrics: AskMetrics
    let theme: GhosttyThemeColors
    let palette: ConversationPalette

    init(metrics: AskMetrics, theme: GhosttyThemeColors) {
        self.metrics = metrics
        self.theme = theme
        palette = ConversationPalette(theme: theme)
    }
}

struct AskPressStyle: ButtonStyle {
    private static let pressed = 0.6

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? Self.pressed : 1)
    }
}

struct AskButton: View {
    enum Look { case main, outlined, quiet }

    let title: String
    let look: Look
    let style: AskStyle
    var isWide = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        let shared = style.metrics.shared, shape = RoundedRectangle(cornerRadius: isWide ? shared.mainButtonTarget / 2 : shared.mainButtonRadius, style: .circular)
        Button(action: action) {
            Text(title)
                .askText(look == .quiet ? shared.small : shared.body, look == .quiet ? .regular : ConversationMetrics.strong)
                .multilineTextAlignment(.center)
                .foregroundStyle(ink)
                .padding(.horizontal, look == .quiet ? style.metrics.textInset : style.metrics.buttonInset + (look == .outlined ? shared.questionOutline : 0))
                .frame(maxWidth: isWide ? .infinity : nil, minHeight: isWide ? shared.mainButtonTarget : shared.mainButtonHeight)
                .background(fill, in: shape)
                .overlay { if look == .outlined { shape.strokeBorder(style.palette.yours, lineWidth: shared.questionOutline) } }
                .contentShape(shape)
        }
        .buttonStyle(AskPressStyle())
        .onHover { isHovered = $0 }
    }

    private var ink: Color {
        switch look {
        case .main: isEnabled ? style.palette.sunk : style.palette.text
        case .outlined: style.palette.text
        case .quiet: isHovered ? style.palette.text : style.palette.quiet
        }
    }

    private var fill: Color {
        switch look {
        case .main: isEnabled ? style.palette.yours : style.palette.selected
        case .outlined: isHovered ? style.palette.selected : .clear
        case .quiet: .clear
        }
    }
}
