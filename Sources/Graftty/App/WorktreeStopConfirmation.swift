import AppKit
import GrafttyKit

@MainActor
enum WorktreeStopConfirmation {
    private static let maxNames = 4

    static func configuration(name: String, work: [PaneRunningWork]) -> SheetAlert.Configuration {
        let names = work.compactMap(\.name).prefix(maxNames).map { "“\($0)”" }
        let others = work.count - names.count
        var parts = names
        if names.isEmpty {
            parts = [others == 1 ? "A process" : "\(others) processes"]
        } else if others > 0 {
            parts.append("\(others) more")
        }
        let subject = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        return .endingWork(messageText: "Stop “\(name)”?",
                           informativeText: subject + (work.count == 1
                               ? " is still running. Stopping the worktree ends it."
                               : " are still running. Stopping the worktree ends them."),
                           action: "Stop")
    }

    /// A second Stop while a dialog is up is ignored, not queued.
    static func ask(name: String, work: [PaneRunningWork], on window: NSWindow?) async -> Bool {
        guard let window, window.isVisible, window.attachedSheet == nil else {
            NSSound.beep()
            return false
        }
        return await SheetAlert.presentAsync(configuration(name: name, work: work), on: window) == .secondary
    }
}
