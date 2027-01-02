#if os(macOS)
import ArgumentParser
import Foundation
import GrafttyKit

/// What a pane runs in Claude's place while Claude is in Chat.
struct ChatHelperCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "chat-helper", abstract: "Run Claude for Chat in this pane.", shouldDisplay: false)

    @Option(help: "Claude's session ID") var session: String
    @Option(help: "Path of the installed claude") var claude: String
    @Option var model: String?
    @Option var effort: String?
    @Option(help: "Claude's permission mode") var mode: String?
    @Option(help: "File that holds the first message") var promptFile: String?
    @Flag(help: "Someone other than the user wrote the first message") var promptIsNotFromUser = false

    func validate() throws {
        guard UUID(uuidString: session) != nil else { throw ValidationError("The session ID must be a UUID.") }
    }

    func run() async throws {
        guard let app = Self.app(containing: Bundle.main.executableURL) else {
            throw Self.cannotRun("Claude can run in Chat only from the Graftty app.")
        }
        var configuration = ChatHelperConfiguration(
            sessionID: session.lowercased(), claude: URL(fileURLWithPath: claude), directory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment, helperBundle: app,
            build: Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development")
        configuration.model = model
        configuration.effort = effort
        configuration.mode = mode
        configuration.prompt = try takePrompt()
        configuration.promptIsFromUser = !promptIsNotFromUser
        throw ExitCode(await ChatHelper(configuration: configuration).run())
    }

    func takePrompt() throws -> String? {
        guard let promptFile else { return nil }
        do {
            let prompt = try String(contentsOfFile: promptFile, encoding: .utf8)
            try? FileManager.default.removeItem(atPath: promptFile)
            return prompt
        } catch {
            throw Self.cannotRun("Claude can't run in Chat without its first message: \(error.localizedDescription)")
        }
    }

    private static func cannotRun(_ reason: String) -> ExitCode {
        FileHandle.standardError.write(Data((reason + "\n").utf8))
        return ExitCode(ChatHelper.cannotRun)
    }

    /// The command line tool is in the app's `Contents/Helpers`.
    static func app(containing tool: URL?) -> URL? {
        guard let tool = tool?.resolvingSymlinksInPath(), tool.pathComponents.suffix(3).dropLast() == ["Contents", "Helpers"] else { return nil }
        let app = tool.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }
}
#endif
