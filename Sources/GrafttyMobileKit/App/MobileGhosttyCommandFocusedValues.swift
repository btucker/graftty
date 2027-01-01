#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import UIKit

enum MobileGhosttyCommandSemantic: Sendable, Hashable {
    case ghostty(GhosttyAction)
    /// Moves between worktrees that need attention.
    case navigateWorktree(forward: Bool)
    case switchAgentView
    case worktreeArrow(WorktreeArrowCommand)
}

struct MobileGhosttyCommandContext {
    let keybindingSet: MobileGhosttyKeybindingSet
    /// An iPhone session has no panes or worktree list beside it, so it offers
    /// only the change of Chat and Terminal, and no menu lists that.
    var isPhoneSession = false
    let perform: (MobileGhosttyCommandSemantic) -> Void
    let isEnabled: (GhosttyAction) -> Bool
}

struct MobileGhosttyCommandDescriptor {
    let id: String
    let semantic: MobileGhosttyCommandSemantic
    let label: String
    let shortcut: KeyboardShortcut
    let input: String
    let modifierFlags: UIKeyModifierFlags
}

private struct MobileGhosttyCommandCandidate {
    let semantic: MobileGhosttyCommandSemantic
    let label: String
    let shortcut: KeyboardShortcut
    let input: String
    let modifierFlags: UIKeyModifierFlags

    var id: String {
        "\(semantic.idComponent)|\(input)|\(modifierFlags.rawValue)"
    }
}

private extension MobileGhosttyCommandSemantic {
    var idComponent: String {
        switch self {
        case let .ghostty(action):
            return action.rawValue
        case let .navigateWorktree(forward):
            return forward ? "next_worktree" : "previous_worktree"
        case .switchAgentView:
            return "switch_agent_view"
        case let .worktreeArrow(command):
            return "worktree_" + command.rawValue
        }
    }
}

private struct MobileGhosttyCommandChord: Hashable {
    let input: String
    let modifierRawValue: UIKeyModifierFlags.RawValue
}

struct MobileGhosttyCommandContextKey: FocusedValueKey {
    typealias Value = MobileGhosttyCommandContext
}

extension FocusedValues {
    var mobileGhosttyCommandContext: MobileGhosttyCommandContext? {
        get { self[MobileGhosttyCommandContextKey.self] }
        set { self[MobileGhosttyCommandContextKey.self] = newValue }
    }
}

struct MobileGhosttyCommandButtons: View {
    @FocusedValue(\.mobileGhosttyCommandContext) private var context: MobileGhosttyCommandContext?

    var body: some View {
        Group {
            if let context {
                ForEach(Self.listedCommands(for: context), id: \.id) { command in
                    Button(command.label) {
                        context.perform(command.semantic)
                    }
                    .keyboardShortcut(command.shortcut)
                }
            }
        }
    }

    /// One entry per name. A second chord for Next Pane still works through
    /// `MobileUnlistedCommandShortcuts`.
    static func listedCommands(for context: MobileGhosttyCommandContext) -> [MobileGhosttyCommandDescriptor] {
        var labels: Set<String> = []
        return renderableCommands(for: context).filter { labels.insert($0.label).inserted }
    }

    static func unlistedCommands(for context: MobileGhosttyCommandContext) -> [MobileGhosttyCommandDescriptor] {
        let listed = context.isPhoneSession ? [] : Set(listedCommands(for: context).map(\.id))
        return renderableCommands(for: context).filter { !listed.contains($0.id) }
    }

    static func renderableCommands(
        for context: MobileGhosttyCommandContext
    ) -> [MobileGhosttyCommandDescriptor] {
        commandCandidates(for: context).map { candidate in
            return MobileGhosttyCommandDescriptor(
                id: candidate.id,
                semantic: candidate.semantic,
                label: candidate.label,
                shortcut: candidate.shortcut,
                input: candidate.input,
                modifierFlags: candidate.modifierFlags
            )
        }
    }

    static func hardwareKeyboardCommands(
        for context: MobileGhosttyCommandContext
    ) -> [TerminalPaneView.HardwareKeyboardCommand] {
        commandCandidates(for: context).map { candidate in
            return TerminalPaneView.HardwareKeyboardCommand(
                id: candidate.id,
                title: candidate.label,
                input: candidate.input,
                modifierFlags: candidate.modifierFlags,
                perform: { context.perform(candidate.semantic) }
            )
        }
    }

    private static func commandCandidates(
        for context: MobileGhosttyCommandContext
    ) -> [MobileGhosttyCommandCandidate] {
        // One command whatever the mode is, so a second quick press still
        // finds it. A Ghostty binding on the chord keeps it (TERM-8.22).
        let switchAgentView = context.keybindingSet.bridge.allBindings.values.contains(GrafttyNavigationShortcuts.switchAgentView) ? nil : commandCandidate(
            semantic: .switchAgentView,
            label: "Switch Chat and Terminal",
            chord: GrafttyNavigationShortcuts.switchAgentView,
            source: .fixedPane
        )
        if context.isPhoneSession { return switchAgentView.map { [$0.value] } ?? [] }
        let arrowCandidates = WorktreeArrowCommand.allCases.map {
            commandCandidate(semantic: .worktreeArrow($0), label: $0.label, chord: $0.chord, source: .fixedWorktree)
        }
        let fixedCandidates = (arrowCandidates + [
            commandCandidate(
                semantic: .navigateWorktree(forward: true),
                label: "Next Worktree Needing Attention",
                chord: GrafttyNavigationShortcuts.nextWorktree,
                source: .fixedWorktree
            ),
            commandCandidate(
                semantic: .navigateWorktree(forward: false),
                label: "Previous Worktree Needing Attention",
                chord: GrafttyNavigationShortcuts.previousWorktree,
                source: .fixedWorktree
            ),
            commandCandidate(
                semantic: .ghostty(.nextTab),
                label: "Next Pane",
                chord: GrafttyNavigationShortcuts.nextPane,
                source: .fixedPane
            ),
            commandCandidate(
                semantic: .ghostty(.previousTab),
                label: "Previous Pane",
                chord: GrafttyNavigationShortcuts.previousPane,
                source: .fixedPane
            ),
            switchAgentView,
        ]).compactMap { $0 }

        let hostCandidates: [GrafttyNavigationShortcuts.SourcedCandidate<MobileGhosttyCommandCandidate>]
        if context.keybindingSet.source == .loading {
            hostCandidates = []
        } else {
            hostCandidates = GhosttyCommandRegistry.iPadSupportedActions.compactMap { action in
                guard let entry = GhosttyCommandRegistry[action],
                      entry.kind != .unsupported,
                      isReservableHostAction(action, context: context),
                      let chord = context.keybindingSet.bridge[action] else {
                    return nil
                }
                return commandCandidate(
                    semantic: .ghostty(action),
                    label: entry.label,
                    chord: chord,
                    source: .host
                )
            }
        }

        let sourced = fixedCandidates + hostCandidates
        return GrafttyNavigationShortcuts.collisionWinners(
            from: sourced,
            identifiedBy: { candidate in
                MobileGhosttyCommandChord(
                    input: candidate.input,
                    modifierRawValue: candidate.modifierFlags.rawValue
                )
            }
        ).map(\.value)
    }

    private static func isReservableHostAction(
        _ action: GhosttyAction,
        context: MobileGhosttyCommandContext
    ) -> Bool {
        action == .nextTab || action == .previousTab || context.isEnabled(action)
    }

    private static func commandCandidate(
        semantic: MobileGhosttyCommandSemantic,
        label: String,
        chord: ShortcutChord,
        source: GrafttyNavigationShortcuts.CandidateSource
    ) -> GrafttyNavigationShortcuts.SourcedCandidate<MobileGhosttyCommandCandidate>? {
        guard let shortcut = KeyboardShortcutFromChord.shortcut(from: chord),
              let input = UIKeyCommandInputFromChord.input(from: chord) else {
            return nil
        }
        let candidate = MobileGhosttyCommandCandidate(
            semantic: semantic,
            label: label,
            shortcut: shortcut,
            input: input,
            modifierFlags: UIKeyModifierFlags(chord.modifiers).normalizedAppCommandModifiers
        )
        return GrafttyNavigationShortcuts.SourcedCandidate(source: source, value: candidate)
    }
}

/// Keeps the chords that `listedCommands` leaves out of the menu.
struct MobileUnlistedCommandShortcuts: View {
    let context: MobileGhosttyCommandContext?

    var body: some View {
        if let context {
            ForEach(MobileGhosttyCommandButtons.unlistedCommands(for: context), id: \.id) { command in
                Button(command.label) { context.perform(command.semantic) }.keyboardShortcut(command.shortcut)
            }
            .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

enum UIKeyCommandInputFromChord {
    static func input(from chord: ShortcutChord) -> String? {
        if chord.key.count == 1 {
            return chord.key
        }
        switch chord.key {
        case "arrowleft":
            return UIKeyCommand.inputLeftArrow
        case "arrowright":
            return UIKeyCommand.inputRightArrow
        case "arrowup":
            return UIKeyCommand.inputUpArrow
        case "arrowdown":
            return UIKeyCommand.inputDownArrow
        case "return":
            return "\r"
        case "tab":
            return "\t"
        case "space":
            return " "
        case "escape":
            return UIKeyCommand.inputEscape
        case "delete":
            return UIKeyCommand.inputDelete
        case "backspace":
            return "\u{8}"
        case "home":
            return UIKeyCommand.inputHome
        case "end":
            return UIKeyCommand.inputEnd
        case "pageup":
            return UIKeyCommand.inputPageUp
        case "pagedown":
            return UIKeyCommand.inputPageDown
        default:
            // Punctuation tokens share ShortcutChord's single table with the
            // SwiftUI translator, so a new token can't silently drop its
            // shortcut on just one dispatch path.
            return ShortcutChord.character(forKeyToken: chord.key).map(String.init)
        }
    }
}

extension UIKeyModifierFlags {
    var normalizedAppCommandModifiers: UIKeyModifierFlags {
        intersection([.shift, .control, .alternate, .command])
    }

    init(_ modifiers: ShortcutModifiers) {
        self.init()
        if modifiers.contains(.shift) {
            insert(.shift)
        }
        if modifiers.contains(.control) {
            insert(.control)
        }
        if modifiers.contains(.option) {
            insert(.alternate)
        }
        if modifiers.contains(.command) {
            insert(.command)
        }
    }
}
#endif
