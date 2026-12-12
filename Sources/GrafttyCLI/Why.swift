import ArgumentParser
import Foundation
import GrafttyKit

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
            guard stdin else { throw ValidationError("Supply a plain text answer with --stdin.") }
            var data = Data()
            let limit = WhyHandoff.answerLimit
            while data.count <= limit,
                  let chunk = try FileHandle.standardInput.read(upToCount: limit + 1 - data.count),
                  !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= limit, let text = String(data: data, encoding: .utf8) else {
                throw ValidationError("Supply a UTF-8 answer of at most \(limit) bytes.")
            }
            try WhyHandoff(id: id).answer(text, worktree: CLIEnv.resolveWorktree(),
                                           environment: ProcessInfo.processInfo.environment)
        }
    }
}
