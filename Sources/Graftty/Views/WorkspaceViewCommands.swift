import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// One part of the workspace window that the View menu can show or hide.
struct WorkspacePartToggle {
    let isShown: Bool
    let toggle: () -> Void

    static func agentsColumn(_ column: Binding<AgentsColumnVisibility>, preferred: Binding<Bool>) -> Self {
        Self(isShown: column.wrappedValue.isShown(preferred: preferred.wrappedValue)) {
            column.wrappedValue.toggle(preferred: &preferred.wrappedValue)
        }
    }
}

struct SidebarToggleKey: FocusedValueKey { typealias Value = WorkspacePartToggle }
struct TerminalDrawerToggleKey: FocusedValueKey { typealias Value = WorkspacePartToggle }
struct AgentsColumnToggleKey: FocusedValueKey { typealias Value = WorkspacePartToggle }

extension FocusedValues {
    var sidebarToggle: WorkspacePartToggle? {
        get { self[SidebarToggleKey.self] }
        set { self[SidebarToggleKey.self] = newValue }
    }
    var terminalDrawerToggle: WorkspacePartToggle? {
        get { self[TerminalDrawerToggleKey.self] }
        set { self[TerminalDrawerToggleKey.self] = newValue }
    }
    var agentsColumnToggle: WorkspacePartToggle? {
        get { self[AgentsColumnToggleKey.self] }
        set { self[AgentsColumnToggleKey.self] = newValue }
    }
}

struct WorkspaceViewCommands: View {
    var views = AgentViewStore.shared
    let agentViewShortcut: KeyboardShortcut?
    let focusedAgentHasChat: () -> Bool
    @FocusedValue(\.sidebarToggle) private var sidebar
    @FocusedValue(\.terminalDrawerToggle) private var terminal
    @FocusedValue(\.agentsColumnToggle) private var agents

    struct Item: Identifiable {
        let id: String
        let title: String
        let perform: (() -> Void)?
    }

    static func items(sidebar: WorkspacePartToggle?, terminal: WorkspacePartToggle?, agents: WorkspacePartToggle?) -> [Item] {
        [("Sidebar", sidebar), ("Terminal", terminal), ("Agents", agents)].map { name, part in
            Item(id: name, title: "\(part?.isShown == true ? "Hide" : "Show") \(name)", perform: part?.toggle)
        }
    }

    struct AgentViewItem: Identifiable {
        let id: AgentViewMode
        let title: String
        let isCurrent: Bool
        let choose: () -> Void
    }

    /// Each item sets its mode, so neither can hold the shortcut: a closed menu
    /// is not updated between presses, and one item cannot go both ways.
    static func agentViewItems(_ views: AgentViewStore, focusedAgentHasChat: @escaping () -> Bool) -> [AgentViewItem] {
        [(AgentViewMode.chat, "Show Agents as Chat"), (.terminal, "Show Agents as Terminal")].map { mode, title in
            AgentViewItem(id: mode, title: title, isCurrent: views.state.mode == mode) {
                // Setting the mode again would end terminal visits (AGENT-6.466).
                guard views.state.mode != mode else { return }
                views.setMode(mode, focusedAgentHasChat: focusedAgentHasChat())
            }
        }
    }

    static func agentViewShortcut(besides bridge: GhosttyKeybindBridge) -> KeyboardShortcut? {
        let chord = ShortcutChord(key: "t", modifiers: [.control, .command])
        return bridge.allBindings.values.contains(chord) ? nil : KeyboardShortcutFromChord.shortcut(from: chord)
    }

    var body: some View {
        ForEach(Self.agentViewItems(views, focusedAgentHasChat: focusedAgentHasChat)) { item in
            Toggle(item.title, isOn: Binding(get: { item.isCurrent }, set: { _ in item.choose() }))
        }
        Button("Switch Chat and Terminal") { views.flip(focusedAgentHasChat: focusedAgentHasChat()) }
            .keyboardShortcut(agentViewShortcut)
        Divider()
        ForEach(Self.items(sidebar: sidebar, terminal: terminal, agents: agents)) { item in
            Button(item.title) { item.perform?() }.disabled(item.perform == nil)
        }
    }
}
