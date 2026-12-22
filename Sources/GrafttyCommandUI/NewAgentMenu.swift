import Foundation
import SwiftUI
import GrafttyProtocol

/// Agent creation remains available independently of a workspace's tab strip.
public struct NewAgentMenu: View {
    private let defaultProvider: TeamHookRuntime?
    private let installed: Set<String>?
    private let openSetup: (@MainActor () -> Void)?
    private let loadModels: AgentModelPicker.Loader
    @State private var choosing = false
    @State private var draft = WorktreeAgentConfiguration()
    private let launch: @MainActor (String?, String?, UUID) async throws -> Void
    private let menuContent: AnyView?
    private let label: AnyView?
    @State private var launching = false
    @State private var failure: String?

    public init(menuContent: AnyView? = nil, label: AnyView? = nil,
                defaultProvider: TeamHookRuntime? = nil, installed: Set<String>? = nil,
                openSetup: (@MainActor () -> Void)? = nil,
                loadModels: @escaping AgentModelPicker.Loader = { _ in [] },
                launch: @escaping @MainActor (String?, String?, UUID) async throws -> Void) {
        self.defaultProvider = defaultProvider
        self.installed = installed
        self.openSetup = openSetup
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
                ForEach(TeamHookRuntime.allCases, id: \.self) { provider in
                    let item = Self.title(for: provider, installed: installed)
                    Button { start(provider.rawValue) } label: {
                        Label { Text(item.text) } icon: { AgentProviderIcon(provider: provider.rawValue) }
                    }
                    .disabled(!item.enabled)
                }
                if let openSetup, TeamHookRuntime.allCases.contains(where: { !Self.title(for: $0, installed: installed).enabled }) {
                    Button("Set up agents…", action: openSetup)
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

    static func title(for provider: TeamHookRuntime, installed: Set<String>?) -> (text: String, enabled: Bool) {
        let title = "New \(provider.displayName) agent"
        return installed?.contains(provider.rawValue) == false ? (title + " (not installed)", false) : (title, true)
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
