import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct Why: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Read or answer one requested explanation level",
        subcommands: [Show.self, Answer.self])

    struct Show: ParsableCommand {
        @Argument var request: String

        func run() throws {
            guard let id = UUID(uuidString: request) else { throw ValidationError("Expected a Why request ID.") }
            let question = try WhyHandoff(id: id).question(
                worktree: CLIEnv.resolveWorktree(), environment: ProcessInfo.processInfo.environment)
            print(String(decoding: try JSONEncoder().encode(question), as: UTF8.self))
        }
    }

    struct Answer: ParsableCommand {
        @Argument var request: String
        @Flag var stdin = false

        func run() throws {
            guard let id = UUID(uuidString: request) else { throw ValidationError("Expected a Why request ID.") }
            guard stdin else { throw ValidationError("Supply JSON with answer and nextQuestion using --stdin.") }
            var data = Data()
            let limit = WhyHandoff.responseLimit
            while data.count <= limit,
                  let chunk = try FileHandle.standardInput.read(upToCount: limit + 1 - data.count),
                  !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= limit, let response = try? JSONDecoder().decode(AgentChatWhy.Response.self, from: data) else {
                throw ValidationError("Supply JSON with answer and nextQuestion.")
            }
            try WhyHandoff(id: id).answer(response.answer, nextQuestion: response.nextQuestion,
                                         worktree: CLIEnv.resolveWorktree(),
                                         environment: ProcessInfo.processInfo.environment)
        }
    }
}
