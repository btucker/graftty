import Foundation
import Testing
@testable import GrafttyProtocol

@MainActor
struct RunnerClaudeSetupTests {
    @Test("@spec REMOTE-28.34: If a paired project configuration step fails, then the application shall report the stage, selected provider when applicable and corrective action without exposing command output, personal paths or credentials.")
    func legacyPluginTimeout() async throws {
        let export = UUID(), upload = UUID()
        var closed: [UUID] = []
        let source: ProjectSetupSend = { request in
            switch request {
            case .projectSetup(.exportEnvironment):
                return .projectSetup(.exportedEnvironment(export, .init(size: 1, sha256: "digest")))
            case .projectSetup(.read): return .projectSetup(.bytes(Data([0])))
            case .projectSetup(.close(let id)): closed.append(id)
            default: Issue.record("Unexpected source action")
            }
            return .ok
        }
        let destination: ProjectSetupSend = { request in
            switch request {
            case .projectSetup(.receiveEnvironment): return .projectSetup(.started(upload))
            case .projectSetup(.installEnvironment):
                return .error(code: "project-setup-failed", message: "/usr/bin/env timed out. Check the network or repository size, then retry setup. /private/example token=fixture", forceAllowed: false, shortStatus: nil)
            case .projectSetup(.close(let id)): closed.append(id)
            default: break
            }
            return .ok
        }
        do {
            _ = try await RunnerClaudeSetup.copyEnvironment(repositoryID: "source", destinationID: "dest",
                origin: "origin", provider: .codex, source: source, destination: destination)
            Issue.record("Expected configuration failure")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("Codex") && message.contains("plugin") && message.contains("timed out"))
            #expect(message.contains("codex plugin list --json"))
            #expect(message.contains("Update the Graftty runner") && message.contains("full catalog"))
            #expect(!message.contains("/usr") && !message.contains("/private") && !message.contains("token"))
        }
        #expect(closed == [export, upload])
    }

    @Test func legacySetupFailuresKeepOnlyKnownHints() {
        let output = "/private/example token=fixture"
        let agent = ProjectSetupFailure.checkoutMessage(code: "project-setup-failed",
            message: "/bin/bash failed.\nGRAFTTY_AGENT_INSTALL:agy: " + output)
        #expect(agent.contains("Antigravity agent setup") && agent.contains("reuse"))
        #expect(!agent.contains(output))
        let update = ProjectSetupFailure.checkoutMessage(code: "project-setup-failed",
            message: "Update Graftty on \(output) to copy committed history.")
        #expect(update == "Update Graftty on the source host to copy committed history.")
        let denied = ProjectSetupFailure.checkoutMessage(code: "setup-forbidden", message: output)
        #expect(denied.contains("permission") && !denied.contains(output))
    }

    @Test(arguments: [ProjectSetupFailure.Stage.agent, .skills, .plugins, .inventory])
    func configurationFailureUsesOnlyTheStageCode(stage: ProjectSetupFailure.Stage) throws {
        let failure = ProjectSetupFailure(stage, provider: .claude, timedOut: true)
        guard case .error(let code, _, _, _) = failure.response else { Issue.record("Missing error"); return }
        let decoded = ProjectSetupFailure.configuration(code: code, message: "/private/example token=fixture",
                                                        fallback: .init(.transfer))
        #expect(decoded.stage == stage && decoded.provider == .claude && decoded.timedOut)
        #expect(!decoded.localizedDescription.contains("fixture"))
    }

    @Test func disconnectedSourceDoesNotImplicateAuthor() async throws {
        do {
            _ = try await RunnerClaudeSetup.copyEnvironment(repositoryID: "source", destinationID: "dest",
                origin: "origin", provider: nil, source: { _ in throw URLError(.networkConnectionLost) },
                destination: { _ in .ok })
            Issue.record("Missing connection failure")
        } catch let error as ProjectSetupFailure {
            #expect(error.stage == .transfer)
        }
    }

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
