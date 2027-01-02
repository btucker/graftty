import ArgumentParser
import Foundation
import GrafttyKit
@testable import GrafttyCLI
import Testing

struct ChatHelperCommandTests {
    @Test(arguments: [
        ("/Applications/Graftty.app/Contents/Helpers/graftty", "/Applications/Graftty.app"),
        ("/Applications/Graftty.app/Contents/MacOS/Graftty", nil),
        ("/tmp/build/graftty", nil),
        ("/tmp/Contents/Helpers/graftty", nil),
    ])
    func theHelperBelongsToTheAppAroundIt(tool: String, app: String?) {
        #expect(ChatHelperCommand.app(containing: URL(fileURLWithPath: tool))?.path == app)
    }

    @Test func itsArgumentsAreRead() throws {
        let session = "11111111-1111-4111-8111-111111111111"
        let command = try #require(GrafttyCLI.parseAsRoot([
            "internal", "chat-helper", "--session", session, "--claude", "/bin/claude", "--mode", "plan", "--prompt-file", "/tmp/prompt"]) as? ChatHelperCommand)
        #expect(command.session == session && command.mode == "plan" && command.promptFile == "/tmp/prompt" && command.model == nil)
        #expect(throws: (any Error).self) { try GrafttyCLI.parseAsRoot(["internal", "chat-helper", "--session", "../x", "--claude", "/bin/claude"]) }
    }

    @Test func itKnowsWhatALaunchPasses() throws {
        let command = try #require(GrafttyCLI.parseAsRoot([
            "internal", "chat-helper", "--session", UUID().uuidString.lowercased(), "--claude", "/bin/claude", "--model", "opus", "--effort", "high",
            "--prompt-file", "/tmp/prompt", "--prompt-is-not-from-user"]) as? ChatHelperCommand)
        #expect(command.model == "opus" && command.effort == "high" && command.promptIsNotFromUser)
    }

    @Test("@spec CHAT-2.64: When the helper has read the task that Claude starts with, it shall delete the file that held it.")
    func theTaskDoesNotStayOnDisk() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).prompt")
        try "Hello".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let command = try #require(GrafttyCLI.parseAsRoot([
            "internal", "chat-helper", "--session", UUID().uuidString, "--claude", "/bin/claude", "--prompt-file", file.path]) as? ChatHelperCommand)
        #expect(try command.takePrompt() == "Hello")
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// The pane then opens Claude in its terminal.
    @Test func withoutItsFirstMessageItSaysThatItCannotRun() throws {
        let command = try #require(GrafttyCLI.parseAsRoot([
            "internal", "chat-helper", "--session", UUID().uuidString, "--claude", "/bin/claude", "--prompt-file", "/tmp/\(UUID().uuidString)"]) as? ChatHelperCommand)
        #expect(throws: ExitCode(ChatHelper.cannotRun)) { try command.takePrompt() }
    }
}
