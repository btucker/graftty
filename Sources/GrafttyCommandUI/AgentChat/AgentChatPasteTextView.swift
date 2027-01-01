import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Lets both the editing menu and Command-V paste images and files into this draft.
struct AgentChatPasteTextView {
    @Binding var text: String
    var focus: Binding<Bool>
    var foreground: Color
    var editorLabel: String
    /// The Mac's system body text is smaller than the new Chat's. iPhone keeps the system's.
    var textSize: ConversationMetrics.TextSize?
    var handleKey: (KeyEquivalent, EventModifiers) -> Bool
    @Environment(\.pasteComposerImages) private var pasteImages

    init(text: Binding<String>, focus: Binding<Bool>, foreground: Color, editorLabel: String = "Message",
         textSize: ConversationMetrics.TextSize? = nil,
         handleKey: @escaping (KeyEquivalent, EventModifiers) -> Bool) {
        _text = text
        self.focus = focus
        self.foreground = foreground
        self.editorLabel = editorLabel
        self.textSize = textSize
        self.handleKey = handleKey
    }
}

#if os(iOS)
extension AgentChatPasteTextView: UIViewRepresentable {
    final class Editor: UITextView {
        var pasteImages: (([NSItemProvider]) -> Void)?
        var wantsFocus = false
        var handleKey: ((KeyEquivalent, EventModifiers) -> Bool)?

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if markedTextRange == nil, presses.count == 1, let key = presses.first?.key {
                let equivalent: KeyEquivalent?
                switch key.keyCode {
                case .keyboardReturnOrEnter, .keypadEnter: equivalent = .return
                case .keyboardUpArrow: equivalent = .upArrow
                case .keyboardDownArrow: equivalent = .downArrow
                case .keyboardEscape: equivalent = .escape
                default: equivalent = nil
                }
                var modifiers: EventModifiers = []
                if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
                if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
                if !key.modifierFlags.contains(.command), !key.modifierFlags.contains(.control),
                   let equivalent, handleKey?(equivalent, modifiers) == true { return }
            }
            super.pressesBegan(presses, with: event)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, wantsFocus { becomeFirstResponder() }
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), pasteImages != nil {
                let board = UIPasteboard.general
                if board.hasImages || board.types.contains(where: { identifier in
                    guard let type = UTType(identifier) else { return false }
                    return type == .fileURL || type.isChatDocument
                }) { return true }
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            if let pasteImages {
                let board = UIPasteboard.general
                var items = board.itemProviders.filter { provider in
                    provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) || provider.composerDocumentType != nil
                }
                // Some Files copies expose only a file URL, and some clipboard
                // images are available through UIImage but not item providers.
                if items.isEmpty, board.contains(pasteboardTypes: [UTType.fileURL.identifier]) {
                    items = board.items.compactMap { item in
                        let value = item[UTType.fileURL.identifier]
                        let url: URL?
                        switch value {
                        case let data as Data: url = URL(dataRepresentation: data, relativeTo: nil)
                        case let string as String: url = URL(string: string)
                        default: url = value as? URL
                        }
                        guard let url, url.isFileURL, let provider = NSItemProvider(contentsOf: url) else { return nil }
                        provider.suggestedName = url.lastPathComponent
                        return provider
                    }
                }
                if items.isEmpty, board.hasImages, let image = board.image {
                    items = [NSItemProvider(object: image)]
                }
                if !items.isEmpty {
                    pasteImages(items)
                    return
                }
            }
            super.paste(sender)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: AgentChatPasteTextView
        init(_ parent: AgentChatPasteTextView) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) { parent.text = textView.text }
        func textViewDidBeginEditing(_ textView: UITextView) { parent.focus.wrappedValue = true }
        func textViewDidEndEditing(_ textView: UITextView) { parent.focus.wrappedValue = false }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Editor {
        let view = Editor()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.accessibilityLabel = editorLabel
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: Editor, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
        view.textColor = UIColor(foreground)
        view.handleKey = handleKey
        view.pasteImages = pasteImages
        view.wantsFocus = focus.wrappedValue
        if view.window != nil, view.isFirstResponder != view.wantsFocus {
            if view.wantsFocus { view.becomeFirstResponder() } else { view.resignFirstResponder() }
        }
    }
}
#endif

#if os(macOS)
public struct WorktreePromptTextView: View {
    @Binding private var text: String
    private let focus: Binding<Bool>

    public init(text: Binding<String>, focus: Binding<Bool>) {
        _text = text
        self.focus = focus
    }

    public var body: some View {
        AgentChatPasteTextView(text: $text, focus: focus, foreground: Color(nsColor: .textColor),
                               editorLabel: "What do you want to do?") { _, _ in false }
    }
}

extension AgentChatPasteTextView: NSViewRepresentable {
    final class Editor: NSTextView {
        var pasteImages: (([NSItemProvider]) -> Void)?
        var handleKey: ((KeyEquivalent, EventModifiers) -> Bool)?
        var wantsFocus = false

        // The sheet's Return shortcut changes as soon as focus moves,
        // even before NSTextView sends its first editing notification.
        var focus: Binding<Bool>?

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            if focus?.wrappedValue == false { focus?.wrappedValue = true }
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            if focus?.wrappedValue == true { focus?.wrappedValue = false }
            return true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if wantsFocus { window?.makeFirstResponder(self) }
        }

        override func keyDown(with event: NSEvent) {
            let key: KeyEquivalent?
            switch event.keyCode {
            case 36, 76: key = .return
            case 125: key = .downArrow
            case 126: key = .upArrow
            case 53: key = .escape
            case 48: key = .tab
            case 124: key = .rightArrow
            default: key = nil
            }
            var modifiers: EventModifiers = []
            if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
            if !hasMarkedText(), event.modifierFlags.intersection([.command, .control]).isEmpty,
               let key, handleKey?(key, modifiers) == true { return }
            super.keyDown(with: event)
        }

        private static let attachmentTypes: [NSPasteboard.PasteboardType] = [.fileURL, .pdf] +
            NSImage.imageTypes.compactMap { identifier in
                UTType(identifier)?.conforms(to: .image) == true ? .init(identifier) : nil
            }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            super.readablePasteboardTypes + Self.attachmentTypes + [.URL, .rtf]
        }

        override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
            super.acceptableDragTypes + Self.attachmentTypes
        }

        override func updateDragTypeRegistration() {
            super.updateDragTypeRegistration()
            if isEditable { registerForDraggedTypes(acceptableDragTypes) }
        }

        // AppKit negotiates one type for a drop. Read the whole batch so a
        // Finder selection or a mixed paste keeps every attachment.
        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard isEditable else { return false }
            guard let pasteImages else { return super.readSelection(from: pasteboard, type: type) }
            var strings: [String] = []
            let providers = (pasteboard.pasteboardItems ?? []).compactMap { item -> NSItemProvider? in
                if let path = item.string(forType: .fileURL), let url = URL(string: path), url.isFileURL,
                   let provider = NSItemProvider(contentsOf: url) {
                    provider.suggestedName = url.lastPathComponent
                    return provider
                }
                let types = item.types.contains(.pdf) ? [.pdf] : item.types
                for type in types where type == .pdf || UTType(type.rawValue)?.conforms(to: .image) == true {
                    if let data = item.data(forType: type) {
                        return NSItemProvider(item: data as NSData, typeIdentifier: type.rawValue)
                    }
                }
                // Only separate text items belong in the prompt. A file or
                // image may advertise a text label for the same item.
                if let text = item.string(forType: .string) {
                    strings.append(text)
                } else if let link = item.string(forType: .URL), URL(string: link)?.isFileURL == false {
                    strings.append(link)
                } else if let data = item.data(forType: .rtf),
                          let text = NSAttributedString(rtf: data, documentAttributes: nil) {
                    strings.append(text.string)
                }
                return nil
            }
            if providers.isEmpty, pasteboard.availableType(from: [.string]) != nil || strings.isEmpty {
                return super.readSelection(from: pasteboard, type: type)
            }
            if !strings.isEmpty { insertText(strings.joined(separator: "\n"), replacementRange: selectedRange()) }
            if !providers.isEmpty { pasteImages(providers) }
            return true
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentChatPasteTextView
        init(_ parent: AgentChatPasteTextView) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? Editor { parent.text = view.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = Editor.scrollableTextView()
        guard let view = scroll.documentView as? Editor else { return scroll }
        scroll.drawsBackground = false
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.font = .preferredFont(forTextStyle: .body)
        if let textSize {
            let font = NSFont.systemFont(ofSize: textSize.size), paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = max(0, textSize.line - NSLayoutManager().defaultLineHeight(for: font))
            view.font = font
            view.defaultParagraphStyle = paragraph
            view.typingAttributes[.paragraphStyle] = paragraph
            // A scroller of the wide kind would make the text narrower than the copy that sets the height.
            scroll.autohidesScrollers = true
        }
        view.delegate = context.coordinator
        view.setAccessibilityLabel(editorLabel)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? Editor else { return }
        context.coordinator.parent = self
        if view.string != text { view.string = text }
        view.textColor = NSColor(foreground)
        view.insertionPointColor = NSColor(foreground)
        // Reflect user-driven focus changes only. SwiftUI can disable this
        // editor or request focus while it is already updating the binding.
        view.focus = nil
        defer { view.focus = focus }
        view.isEditable = context.environment.isEnabled
        view.isSelectable = context.environment.isEnabled
        view.pasteImages = pasteImages
        view.handleKey = handleKey
        let wasRequested = view.wantsFocus
        view.wantsFocus = view.isEditable && focus.wrappedValue
        if !wasRequested, view.wantsFocus { view.window?.makeFirstResponder(view) }
        if wasRequested, !view.wantsFocus, view.window?.firstResponder === view {
            view.window?.makeFirstResponder(nil)
        }
    }
}
#endif
