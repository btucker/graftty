import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct CommandMenuTests {
    private let settings = ConversationSettings(
        commands: [.init(name: "review", description: "Review the changes"), .init(name: "sample:preview", description: "Show a page")],
        terminalOnlyCommands: [.init(name: "login", description: "Sign in")])

    private func titles(_ menu: MessageBoxMenu?) -> [String]? { menu?.sections.flatMap(\.rows).map(\.title) }

    @Test("""
    @spec CHAT-7.45: When the user types a slash as the first character of a message, the application shall list the agent's commands and skills that match until the name ends.
    """)
    func aSlashOpensTheCommands() {
        #expect(titles(CommandMenu.menu(draft: "/", settings: settings, hasTerminal: true)) == ["/review", "/sample:preview", "/login"])
        #expect(titles(CommandMenu.menu(draft: "/PRE", settings: settings, hasTerminal: true)) == ["/sample:preview"])
        #expect(CommandMenu.menu(draft: "/review now", settings: settings, hasTerminal: true) == nil)
        #expect(CommandMenu.menu(draft: "see /review", settings: settings, hasTerminal: true) == nil)
        #expect(CommandMenu.menu(draft: "", settings: settings, hasTerminal: true) == nil)
        #expect(CommandMenu.menu(draft: "/", settings: .init(), hasTerminal: true) == nil)
        let none = CommandMenu.menu(draft: "/nothing", settings: settings, hasTerminal: true)
        #expect(titles(none) == [] && none?.text == "No command with that name")
    }

    @Test("""
    @spec CHAT-7.46: The application shall mark the commands that work only in the agent's terminal with Open in terminal, and leave them out where no terminal can open.
    """)
    func terminalCommandsSaySo() {
        let rows = CommandMenu.all(settings, hasTerminal: true).sections.flatMap(\.rows)
        #expect(rows.map(\.trailing) == [nil, nil, "Open in terminal"])
        #expect(rows.last?.action == .terminal)
        #expect(titles(CommandMenu.all(settings, hasTerminal: false)) == ["/review", "/sample:preview"])
    }

    @Test func choosingFillsTheBoxAndSendsNothing() {
        let review = settings.commands[0]
        #expect(CommandMenu.draft(choosing: review, over: "/rev") == "/review ")
        #expect(CommandMenu.draft(choosing: review, over: "") == "/review ")
        #expect(CommandMenu.draft(choosing: review, over: "the docs too") == "/review the docs too")
    }

    @Test(arguments: ["/tmp/build fails, see why", "/review all of this", "/Users/me/notes.txt"])
    func choosingKeepsAMessageThatBeginsWithASlash(draft: String) {
        #expect(CommandMenu.draft(choosing: settings.commands[0], over: draft) == "/review " + draft)
    }
}
