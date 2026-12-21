#if canImport(UIKit)
import GrafttyCommandUI
import SwiftUI
import UniformTypeIdentifiers

/// Keep UIKit's caret, selection, undo and text paste behavior. Hand binary
/// items to the same attachment loader as the sheet's Paste button.
struct WorktreePromptEditor: UIViewRepresentable {
    @Binding var text: String
    let pasteTarget: PasteTarget
    var autoFocus: Bool = false
    let attach: ([NSItemProvider]) -> Void

    /// The system Paste button supplies item providers without a second
    /// clipboard read. Use the editor's current selection even after a reload.
    @MainActor final class PasteTarget: NSObject, UIPasteConfigurationSupporting {
        var pasteConfiguration: UIPasteConfiguration? = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.data.identifier])
        weak var editor: Editor?
        func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
            itemProviders.contains { $0.hasItemConformingToTypeIdentifier(UTType.data.identifier) }
        }

        func paste(itemProviders providers: [NSItemProvider]) {
            editor?.paste(itemProviders: providers)
        }

        func resignFocus() {
            editor?.pendingAutoFocus = false
            editor?.autoFocusCancelled = true
            editor?.resignFirstResponder()
        }
    }

    func makeUIView(context: Context) -> Editor {
        let view = Editor()
        pasteTarget.editor = view
        view.pendingAutoFocus = autoFocus
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        view.delegate = context.coordinator
        // UITextView's built-in interaction can consume file drops before
        // the attachment handler sees them. Use one target for the batch.
        if let interaction = view.textDropInteraction { view.removeInteraction(interaction) }
        view.addInteraction(UIDropInteraction(delegate: view))
        view.accessibilityLabel = "What do you want to do?"
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Editor, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, let font = uiView.font else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let insets = uiView.textContainerInset
        let padding = insets.top + insets.bottom
        let minimum = 3 * font.lineHeight + padding
        let maximum = 6 * font.lineHeight + padding
        return CGSize(width: width, height: min(maximum, max(minimum, height)))
    }

    func updateUIView(_ view: Editor, context: Context) {
        context.coordinator.text = $text
        view.attach = attach
        let wasEditable = view.isEditable
        view.isEditable = context.environment.isEnabled
        if wasEditable && !view.isEditable && view.isFirstResponder {
            view.resignFirstResponder()
        }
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

    final class Editor: UITextView, UIDropInteractionDelegate {
        var attach: (([NSItemProvider]) -> Void)?
        var pendingAutoFocus = false
        var autoFocusCancelled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, pendingAutoFocus, !autoFocusCancelled, isEditable else { return }
            pendingAutoFocus = false
            // Wait one turn so SwiftUI's sheet presentation doesn't drop focus.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, !self.autoFocusCancelled, self.isEditable, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }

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
            let board = UIPasteboard.general
            let providers = board.itemProviders
            if providers.contains(where: Self.isAttachment) {
                paste(itemProviders: providers)
            } else if board.hasImages, let images = board.images, !images.isEmpty {
                // Some clipboard images are only available through UIImage.
                paste(itemProviders: providers + images.map { NSItemProvider(object: $0) })
            } else {
                super.paste(sender)
            }
        }

        private static func isAttachment(_ item: NSItemProvider) -> Bool {
            item.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                || item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || item.composerDocumentType != nil
                || (!item.hasItemConformingToTypeIdentifier(UTType.text.identifier)
                    && !item.canLoadObject(ofClass: NSString.self) && !item.canLoadObject(ofClass: NSURL.self))
        }

        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
            isEditable && session.hasItemsConforming(toTypeIdentifiers: [UTType.data.identifier])
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
            UIDropProposal(operation: isEditable ? .copy : .cancel)
        }

        func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
            guard isEditable else { return }
            let providers = session.items.map(\.itemProvider)
            if providers.contains(where: { !Self.isAttachment($0) }),
               let position = closestPosition(to: session.location(in: self)) {
                selectedTextRange = textRange(from: position, to: position)
            }
            paste(itemProviders: providers)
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
