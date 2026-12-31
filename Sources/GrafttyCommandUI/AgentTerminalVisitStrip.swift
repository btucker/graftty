import GrafttyProtocol
import SwiftUI

/// Says why one agent shows its terminal while the others show Chat, and leads
/// back. It takes its own row, so it never covers terminal output.
public struct AgentTerminalVisitStrip: View {
    private let visit: AgentTerminalVisit
    private let theme: GhosttyThemeColors
    private let onBack: () -> Void

    public init(visit: AgentTerminalVisit, theme: GhosttyThemeColors, onBack: @escaping () -> Void) {
        self.visit = visit
        self.theme = theme
        self.onBack = onBack
    }

    private var text: String {
        switch visit.reason {
        case .prompt, .chosen: "Answering in Terminal. Other agents stay in Chat."
        case .typing: "Chat is ready. Other agents are in Chat."
        }
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text(text).lineLimit(2).foregroundStyle(theme.foreground.opacity(0.7))
            Spacer(minLength: 0)
            Button("Back to Chat", action: onBack)
                .buttonStyle(.plain)
                .fontWeight(.medium)
                .foregroundStyle(theme.chatDisclosureForeground)
                .fixedSize()
                .accessibilityIdentifier("agent.terminalVisit.backToChat")
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(theme.background)
        .overlay(alignment: .bottom) { theme.foreground.opacity(0.08).frame(height: 1) }
    }
}
