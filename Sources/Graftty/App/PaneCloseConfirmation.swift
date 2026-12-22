import AppKit
import GrafttyKit

@MainActor
enum PaneCloseConfirmation {
    static func ask(_ work: PaneRunningWork) async -> Bool { await ask(message: work.message) }

    /// A second close while another dialog is up is ignored, not queued.
    static func ask(message: String) async -> Bool {
        guard let window = SheetAlert.readyHostWindow() else {
            NSSound.beep()
            return false
        }
        return await SheetAlert.presentAsync(.init(messageText: "Close this pane?", informativeText: message,
            style: .warning, primaryButton: "Close Pane", secondaryButton: "Cancel"), on: window) == .primary
    }
}
