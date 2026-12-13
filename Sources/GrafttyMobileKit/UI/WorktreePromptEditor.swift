#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers

/// Keep UIKit's caret, selection, undo and text paste behavior. Hand binary
/// items to the same attachment loader as the sheet's Paste button.
struct WorktreePromptEditor: UIViewRepresentable {
    @Binding var text: String
    let pasteTarget: PasteTarget
    let attach: ([NSItemProvider]) -> Void

    /// The system Paste button supplies item providers without a second
    /// clipboard read. Use the editor's current selection even after a reload.
    @MainActor final class PasteTarget {
        weak var editor: Editor?
        func paste(_ providers: [NSItemProvider]) {
            editor?.paste(itemProviders: providers)
        }
    }

    func makeUIView(context: Context) -> Editor {
        let view = Editor()
        pasteTarget.editor = view
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        view.accessibilityLabel = "What do you want to do?"
        return view
    }

    func updateUIView(_ view: Editor, context: Context) {
        context.coordinator.text = $text
        view.attach = attach
        view.isEditable = context.environment.isEnabled
        if view.text != text { view.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text
        }
    }

    final class Editor: UITextView {
        var attach: (([NSItemProvider]) -> Void)?

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), isEditable {
                let board = UIPasteboard.general
                if board.hasImages || board.types.contains(where: { UTType($0)?.conforms(to: .data) == true }) {
                    return true
                }
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            let providers = UIPasteboard.general.itemProviders
            if providers.contains(where: Self.isAttachment) {
                paste(itemProviders: providers)
            } else {
                super.paste(sender)
            }
        }

        private static func isAttachment(_ item: NSItemProvider) -> Bool {
            item.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                || item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || (!item.canLoadObject(ofClass: NSString.self) && !item.canLoadObject(ofClass: NSURL.self))
        }

        override func paste(itemProviders: [NSItemProvider]) {
            guard isEditable else { return }
            var attachments: [NSItemProvider] = []
            var strings: [NSItemProvider] = []
            for item in itemProviders {
                if Self.isAttachment(item) {
                    attachments.append(item)
                } else {
                    strings.append(item)
                }
            }
            if !attachments.isEmpty { attach?(attachments) }
            if !strings.isEmpty {
                if !isFirstResponder { becomeFirstResponder() }
                super.paste(itemProviders: strings)
            }
        }
    }
}
#endif
