import SwiftUI

/// Which chrome a Mac stage pane carries.
public enum StagePaneChrome {
    /// A split stage names each pane in a slim header. A lone pane has none:
    /// its Chat / Terminal switch is on its agent's card (LAYOUT-2.257).
    public static func showsHeader(paneCount: Int) -> Bool { paneCount > 1 }
}

/// Finished agents sit below the live tiles, collapsed until the user opens
/// the section (LAYOUT-2.262).
public enum AgentGalleryFinished {
    public static let expandedKey = "agentGallery.showsFinished"
    public static var rowHeight: CGFloat { 44 }

    public static func split<Tile>(_ tiles: [Tile], status: (Tile) -> AgentTileStatus) -> (active: [Tile], finished: [Tile]) {
        (tiles.filter { !status($0).isFinished }, tiles.filter { status($0).isFinished })
    }

    /// A finished agent with a result still to review keeps its card in view; the rest fold away (LAYOUT-2.276).
    public static func awaitingReview<Tile>(_ finished: [Tile], hasRequest: (Tile) -> Bool) -> (awaiting: [Tile], folded: [Tile]) {
        (finished.filter(hasRequest), finished.filter { !hasRequest($0) })
    }

    public static func title(count: Int) -> String { "Finished · \(count)" }
}

/// The disclosure row above a gallery's finished agents.
public struct AgentGalleryFinishedHeader: View {
    let count: Int
    @Binding var isExpanded: Bool
    let foreground: Color

    public init(count: Int, isExpanded: Binding<Bool>, foreground: Color) {
        self.count = count; _isExpanded = isExpanded; self.foreground = foreground
    }

    public var body: some View {
        Button { withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() } } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(AgentGalleryFinished.title(count: count)).font(.system(size: 11, weight: .semibold))
                    .worktreeHeaderWashText()
                Spacer(minLength: 0)
            }
            .foregroundStyle(foreground.opacity(0.55))
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Finished agents, \(count)")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }
}

/// The last tile in every gallery, for starting another agent in the worktree.
public struct AgentGalleryEmptyTile: View {
    let worktreePath: String
    let foreground: Color

    public init(worktreePath: String, foreground: Color) { self.worktreePath = worktreePath; self.foreground = foreground }

    /// Names the worktree the agent joins, by its folder.
    public static func title(worktreePath: String) -> String {
        let name = worktreePath.split(separator: "/").last.map(String.init) ?? ""
        return name.isEmpty ? "Add agent" : "Add agent to \(name)"
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: AgentCard.cornerRadius, style: .continuous)
        Label(Self.title(worktreePath: worktreePath), systemImage: "plus")
            .lineLimit(1).truncationMode(.middle)
            .worktreeHeaderWashText()
            .padding(.horizontal, 8)
            .font(.system(size: 12))
            .foregroundStyle(foreground.opacity(0.6))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { shape.strokeBorder(foreground.opacity(0.3), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])) }
            .contentShape(shape)
    }
}
