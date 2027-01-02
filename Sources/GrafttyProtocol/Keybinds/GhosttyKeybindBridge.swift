import Foundation

/// Resolves Ghostty apprt action names to chords. Built once at app
/// launch from `ghostty_config_trigger` via the resolver closure the
/// app target provides.
///
/// Pure value type — no GhosttyKit, no SwiftUI. The app target wraps
/// the raw libghostty call in a closure of shape
/// `(actionName) -> ShortcutChord?` and hands it to the init.
public struct GhosttyKeybindBridge: Sendable {
    /// Resolver isn't `@Sendable` because the app-target adapter needs to
    /// capture a `ghostty_config_t` (an `UnsafeMutableRawPointer`) that
    /// itself isn't Sendable. This is safe: the closure is invoked only
    /// inside `init` (on whatever actor constructed the bridge), never
    /// stored past construction — the struct retains only the resolved
    /// `[GhosttyAction: ShortcutChord]` dictionary, which *is* Sendable.
    public typealias Resolver = (String) -> ShortcutChord?

    private let chords: [GhosttyAction: ShortcutChord]

    /// The native trigger API exposes one resolved trigger per exact action.
    /// Keep history navigation separate from application/menu commands.
    public static let historyActions = ["scroll_to_top", "scroll_page_up", "jump_to_prompt:-1", "scroll_to_selection"]
    public let historyChords: [String: ShortcutChord]
    public var allBindings: [String: ShortcutChord] {
        Dictionary(uniqueKeysWithValues: chords.map { ($0.key.rawValue, $0.value) })
            .merging(historyChords) { _, history in history }
    }

    /// The chord that switches Chat and Terminal, or nil when Ghostty binds it, which keeps it (TERM-8.22).
    public var switchAgentViewChord: ShortcutChord? {
        let chord = GrafttyNavigationShortcuts.switchAgentView
        return allBindings.values.contains(chord) ? nil : chord
    }

    /// The shortcuts that load older history when pressed.
    public var watchedHistoryChords: [ShortcutChord] { Self.watchedHistoryChords(in: historyChords) }

    /// Worktree navigation takes Command+Up on Mac and iPad, so this adds the Shift
    /// chord that Ghostty also binds to the previous prompt. Command+Up stays for
    /// iPhone, where the terminal still gets it.
    static func watchedHistoryChords(in bindings: [String: ShortcutChord]) -> [ShortcutChord] {
        let chords = historyActions.compactMap { bindings[$0] }
        let worktreeUp = WorktreeArrowCommand.previous.chord
        guard bindings["jump_to_prompt:-1"] == worktreeUp else { return chords }
        return chords + [ShortcutChord(key: worktreeUp.key, modifiers: worktreeUp.modifiers.union(.shift))]
    }

    public var allChords: [GhosttyAction: ShortcutChord] { chords }

    public init(resolver: Resolver) {
        var map: [GhosttyAction: ShortcutChord] = [:]
        for action in GhosttyAction.allCases {
            map[action] = resolver(action.rawValue)
        }
        self.chords = map
        self.historyChords = Dictionary(uniqueKeysWithValues: Self.historyActions.compactMap { action in
            resolver(action).map { (action, $0) }
        })
    }

    /// For callers that already hold resolved chords keyed by action
    /// (decoded host responses, the bundled default table) — skips the
    /// resolver round-trip through raw action names.
    public init(chords: [GhosttyAction: ShortcutChord]) {
        self.chords = chords
        self.historyChords = [:]
    }

    /// The deliberately-shortcutless bridge: "no keybinds", as distinct
    /// from `GhosttyDefaultKeybinds.bridge`'s "fall back to defaults".
    /// Used while host keybindings are being (re)fetched so stale
    /// shortcuts never dispatch against the wrong host.
    public static let empty = GhosttyKeybindBridge(chords: [:])

    public subscript(action: GhosttyAction) -> ShortcutChord? {
        chords[action]
    }
}
