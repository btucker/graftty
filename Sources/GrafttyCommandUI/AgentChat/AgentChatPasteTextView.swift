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
    var handleKey: (KeyEquivalent, EventModifiers) -> Bool
    @Environment(\.pasteComposerImages) private var pasteImages

    init(text: Binding<String>, focus: Binding<Bool>, foreground: Color,
         handleKey: @escaping (KeyEquivalent, EventModifiers) -> Bool) {
        _text = text
        self.focus = focus
        self.foreground = foreground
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
                    provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) || provider.chatDocumentType != nil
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
        view.accessibilityLabel = "Message"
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
extension AgentChatPasteTextView: NSViewRepresentable {
    final class Editor: NSTextView {
        var pasteImages: (([NSItemProvider]) -> Void)?
        var handleKey: ((KeyEquivalent, EventModifiers) -> Bool)?
        var wantsFocus = false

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
            default: key = nil
            }
            var modifiers: EventModifiers = []
            if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
            if !hasMarkedText(), event.modifierFlags.intersection([.command, .control]).isEmpty,
               let key, handleKey?(key, modifiers) == true { return }
            super.keyDown(with: event)
        }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            super.readablePasteboardTypes + [.fileURL, .pdf, .png, .tiff]
        }

        override func readSelection(from pasteboard: NSPasteboard) -> Bool {
            guard let pasteImages else { return super.readSelection(from: pasteboard) }
            let providers = (pasteboard.pasteboardItems ?? []).compactMap { item -> NSItemProvider? in
                if let path = item.string(forType: .fileURL), let url = URL(string: path), url.isFileURL,
                   let provider = NSItemProvider(contentsOf: url) {
                    provider.suggestedName = url.lastPathComponent
                    return provider
                }
                for type in item.types where type == .pdf || UTType(type.rawValue)?.conforms(to: .image) == true {
                    if let data = item.data(forType: type) {
                        return NSItemProvider(item: data as NSData, typeIdentifier: type.rawValue)
                    }
                }
                return nil
            }
            guard !providers.isEmpty else { return super.readSelection(from: pasteboard) }
            pasteImages(providers)
            return true
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentChatPasteTextView
        init(_ parent: AgentChatPasteTextView) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? Editor { parent.text = view.string }
        }
        func textDidBeginEditing(_ notification: Notification) { parent.focus.wrappedValue = true }
        func textDidEndEditing(_ notification: Notification) { parent.focus.wrappedValue = false }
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
        view.delegate = context.coordinator
        view.setAccessibilityLabel("Message")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? Editor else { return }
        context.coordinator.parent = self
        if view.string != text { view.string = text }
        view.textColor = NSColor(foreground)
        view.insertionPointColor = NSColor(foreground)
        view.pasteImages = pasteImages
        view.handleKey = handleKey
        let wasRequested = view.wantsFocus
        view.wantsFocus = focus.wrappedValue
        if !wasRequested, view.wantsFocus { view.window?.makeFirstResponder(view) }
        if wasRequested, !view.wantsFocus, view.window?.firstResponder === view {
            view.window?.makeFirstResponder(nil)
        }
    }
}
#endif
