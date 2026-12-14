import Foundation
import Testing
@testable import GrafttyProtocol

@MainActor
struct RunnerClaudeSetupTests {
    @Test("@spec REMOTE-28.26: When copying a Claude profile to a runner, the application shall return the source's list of skipped skills to the client and send the runner only the profile size and digest.")
    func copyReturnsSkippedSkillsWithoutForwardingThem() async throws {
        let skipped = [ClaudeProfileSkippedSkill(name: "broken", reason: "Skill link escapes approved skill roots")]
        let bytes = Data("profile".utf8)
        let exportID = UUID(), uploadID = UUID()
        var received: [WorktreeManagementRequest] = []
        let source: ProjectSetupSend = { request in
            switch request {
            case .projectSetup(.claudeProfile(.export)):
                return .projectSetup(.claudeProfile(exportID, ClaudeProfileInfo(size: bytes.count, sha256: "digest", skipped: skipped)))
            case .projectSetup(.read(_, let offset)): return .projectSetup(.bytes(bytes.subdata(in: offset..<bytes.count)))
            default: return .ok
            }
        }
        let destination: ProjectSetupSend = { request in
            received.append(request)
            if case .projectSetup(.claudeProfile(.receive)) = request { return .projectSetup(.started(uploadID)) }
            return .ok
        }
        let result = try await RunnerClaudeSetup.copy(repositoryID: "source", destinationID: "dest", origin: "origin",
                                                      source: source, destination: destination)
        #expect(result == skipped)
        #expect(received.first == .projectSetup(.claudeProfile(.receive(repositoryID: "dest", originKey: "origin",
            info: ClaudeProfileInfo(size: bytes.count, sha256: "digest")))))
        let encoded = try JSONEncoder().encode(ClaudeProfileInfo(size: 1, sha256: "digest"))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("skipped"))
    }

    @Test @MainActor func olderSourceCanSkipEnvironmentExport() async throws {
        let result = try await RunnerClaudeSetup.copyEnvironment(repositoryID: "source", destinationID: "dest",
            origin: "origin", provider: .codex, source: { _ in
                .error(code: "malformed-request", message: "Unknown operation", forceAllowed: false, shortStatus: nil)
            }, destination: { _ in
                Issue.record("Old source should be detected before uploading")
                return .ok
            })
        #expect(result.map(\.name) == ["Source configuration"])
    }

    @Test @MainActor func copyEnvironmentForwardsOverwriteFlagOnlyWhenEnabled() async throws {
        let bytes = Data("env".utf8)
        let exportID = UUID(), uploadID = UUID()
        for overwrite in [false, true] {
            var received: [WorktreeManagementRequest] = []
            let source: ProjectSetupSend = { request in
                switch request {
                case .projectSetup(.exportEnvironment):
                    return .projectSetup(.exportedEnvironment(exportID, ClaudeProfileInfo(size: bytes.count, sha256: "digest")))
                case .projectSetup(.read(_, let offset)):
                    return .projectSetup(.bytes(bytes.subdata(in: offset..<bytes.count)))
                default: return .ok
                }
            }
            let destination: ProjectSetupSend = { request in
                received.append(request)
                if case .projectSetup(.receiveEnvironment) = request { return .projectSetup(.started(uploadID)) }
                return .ok
            }
            _ = try await RunnerClaudeSetup.copyEnvironment(repositoryID: "source", destinationID: "dest",
                origin: "origin", provider: .claude, overwriteExistingSkills: overwrite,
                source: source, destination: destination)
            #expect(received.first == .projectSetup(.receiveEnvironment(repositoryID: "dest", originKey: "origin",
                info: ClaudeProfileInfo(size: bytes.count, sha256: "digest", overwriteExistingSkills: overwrite ? true : nil))))
        }
    }
}
