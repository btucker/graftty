import SwiftUI

/// Says that a change of mode covers every agent. It floats under the header
/// for a moment and never takes a click or the keyboard.
public struct AgentViewNotice: View {
    static let lifetime: Duration = .milliseconds(2500)

    private let store: AgentViewStore
    private let announce: @MainActor (String) -> Void
    private let sleep: @MainActor (Duration) async throws -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(store: AgentViewStore) {
        self.init(store: store, announce: { AccessibilityNotification.Announcement($0).post() },
                  sleep: { try await Task.sleep(for: $0) })
    }

    init(store: AgentViewStore, announce: @escaping @MainActor (String) -> Void,
         sleep: @escaping @MainActor (Duration) async throws -> Void) {
        self.store = store
        self.announce = announce
        self.sleep = sleep
    }

    public var body: some View {
        ZStack {
            if let notice = store.notice {
                Text(notice.text)
                    .font(.callout)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .modifier(WorkspaceControlGlass())
                    .padding(8)
                    .accessibilityIdentifier("workspace.agentView.notice")
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: store.notice)
        .allowsHitTesting(false)
        .task(id: store.notice?.id) {
            guard let notice = store.notice else { return }
            announce(notice.text)
            // A newer notice cancels this wait and starts its own.
            do { try await sleep(Self.lifetime) } catch { return }
            store.dismissNotice(notice.id)
        }
    }
}
