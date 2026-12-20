import GrafttyProtocol
import SwiftUI

public struct WorktreeAgentPicker: View {
    private enum Choice: Hashable { case shell, hostDefault, provider(TeamHookRuntime) }
    @Binding private var agent: WorktreeAgentConfiguration

    public init(agent: Binding<WorktreeAgentConfiguration>) { _agent = agent }

    private var selectedChoice: Choice {
        guard agent.launchAgent else { return .shell }
        return agent.provider.flatMap(TeamHookRuntime.init(rawValue:)).map(Choice.provider) ?? .hostDefault
    }

    private var selectedLabel: String {
        switch selectedChoice {
        case .shell: "Shell only"
        case .hostDefault: "Default agent"
        case .provider(let provider): provider.displayName
        }
    }

    public var body: some View {
        Menu {
            Picker("Agent", selection: Binding(get: { selectedChoice }, set: { choice in
                agent.launchAgent = choice != .shell
                if case .provider(let provider) = choice { agent.provider = provider.rawValue }
                else { agent.provider = nil }
            })) {
                Text("Default agent").tag(Choice.hostDefault)
                ForEach(TeamHookRuntime.allCases, id: \.self) { Text($0.displayName).tag(Choice.provider($0)) }
                Text("Shell only").tag(Choice.shell)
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
        .accessibilityLabel("Agent")
        .accessibilityValue(selectedLabel)
    }
}
