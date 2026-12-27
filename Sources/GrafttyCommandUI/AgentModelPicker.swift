import GrafttyProtocol
import SwiftUI

/// Discovery is advisory. Even a disconnected or older host must leave custom IDs and defaults available.
public struct AgentModelPicker: View {
    public typealias Loader = @MainActor (TeamHookRuntime) async -> [String]

    public static func remote(target: String,
                              send: @escaping @MainActor (WorktreeManagementRequest) async throws -> WorktreeManagementResponse) -> Loader {
        { provider in
            guard case .agentModels(let ids) = try? await send(.agentModels(provider: provider.rawValue, target: target)) else {
                return []
            }
            return ids
        }
    }

    let provider: TeamHookRuntime
    @Binding var agent: WorktreeAgentConfiguration
    let load: Loader
    @State private var models: [String]?
    @State private var showCustom = false
    @State private var customID = ""

    init(provider: TeamHookRuntime, agent: Binding<WorktreeAgentConfiguration>, load: @escaping Loader) {
        self.provider = provider
        _agent = agent
        self.load = load
    }

    private static func key(_ provider: TeamHookRuntime) -> String { "agent.lastModel.\(provider.rawValue)" }

    static func suggestion(for provider: TeamHookRuntime, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(provider))
    }

    static func select(_ id: String?, for provider: TeamHookRuntime, agent: inout WorktreeAgentConfiguration,
                       defaults: UserDefaults = .standard) {
        // Bind a model to the provider that offered it, even if the host default changes before submission.
        let id = id == "default" ? nil : id
        if id != nil {
            agent.provider = provider.rawValue
            agent.choseForHost = false
        }
        agent.model = id
        defaults.set(id, forKey: key(provider))
    }

    private func select(_ id: String?) {
        Self.select(id, for: provider, agent: &agent)
    }

    public var body: some View {
        let suggestion = Self.suggestion(for: provider)
        Menu {
            Button("Provider default") { select(nil) }
            Button("Custom model ID…") {
                customID = agent.model ?? ""
                showCustom = true
            }
            if let suggestion {
                Section("Last selected for \(provider.displayName)") {
                    Button(suggestion) { select(suggestion) }
                }
            }
            if let models {
                let remaining = models.filter { $0 != suggestion }
                if !remaining.isEmpty {
                    Section("Available models") {
                        ForEach(remaining, id: \.self) { id in Button(id) { select(id) } }
                    }
                } else if models.isEmpty {
                    Text("Model list unavailable")
                }
            } else {
                Text("Loading models…")
            }
        } label: {
            HStack(spacing: 4) {
                Text(agent.model ?? "Provider default").lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        #if os(iOS)
        .buttonStyle(.borderless)
        .tint(.primary)
        #else
        .buttonStyle(.plain)
        #endif
        .menuIndicator(.hidden)
        .accessibilityLabel("Model")
        .accessibilityValue(agent.model ?? "Provider default")
        .accessibilityIdentifier("agent.model")
        .task {
            let result = await load(provider)
            if !Task.isCancelled { models = result }
        }
        .alert("Custom \(provider.displayName) model", isPresented: $showCustom) {
            TextField("Model ID", text: $customID)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Cancel", role: .cancel) {}
            Button("Choose") { select(customID) }
                .disabled(WorktreeAgentConfiguration.modelError(customID) != nil)
        }
    }
}
