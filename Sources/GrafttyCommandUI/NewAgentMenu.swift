import Foundation
import SwiftUI
import GrafttyProtocol

/// Agent creation remains available independently of a workspace's tab strip.
public struct NewAgentMenu: View {
    private let defaultProvider: TeamHookRuntime?
    private let loadModels: AgentModelPicker.Loader
    @State private var choosing = false
    @State private var draft = WorktreeAgentConfiguration()
    private let launch: @MainActor (String?, String?, UUID) async throws -> Void
    private let menuContent: AnyView?
    private let label: AnyView?
    @State private var launching = false
    @State private var failure: String?

    public init(menuContent: AnyView? = nil, label: AnyView? = nil,
                defaultProvider: TeamHookRuntime? = nil,
                loadModels: @escaping AgentModelPicker.Loader = { _ in [] },
                launch: @escaping @MainActor (String?, String?, UUID) async throws -> Void) {
        self.defaultProvider = defaultProvider
        self.loadModels = loadModels
        self.menuContent = menuContent
        self.label = label
        self.launch = launch
    }

    public var body: some View {
        Menu {
            if let menuContent {
                menuContent
                Divider()
            }
            Group {
                Button("New default agent") { start(nil) }
                Divider()
                Button { start("codex") } label: {
                    Label { Text("New Codex agent") } icon: { AgentProviderIcon(provider: "codex") }
                }
                Button { start("claude") } label: {
                    Label { Text("New Claude agent") } icon: { AgentProviderIcon(provider: "claude") }
                }
                Button { start("antigravity") } label: {
                    Label { Text("New Antigravity agent") } icon: { AgentProviderIcon(provider: "antigravity") }
                }
                Divider()
                Button("Choose provider and model…") {
                    draft = WorktreeAgentConfiguration()
                    choosing = true
                }
            }
            .disabled(launching)
        } label: {
            if let label {
                label.opacity(launching ? 0.3 : 1)
                    .overlay { if launching { ProgressView() } }
            } else {
                Label(launching ? "Starting agent…" : "New agent", systemImage: "plus")
                #if os(iOS)
                // Native menu styling can inset the accessible bounds by a device pixel.
                .frame(minWidth: 48, minHeight: 48)
                #endif
            }
        }
        .disabled(launching && menuContent == nil)
        .accessibilityIdentifier("workspace.agent.add")
        .sheet(isPresented: $choosing) {
            VStack(alignment: .leading, spacing: 20) {
                Text("New agent").font(.headline)
                WorktreeAgentPicker(agent: $draft, defaultProvider: defaultProvider,
                                    allowShell: false, loadModels: loadModels)
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { choosing = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Start agent") {
                        choosing = false
                        start(draft.provider, model: draft.model)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.provider == nil && defaultProvider == nil)
                }
            }
            .padding(24)
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #else
            .frame(width: 420)
            #endif
        }
        .alert("Could not start agent", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func start(_ provider: String?, model: String? = nil) {
        guard !launching else { return }
        launching = true
        Task { @MainActor in
            defer { launching = false }
            do { try await launch(provider, model, UUID()) }
            catch is CancellationError { }
            catch { failure = error.localizedDescription }
        }
    }
}

public struct AgentLaunchError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}
