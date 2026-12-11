#if canImport(UIKit)
import SwiftUI
import UIKit

/// UIKit anchors the app picker to this button in the preview's own window.
struct PreviewOpenInButton: UIViewRepresentable {
    let file: () -> URL
    let snapshot: (any Sendable)?
    let unavailable: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        var configuration = UIButton.Configuration.plain()
        configuration.title = "Open In…"
        configuration.image = UIImage(systemName: "arrow.up.forward.app")
        configuration.imagePadding = 6
        button.configuration = configuration
        button.addTarget(context.coordinator, action: #selector(Coordinator.open(_:)), for: .touchUpInside)
        return button
    }

    func makeCoordinator() -> Coordinator { Coordinator(button: self) }
    func updateUIView(_ button: UIButton, context: Context) { context.coordinator.button = self }

    @MainActor final class Coordinator: NSObject {
        var button: PreviewOpenInButton
        private var picker: UIDocumentInteractionController?
        // A live revision can replace the source snapshot while the picker is open.
        private var offeredSnapshot: (any Sendable)?

        init(button: PreviewOpenInButton) { self.button = button }

        @objc func open(_ sender: UIButton) {
            let picker = UIDocumentInteractionController(url: button.file())
            self.picker = picker
            offeredSnapshot = button.snapshot
            if !picker.presentOpenInMenu(from: sender.bounds, in: sender, animated: true) {
                self.picker = nil
                offeredSnapshot = nil
                button.unavailable()
            }
        }
    }
}
#endif
