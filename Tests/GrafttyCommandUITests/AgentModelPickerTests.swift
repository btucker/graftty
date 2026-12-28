import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentModelPickerTests {
    @Test("@spec AGENT-5.39: When starting an agent from Add Worktree or New Agent on Mac, iPhone, or iPad, the application shall offer Provider default, custom IDs and the selected host’s available models, and clear the model on a provider change.")
    func choices() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loader = AgentModelPicker.remote(target: "relayed:repo") { request in
            #expect(request == .agentModels(provider: "claude", target: "relayed:repo"))
            return .agentModels(["model-a", "model-b"])
        }
        #expect(await loader(.claude) == ["model-a", "model-b"])
        let unavailable = AgentModelPicker.remote(target: "relayed:tree") { _ in throw CancellationError() }
        #expect(await unavailable(.antigravity).isEmpty)
        var agent = WorktreeAgentConfiguration(taskDescription: "Keep this task")
        AgentModelPicker.select("custom id", for: .antigravity, agent: &agent, defaults: defaults)
        #expect(agent.provider == "antigravity")
        #expect(agent.model == "custom id")
        WorktreeAgentPicker.choose(.provider(.codex), agent: &agent)
        #expect(agent.provider == "codex")
        #expect(agent.model == nil)
        AgentModelPicker.select("model-a", for: .codex, agent: &agent, defaults: defaults)
        WorktreeAgentPicker.choose(.shell, agent: &agent)
        #expect(!agent.launchAgent)
        #expect(agent.provider == nil && agent.model == nil)
        #expect(agent.taskDescription == "Keep this task")
    }

    @Test("@spec GIT-5.70: When Add Worktree opens for a host that has no default agent to offer, the application shall preselect an installed agent, or Shell only if the host has none, and shall keep any choice the user makes.")
    func hostWithoutDefault() {
        var agent = WorktreeAgentConfiguration()
        agent.applyHostDefault(nil, installed: nil)
        #expect(agent.launchAgent && agent.provider == nil, "An older host does not say what it has")
        agent.applyHostDefault(nil, installed: [])
        #expect(!agent.launchAgent)
        // Another host was picked, and it can start an agent.
        agent.applyHostDefault(nil, installed: [.antigravity, .claude])
        #expect(agent.launchAgent && agent.provider == "claude")
        agent.applyHostDefault(.codex, installed: [.codex])
        #expect(agent.launchAgent && agent.provider == nil)
        WorktreeAgentPicker.choose(.shell, agent: &agent)
        agent.applyHostDefault(.codex, installed: [.codex])
        #expect(!agent.launchAgent)
        WorktreeAgentPicker.choose(.provider(.codex), agent: &agent)
        agent.applyHostDefault(nil, installed: [])
        #expect(agent.provider == "codex")
    }

    @Test("Confirming a host-preselected agent or picking a model on it keeps that provider across host changes")
    func explicitChoicePreservedAfterHostPreselection() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var confirmed = WorktreeAgentConfiguration()
        confirmed.applyHostDefault(nil, installed: [.codex, .claude])
        #expect(confirmed.provider == "codex" && confirmed.choseForHost)
        WorktreeAgentPicker.choose(.provider(.codex), agent: &confirmed)
        #expect(!confirmed.choseForHost)
        confirmed.applyHostDefault(.claude, installed: [.codex, .claude])
        #expect(confirmed.provider == "codex")

        var viaModel = WorktreeAgentConfiguration()
        viaModel.applyHostDefault(nil, installed: [.codex, .claude])
        #expect(viaModel.provider == "codex" && viaModel.choseForHost)
        AgentModelPicker.select("gpt-5", for: .codex, agent: &viaModel, defaults: defaults)
        AgentModelPicker.select(nil, for: .codex, agent: &viaModel, defaults: defaults)
        viaModel.applyHostDefault(.claude, installed: [.codex, .claude])
        #expect(viaModel.provider == "codex")
    }

    @Test("@spec AGENT-6.344: While an agent's command-line tool is missing from the host, the application shall dim that agent in the New agent menu and mark it as not installed, and shall offer every agent when the host does not report what is installed.")
    func missingAgentsAreDimmed() {
        let missing = NewAgentMenu.title(for: .codex, installed: ["claude"])
        #expect(missing.text == "New Codex agent (not installed)")
        #expect(!missing.enabled)
        #expect(NewAgentMenu.title(for: .claude, installed: ["claude"]) == ("New Claude agent", true))
        #expect(NewAgentMenu.title(for: .codex, installed: nil).enabled)
    }

    @Test("@spec AGENT-6.450: While the host reports that no agent is installed, or that its known default agent is missing, the application shall dim New default agent in the New agent menu and mark it as not installed, shall offer each provider's installation guide while no agent is installed, and shall make the item available again once the host finds the agent.")
    func defaultAgentIsDimmedUntilItIsInstalled() {
        let none = NewAgentMenu.defaultTitle(for: nil, installed: [])
        #expect(none.text == "New default agent (not installed)")
        #expect(!none.enabled)
        #expect(NewAgentMenu.offersInstallGuides(installed: []))
        // The configured default would fail even though another agent is present.
        #expect(!NewAgentMenu.defaultTitle(for: .codex, installed: ["claude"]).enabled)
        #expect(!NewAgentMenu.offersInstallGuides(installed: ["claude"]))
        #expect(NewAgentMenu.defaultTitle(for: .claude, installed: ["claude"]) == ("New default agent", true))
        // A paired host does not name its default here.
        #expect(NewAgentMenu.defaultTitle(for: nil, installed: ["claude"]).enabled)
        // Older hosts, and a search still running, report nothing.
        #expect(NewAgentMenu.defaultTitle(for: .codex, installed: nil).enabled)
        #expect(!NewAgentMenu.offersInstallGuides(installed: nil))
    }

    @Test("@spec AGENT-5.40: When suggesting a model in a new launch, the application shall keep the last UI choice separate for each provider and apply it only on explicit selection.")
    func suggestions() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var agent = WorktreeAgentConfiguration()
        AgentModelPicker.select("first", for: .codex, agent: &agent, defaults: defaults)
        WorktreeAgentPicker.choose(.provider(.claude), agent: &agent)
        #expect(AgentModelPicker.suggestion(for: .claude, defaults: defaults) == nil)
        AgentModelPicker.select("second", for: .claude, agent: &agent, defaults: defaults)
        var next = WorktreeAgentConfiguration()
        WorktreeAgentPicker.choose(.provider(.codex), agent: &next)
        #expect(next.model == nil)
        #expect(AgentModelPicker.suggestion(for: .codex, defaults: defaults) == "first")
        AgentModelPicker.select(nil, for: .codex, agent: &next, defaults: defaults)
        #expect(AgentModelPicker.suggestion(for: .codex, defaults: defaults) == nil)
        #expect(AgentModelPicker.suggestion(for: .claude, defaults: defaults) == "second")
        #expect(agent.model == "second")
        AgentModelPicker.select("default", for: .claude, agent: &agent, defaults: defaults)
        #expect(agent.model == nil)
        #expect(AgentModelPicker.suggestion(for: .claude, defaults: defaults) == nil)
    }
}

#if os(macOS)
import AppKit
import SwiftUI

extension AgentModelPickerTests {
    @Test("Add Worktree offers a model alongside a resolved default provider")
    func visibleModelChoice() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 340, height: 80),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let picker = WorktreeAgentPicker(agent: .constant(.init()), defaultProvider: .claude) { _ in [] }
        let host = NSHostingView(rootView: picker.frame(width: 340, height: 80).environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(50))
        let provider = try #require(accessibilityFrame("agent.provider", in: host))
        let model = try #require(accessibilityFrame("agent.model", in: host))
        #expect(window.frame.contains(provider))
        #expect(window.frame.contains(model))
        #expect(!model.intersects(provider))
    }
}
#endif
