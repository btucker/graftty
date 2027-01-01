import GrafttyProtocol

/// The agent's commands and skills.
enum CommandMenu {
    static func all(_ settings: ConversationSettings, hasTerminal: Bool) -> MessageBoxMenu {
        menu(settings.commands, hasTerminal ? settings.terminalOnlyCommands : [])
    }

    static func hasCommands(_ settings: ConversationSettings, hasTerminal: Bool) -> Bool {
        !settings.commands.isEmpty || hasTerminal && !settings.terminalOnlyCommands.isEmpty
    }

    /// Nil when the draft is not the beginning of a command.
    static func menu(draft: String, settings: ConversationSettings, hasTerminal: Bool) -> MessageBoxMenu? {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace), hasCommands(settings, hasTerminal: hasTerminal) else { return nil }
        func matches(_ commands: [AgentChatCommand]) -> [AgentChatCommand] { AgentChatSlashQuery(draft: draft, commands: commands)?.matches ?? [] }
        return menu(matches(settings.commands), hasTerminal ? matches(settings.terminalOnlyCommands) : [])
    }

    static func draft(choosing command: AgentChatCommand, over draft: String) -> String {
        AgentChatSlashQuery.draft(choosing: command) + withoutTypedCommand(draft)
    }

    /// A choice replaces the typed beginning of a command, and nothing else that starts with a slash.
    static func withoutTypedCommand(_ draft: String) -> String {
        let isCommand = draft.hasPrefix("/") && !draft.dropFirst().contains { $0.isWhitespace || $0 == "/" }
        return isCommand ? "" : draft
    }

    private static func menu(_ commands: [AgentChatCommand], _ terminalOnly: [AgentChatCommand]) -> MessageBoxMenu {
        let rows = commands.map { MessageBoxMenu.Row(title: $0.invocation, about: $0.description, action: .command($0)) }
            + terminalOnly.map { .init(title: $0.invocation, about: $0.description, trailing: "Open in terminal", action: .terminal) }
        return .init(title: "Commands and skills", sections: [.init(title: "Commands and skills", rows: rows)],
                     text: rows.isEmpty ? "No command with that name" : nil)
    }
}
