import AppKit
import GrafttyCommandUI

@MainActor
enum DeleteWorktreeConfirmation {
    /// Cancel is the default button, as in the Force Delete dialog.
    static func configuration(_ prompt: WorktreeDeletionPrompt) -> SheetAlert.Configuration {
        SheetAlert.Configuration(messageText: prompt.title, informativeText: prompt.message, style: .warning,
                                 primaryButton: "Cancel", secondaryButton: "Delete Worktree")
    }

    /// `prompt` can look up files, so it runs before the sheet opens.
    static func present(worktreePath: String, on window: NSWindow,
                        prompt: @escaping @MainActor () async -> WorktreeDeletionPrompt?,
                        confirmed: @escaping (String, NSWindow) -> Void) {
        // Context menu tracking can restore window focus after its action.
        // Present on the row's owner once that action has returned.
        DispatchQueue.main.async { [weak window] in
            Task { @MainActor in
                // A second Delete during the lookup would queue another sheet.
                guard let prompt = await prompt(), let window, window.isVisible, window.attachedSheet == nil else { return }
                SheetAlert.present(configuration(prompt), on: window) { response in
                    guard response == .secondary else { return }
                    confirmed(worktreePath, window)
                }
            }
        }
    }
}
