import Foundation
import Testing
@testable import GrafttyKit

struct AgentDelegationPreferencesTests {
    @Test("@spec AGENT-5.41: When a delegation specifies implementation, review, research, or lightweight, the host shall resolve model and effort independently for that provider and role, giving explicit choices including provider defaults precedence.")
    func rolePreferences() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("agent-delegation-preferences.json")
        func resolve(_ role: String?, provider: TeamHookRuntime = .codex, model: String? = nil,
                     effort: String? = nil) throws -> (model: String?, effort: String?) {
            try AgentDelegationPreferences.resolve(provider: provider, role: role, model: model, effort: effort,
                                                   stateDirectory: directory)
        }

        #expect(try resolve("implementation").model == nil)
        try """
        {
            "codex": {
                "review": {"model": "review/one", "effort": "high"},
                "implementation": {"model": "code"},
                "research": {"effort": "medium"},
                "lightweight": {"effort": "low"}
            },
            "claude": {"review": {"model": "review/two", "effort": "max"}}
        }
        """.write(to: file, atomically: true, encoding: .utf8)
        #expect(try resolve(nil).model == nil)
        #expect(try resolve("implementation").model == "code")
        #expect(try resolve("research").effort == "medium")
        #expect(try resolve("lightweight").effort == "low")
        #expect(try resolve("review", provider: .antigravity).model == nil)
        #expect(try resolve("review", provider: .claude).model == "review/two")
        #expect(try resolve("review", model: "custom").model == "custom")
        #expect(try resolve("review", effort: "low").effort == "low")
        let defaultModel = try resolve("review", model: "default")
        #expect(defaultModel.model == nil)
        #expect(defaultModel.effort == "high")
        let defaultEffort = try resolve("review", effort: "default")
        #expect(defaultEffort.model == "review/one")
        #expect(defaultEffort.effort == nil)
        #expect(throws: (any Error).self) { try resolve("other") }

        try #"{"codex":{"review":{"model":"--help","effort":"bogus"}}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try resolve("review", effort: "default") }
        #expect(throws: (any Error).self) { try resolve("review", model: "default") }

        try "{".write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try resolve("review") }
        #expect(try resolve(nil, model: "literal").model == "literal")
        #expect(try resolve("review", model: "default", effort: "default").effort == nil)
    }

    @Test("@spec AGENT-5.42: If the requested effort is unsupported by the provider, then the host shall reject the launch and identify the supported levels.")
    func effortArguments() throws {
        for provider in TeamHookRuntime.allCases {
            #expect(throws: (any Error).self) {
                try AgentDelegationPreferences.resolve(provider: provider, role: nil, model: nil, effort: "high; echo")
            }
        }
        #expect(try AgentDelegationPreferences.effortArguments(provider: .codex, effort: "high")
            == ["-c", #"model_reasoning_effort="high""#])
        #expect(try AgentDelegationPreferences.effortArguments(provider: .codex, effort: "max")
            == ["-c", #"model_reasoning_effort="max""#])
        #expect(try AgentDelegationPreferences.effortArguments(provider: .claude, effort: "max")
            == ["--effort", "max"])
        #expect(try AgentDelegationPreferences.effortArguments(provider: .antigravity, effort: "none")
            == ["--effort", "none"])
        do {
            _ = try AgentDelegationPreferences.effortArguments(provider: .claude, effort: "none")
            Issue.record("Expected rejection for unsupported effort")
        } catch {
            #expect(error.localizedDescription.contains("claude"))
            #expect(error.localizedDescription.contains("xhigh"))
        }
    }

    @Test func delegationInstructionsMentionRoleAndExplicitOverrides() {
        for token in ["--role", "--model", "--effort", "lightweight"] {
            #expect(TeamHookRenderer.skillGuidance.contains(token))
        }
    }
}
