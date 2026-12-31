import AppKit
import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol

struct NavigationCommandShortcutPolicy {
    struct FixedCommand: Sendable, Hashable {
        let label: String
        let forward: Bool
        let chord: ShortcutChord
    }

    struct FixedWorktreeCommandDescriptor {
        let label: String
        let chord: ShortcutChord
        let shortcut: KeyboardShortcut
        let perform: () -> Void
    }

    static let fixedPaneCommands = [
        FixedCommand(label: "Next Pane", forward: true, chord: GrafttyNavigationShortcuts.nextPane),
        FixedCommand(label: "Previous Pane", forward: false, chord: GrafttyNavigationShortcuts.previousPane),
    ]

    static let fixedWorktreeCommands = [
        FixedCommand(label: "Next Worktree Needing Attention", forward: true, chord: GrafttyNavigationShortcuts.nextWorktree),
        FixedCommand(label: "Previous Worktree Needing Attention", forward: false, chord: GrafttyNavigationShortcuts.previousWorktree),
    ]

    static func fixedWorktreeCommandDescriptors(
        action: ((Bool) -> Void)?
    ) -> [FixedWorktreeCommandDescriptor] {
        fixedWorktreeCommands.map { command in
            guard let shortcut = KeyboardShortcutFromChord.shortcut(from: command.chord) else {
                preconditionFailure("Fixed worktree shortcut must be representable")
            }
            return FixedWorktreeCommandDescriptor(
                label: command.label,
                chord: command.chord,
                shortcut: shortcut,
                perform: { action?(command.forward) }
            )
        }
    }

    /// SwiftUI gives this to the app's own Settings item. It is also Ghostty's default for `open_config`.
    private static let settingsShortcut = KeyboardShortcut(",")

    private struct ShortcutCandidate {
        let action: GhosttyAction?
        let shortcut: KeyboardShortcut
    }

    static func hostShortcutWinners(
        commands: [GhosttyCommandRegistry.Entry],
        bridge: GhosttyKeybindBridge
    ) -> [GhosttyAction: KeyboardShortcut] {
        let worktreeChords = WorktreeArrowCommand.allCases.map(\.chord) + fixedWorktreeCommands.map(\.chord)
        let fixedWorktreeCandidates = worktreeChords.compactMap { chord in
            KeyboardShortcutFromChord.shortcut(from: chord).map { shortcut in
                GrafttyNavigationShortcuts.SourcedCandidate(
                    source: .fixedWorktree,
                    value: ShortcutCandidate(action: nil, shortcut: shortcut)
                )
            }
        }
        let fixedPaneCandidates = fixedPaneCommands.compactMap { command in
            KeyboardShortcutFromChord.shortcut(from: command.chord).map { shortcut in
                GrafttyNavigationShortcuts.SourcedCandidate(
                    source: .fixedPane,
                    value: ShortcutCandidate(action: nil, shortcut: shortcut)
                )
            }
        }
        let hostCandidates: [GrafttyNavigationShortcuts.SourcedCandidate<ShortcutCandidate>] =
            commands.compactMap { command in
                guard let chord = bridge[command.action],
                      let shortcut = KeyboardShortcutFromChord.shortcut(from: chord),
                      shortcut != WorktreeCompletionCommandButton.shortcut,
                      shortcut != settingsShortcut else {
                    return nil
                }
                return GrafttyNavigationShortcuts.SourcedCandidate(
                    source: .host,
                    value: ShortcutCandidate(action: command.action, shortcut: shortcut)
                )
            }
        let winners = GrafttyNavigationShortcuts.collisionWinners(
            from: fixedWorktreeCandidates + fixedPaneCandidates + hostCandidates,
            identifiedBy: { $0.shortcut }
        )
        return winners.reduce(into: [:]) { shortcuts, winner in
            guard winner.source == .host, let action = winner.value.action else { return }
            shortcuts[action] = winner.value.shortcut
        }
    }
}

/// Scene-scoped command exposed by `MainWindow` so the `.commands` block in
/// `GrafttyApp` (which can't reach view-local state) can drive worktree
/// navigation. The `Bool` is `forward`. A nil value is a valid no-op state;
/// fixed worktree chords remain reserved so they cannot leak to the terminal.
struct WorktreeNavActionKey: FocusedValueKey {
    typealias Value = (_ forward: Bool) -> Void
}

extension FocusedValues {
    var worktreeNavAction: ((Bool) -> Void)? {
        get { self[WorktreeNavActionKey.self] }
        set { self[WorktreeNavActionKey.self] = newValue }
    }
}

struct WorktreeHistoryActionKey: FocusedValueKey {
    typealias Value = (_ forward: Bool) -> Void
}

struct WorktreeStepAction {
    /// True from a press until two seconds after the last one.
    let isStepping: () -> Bool
    let step: (_ forward: Bool) -> Void
}

struct WorktreeStepActionKey: FocusedValueKey {
    typealias Value = WorktreeStepAction
}

extension FocusedValues {
    var worktreeHistoryAction: ((Bool) -> Void)? {
        get { self[WorktreeHistoryActionKey.self] }
        set { self[WorktreeHistoryActionKey.self] = newValue }
    }

    var worktreeStepAction: WorktreeStepAction? {
        get { self[WorktreeStepActionKey.self] }
        set { self[WorktreeStepActionKey.self] = newValue }
    }
}

struct WorktreeNavCommandButtons: View {
    @FocusedValue(\.worktreeNavAction) private var action: ((Bool) -> Void)?
    @FocusedValue(\.worktreeHistoryAction) private var historyAction: ((Bool) -> Void)?
    @FocusedValue(\.worktreeStepAction) private var stepAction: WorktreeStepAction?

    var body: some View {
        Group {
            // Never disabled, so the chords stay reserved from the terminal.
            ForEach(WorktreeArrowCommand.allCases, id: \.self) { command in
                arrowButton(command)
            }

            Divider()

            ForEach(
                NavigationCommandShortcutPolicy.fixedWorktreeCommandDescriptors(action: action),
                id: \.label
            ) { command in
                Button(command.label, action: command.perform)
                    .keyboardShortcut(command.shortcut)
            }
        }
    }

    private func arrowButton(_ command: WorktreeArrowCommand) -> some View {
        Button(command.label) {
            CursorKeyHandback.route(command, triggeredBy: NSApp.currentEvent, in: NSApp.keyWindow, isStepping: stepAction?.isStepping() ?? false) {
                switch command {
                case .back: historyAction?(false)
                case .forward: historyAction?(true)
                case .previous: stepAction?.step(false)
                case .next: stepAction?.step(true)
                }
            }
        }
        .keyboardShortcut(KeyboardShortcutFromChord.shortcut(from: command.chord))
    }
}
