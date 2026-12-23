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

    var body: some View {
        ForEach(Self.items(sidebar: sidebar, terminal: terminal, agents: agents)) { item in
            Button(item.title) { item.perform?() }.disabled(item.perform == nil)
        }
    }
}
