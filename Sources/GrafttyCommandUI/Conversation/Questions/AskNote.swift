import GrafttyProtocol
import SwiftUI

/// The note's editor. It grows with its text, and never takes the focus by itself.
struct AskNote: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    let prompt: String
    let metrics: AskMetrics
    let theme: GhosttyThemeColors
    let palette: ConversationPalette
    var isFramed = true
    /// Return on the Mac. On iPhone, Return adds a line.
    let submit: () -> Void

    #if os(macOS)
    private static let editorInset: CGFloat = 5
    #else
    private static let editorInset: CGFloat = 0
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: metrics.noteRadius, style: .circular)
        AskFit(limit: metrics.noteMaxHeight) {
            // The editor scrolls and has no height of its own, so its text in a label gives the size.
            Text(text.isEmpty ? " " : text + (text.hasSuffix("\n") ? " " : ""))
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(metrics.noteInsets)
                .frame(minHeight: metrics.noteMinHeight)
                .hidden()
        }
        .overlay {
            AgentChatPasteTextView(text: $text, focus: $isFocused, foreground: palette.text, editorLabel: prompt, handleKey: handle)
                .environment(\.pasteComposerImages, nil)
                .padding(.top, metrics.noteInsets.top - verticalEditorInset)
                .padding(.bottom, 1)
                .padding(.leading, metrics.noteInsets.leading - Self.editorInset)
                .padding(.trailing, metrics.noteInsets.trailing - Self.editorInset)
        }
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text(prompt).font(.body).foregroundStyle(palette.quiet).padding(metrics.noteInsets)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .background(isFramed ? theme.background : .clear, in: shape)
        .overlay { if isFramed { shape.strokeBorder(isFocused ? palette.text : palette.dim, lineWidth: 1).allowsHitTesting(false) } }
        .background {
            #if os(iOS)
            // Only while the note has the focus, so that it can't send an answer for a message someone is writing elsewhere.
            Button("Send", action: submit).keyboardShortcut(.return, modifiers: .command).disabled(!isFocused).hidden()
            #endif
        }
        .accessibilityIdentifier("conversation.ask.note")
    }

    #if os(macOS)
    private var verticalEditorInset: CGFloat { 0 }
    #else
    /// UIKit's text view keeps this much space above its text.
    private var verticalEditorInset: CGFloat { 8 }
    #endif

    private func handle(_ key: KeyEquivalent, _ modifiers: EventModifiers) -> Bool {
        switch key {
        case .escape:
            isFocused = false
            return true
        #if os(macOS)
        case .return where modifiers.isEmpty:
            submit()
            return true
        #endif
        default: return false
        }
    }
}
