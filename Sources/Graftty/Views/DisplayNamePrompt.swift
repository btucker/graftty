import AppKit

@MainActor
enum DisplayNamePrompt {
    static func present(
        title: String,
        name: String,
        in window: NSWindow?,
        save: @escaping @MainActor (String) async throws -> Void
    ) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "Rename")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"

        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        Task { @MainActor in
            guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
            do { try await save(field.stringValue) }
            catch {
                let errorAlert = NSAlert(error: error)
                _ = await errorAlert.beginSheetModal(for: window)
            }
        }
    }
}
