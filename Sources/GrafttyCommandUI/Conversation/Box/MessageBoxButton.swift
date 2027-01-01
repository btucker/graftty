import GrafttyProtocol
import SwiftUI

enum MessageBoxButtons: Equatable {
    case send(enabled: Bool), stop, sendAndStop, stopping, forceStop, take

    static let forceStopDelay: TimeInterval = 5

    static func buttons(draft: ConversationDraft, working: Bool, stopRequestedAt: Date?, now: Date,
                        suggestion: ConversationSettings.Suggestion?) -> MessageBoxButtons {
        guard working else { return draft.isEmpty && suggestion != nil ? .take : .send(enabled: draft.hasContent) }
        if let stopRequestedAt { return now.timeIntervalSince(stopRequestedAt) >= forceStopDelay ? .forceStop : .stopping }
        return draft.hasContent ? .sendAndStop : .stop
    }
}

extension ConversationDraft {
    var hasContent: Bool { !files.isEmpty || !images.isEmpty || !text.allSatisfy(\.isWhitespace) }

    /// This one, and then what was written later.
    func followed(by later: Self) -> Self {
        .init(text: [text, later.text].filter { !$0.isEmpty }.joined(separator: "\n"), files: files + later.files, images: images + later.images)
    }

    /// What `followed(by:)` put after `beginning`. Nil when this does not begin with it.
    func rest(after beginning: Self) -> Self? {
        guard text.hasPrefix(beginning.text), files.starts(with: beginning.files), images.starts(with: beginning.images) else { return nil }
        var rest = text.dropFirst(beginning.text.count)
        if !beginning.text.isEmpty, !rest.isEmpty, rest.removeFirst() != "\n" { return nil }
        return .init(text: String(rest), files: Array(files.dropFirst(beginning.files.count)), images: Array(images.dropFirst(beginning.images.count)))
    }
}

/// What a key does in the message box. Nil leaves it to the text.
enum MessageBoxKey: Equatable {
    case send, take, next, previous, pick, closeMenu, leave

    init?(_ key: KeyEquivalent, _ modifiers: EventModifiers, isPhone: Bool, hasMenu: Bool, hasSuggestion: Bool) {
        guard modifiers.isEmpty else { return nil }
        switch key {
        case .return where hasMenu: self = .pick
        case .return where !isPhone: self = .send
        case .downArrow where hasMenu: self = .next
        case .upArrow where hasMenu: self = .previous
        case .tab where hasSuggestion, .rightArrow where hasSuggestion: self = .take
        case .escape: self = hasMenu ? .closeMenu : .leave
        default: return nil
        }
    }
}

/// One of the round buttons at the end of the box.
struct MessageBoxRoundButton: View {
    enum Look { case send, stop, stopping, add(isOpen: Bool) }

    let look: Look
    let label: String
    let style: MessageBoxStyle
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            icon.foregroundStyle(ink)
                .frame(width: style.circle, height: style.circle)
                .background(style.palette.text.opacity(isLitStop ? 0.1 : 0), in: Circle())
                .background(fill, in: Circle())
                .frame(width: style.target, height: style.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(MessageBoxPressStyle(style: style))
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: ConversationMotion.arrow), value: isHovered)
        .accessibilityLabel(label)
        .help(label)
    }

    @ViewBuilder private var icon: some View {
        switch look {
        case .send: Image(systemName: "arrow.up").font(.system(size: style.arrow, weight: .semibold))
        case .stop, .stopping: RoundedRectangle(cornerRadius: style.stopRadius, style: .circular).frame(width: style.stopSquare, height: style.stopSquare)
        case .add: Image(systemName: "plus").font(.system(size: style.arrow, weight: .regular))
        }
    }

    private var isLitStop: Bool { if case .stop = look { isHovered } else { false } }

    private var ink: Color {
        switch look {
        case .send: isEnabled ? style.palette.sunk : style.isPhone ? style.palette.quiet : style.palette.dim
        case .stop: style.palette.text
        case .stopping: style.palette.dim
        case .add(let isOpen): isOpen || isHovered ? style.palette.text : style.palette.quiet
        }
    }

    private var fill: Color {
        switch look {
        case .send: isEnabled ? style.palette.yours : style.isPhone ? style.palette.selected : .clear
        case .stop: style.palette.selected
        case .stopping: .clear
        case .add(let isOpen): isOpen || isHovered && !style.isPhone ? style.palette.selected : .clear
        }
    }
}
