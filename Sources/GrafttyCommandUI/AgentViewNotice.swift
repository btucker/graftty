import SwiftUI

/// Says that a change of mode covers every agent. It floats under the header
/// until the store dismisses it, and never takes a click or the keyboard.
public struct AgentViewNotice: View {
    private let store: AgentViewStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(store: AgentViewStore) { self.store = store }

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
    }
}
