import Foundation
import Testing
@testable import GrafttyCLI

struct ComputeExpansionCLITests {
    @Test("@spec REMOTE-13.95: When an agent offers work through remote run, the CLI shall preserve every argument after the separator and keep job status queries separate from submissions.")
    func parse() throws {
        let prefix = ["remote", "run"]
        let command = ["tool", "--help", "a b", "--", "--status"]
        let parsed = try #require(try GrafttyCLI.parseAsRoot(prefix + ["--system", "linux", "--"] + command) as? RemoteRun)
        #expect(parsed.program == command)
        #expect(parsed.system == "linux")
        let query = ["--status", UUID().uuidString]
        #expect(try GrafttyCLI.parseAsRoot(prefix + query) is RemoteRun)
        for invalid in [[], ["--"], ["tool"], ["--status", "invalid"], query + ["--", "tool"]] {
            #expect(throws: (any Error).self) { _ = try GrafttyCLI.parseAsRoot(prefix + invalid) }
        }
    }
}
