import GrafttyProtocol
import SwiftUI

public struct WorktreeAgentPicker: View {
    private enum Choice: Hashable { case shell, hostDefault, provider(TeamHookRuntime) }
    @Binding private var agent: WorktreeAgentConfiguration

    public init(agent: Binding<WorktreeAgentConfiguration>) { _agent = agent }

    public var body: some View {
        Picker("Agent", selection: Binding(get: {
            guard agent.launchAgent else { return Choice.shell }
            return agent.provider.flatMap(TeamHookRuntime.init(rawValue:)).map(Choice.provider) ?? .hostDefault
        }, set: { choice in
            agent.launchAgent = choice != .shell
            if case .provider(let provider) = choice { agent.provider = provider.rawValue }
            else { agent.provider = nil }
        })) {
            Text("Default agent").tag(Choice.hostDefault)
            ForEach(TeamHookRuntime.allCases, id: \.self) { Text($0.displayName).tag(Choice.provider($0)) }
            Text("Shell only").tag(Choice.shell)
        }
    }
}
