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
