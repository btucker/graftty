import AppKit
import GrafttyCommandUI
import GrafttyProtocol

@MainActor
enum DeleteWorktreeConfirmation {
    /// Cancel is the default button, as in the Force Delete dialog.
    static func configuration(_ prompt: WorktreeDeletionPrompt) -> SheetAlert.Configuration {
        .endingWork(messageText: prompt.title, informativeText: prompt.message, action: "Delete Worktree")
    }

    /// One checkbox for each choice, off at first: ending a service that other
    /// worktrees use costs more than leaving a stray process.
    final class ProcessChoices: NSStackView {
        private var choices: [(button: NSButton, processes: [DetachedProcess])] = []

        convenience init?(_ prompt: WorktreeDeletionPrompt) {
            guard !prompt.processChoices.isEmpty else { return nil }
            self.init(frame: .zero)
            orientation = .vertical
            alignment = .leading
            spacing = 6
            let heading = NSTextField(wrappingLabelWithString: WorktreeDeletionPrompt.processesHeading + " Select any to end:")
            heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            heading.preferredMaxLayoutWidth = 260
            addArrangedSubview(heading)
            for choice in prompt.processChoices {
                let button = NSButton(checkboxWithTitle: choice.title, target: nil, action: nil)
                button.lineBreakMode = .byTruncatingMiddle
                button.toolTip = "PID " + choice.processes.map { String($0.pid) }.joined(separator: ", ")
                button.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
                addArrangedSubview(button)
                choices.append((button, choice.processes))
            }
            // An alert places its accessory by frame.
            setFrameSize(fittingSize)
        }

        var selected: [DetachedProcess] { choices.filter { $0.button.state == .on }.flatMap(\.processes) }
    }

    /// `prompt` can look up files, so it runs before the sheet opens.
    static func present(worktreePath: String, on window: NSWindow,
                        prompt: @escaping @MainActor () async -> WorktreeDeletionPrompt?,
                        confirmed: @escaping (String, NSWindow, [DetachedProcess]) -> Void) {
        // Context menu tracking can restore window focus after its action.
        // Present on the row's owner once that action has returned.
        DispatchQueue.main.async { [weak window] in
            Task { @MainActor in
                // A second Delete during the lookup would queue another sheet.
                guard let prompt = await prompt(), let window, window.isVisible, window.attachedSheet == nil else { return }
                let choices = ProcessChoices(prompt)
                SheetAlert.present(configuration(prompt), on: window, accessory: choices) { response in
                    guard response == .secondary else { return }
                    confirmed(worktreePath, window, choices?.selected ?? [])
                }
            }
        }
    }
}
