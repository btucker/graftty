import GrafttyProtocol
import SwiftUI

public struct WorktreeAgentPicker: View {
    enum Choice: Hashable { case shell, hostDefault, provider(TeamHookRuntime) }
    private struct HostAnswer: Equatable {
        let defaultProvider: TeamHookRuntime?
        let installed: Set<TeamHookRuntime>?
    }
    @Binding private var agent: WorktreeAgentConfiguration

    private let defaultProvider: TeamHookRuntime?
    private let installed: Set<TeamHookRuntime>?
    private let loadModels: AgentModelPicker.Loader
    private let allowShell: Bool

    public init(agent: Binding<WorktreeAgentConfiguration>, defaultProvider: TeamHookRuntime? = nil,
                installed: Set<String>? = nil, allowShell: Bool = true, loadModels: @escaping AgentModelPicker.Loader) {
        _agent = agent
        self.defaultProvider = defaultProvider
        self.installed = installed.map { Set($0.compactMap(TeamHookRuntime.init(rawValue:))) }
        self.allowShell = allowShell
        self.loadModels = loadModels
    }

    static func choose(_ choice: Choice, agent: inout WorktreeAgentConfiguration) {
        let provider: String?
        if case .provider(let runtime) = choice { provider = runtime.rawValue }
        else { provider = nil }
        if choice == .shell || agent.provider != provider { agent.model = nil }
        agent.launchAgent = choice != .shell
        agent.choseForHost = false
        agent.provider = provider
    }

    private var selectedChoice: Choice {
        guard agent.launchAgent else { return .shell }
        return agent.provider.flatMap(TeamHookRuntime.init(rawValue:)).map(Choice.provider) ?? .hostDefault
    }

    private var selectedLabel: String {
        switch selectedChoice {
        case .shell: "Shell only"
        case .hostDefault: defaultProvider.map { "\($0.displayName) (default)" } ?? (allowShell ? "Default agent" : "Choose agent")
        case .provider(let provider): provider.displayName
        }
    }

    public var body: some View {
        HStack(spacing: 12) {
            providerMenu
            if agent.launchAgent, let provider = agent.provider.flatMap(TeamHookRuntime.init(rawValue:)) ?? defaultProvider {
                AgentModelPicker(provider: provider, agent: $agent, load: loadModels)
                    .id(provider)
            }
        }
        .onChange(of: HostAnswer(defaultProvider: defaultProvider, installed: installed), initial: true) { _, answer in
            if allowShell { agent.applyHostDefault(answer.defaultProvider, installed: answer.installed) }
        }
    }

    private var providerMenu: some View {
        Menu {
            Picker("Agent", selection: Binding(get: { selectedChoice }, set: { choice in
                Self.choose(choice, agent: &agent)
            })) {
                if allowShell || defaultProvider != nil { Text("Default agent").tag(Choice.hostDefault) }
                else { Text("Choose agent").tag(Choice.hostDefault).selectionDisabled(true) }
                ForEach(TeamHookRuntime.allCases, id: \.self) { Text($0.displayName).tag(Choice.provider($0)) }
                if allowShell { Text("Shell only").tag(Choice.shell) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: agent.launchAgent ? "sparkles" : "terminal")
                    .font(.caption2.weight(.semibold))
                Text(selectedLabel)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.75)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundStyle(agent.launchAgent ? Color.accentColor : Color.secondary)
            .background(
                Capsule(style: .continuous)
                    .fill(agent.launchAgent ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.14))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(agent.launchAgent ? Color.accentColor.opacity(0.28) : Color.secondary.opacity(0.24), lineWidth: 1)
            )
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityIdentifier("agent.provider")
        .accessibilityLabel("Agent")
        .accessibilityValue(selectedLabel)
    }
}
