import SwiftUI

/// The project above its search results, so each row can show only its own name.
public struct WorktreeSearchProjectTitle: View {
    private let name: String

    public init(_ name: String) { self.name = name }

    public var body: some View {
        Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Shown in place of the rows when a search matches no worktree.
public struct WorktreeSearchEmptyMessage: View {
    private let query: String

    public init(query: String) { self.query = query }

    static func text(for query: String) -> String { "No worktrees match “\(query)”" }

    public var body: some View {
        Text(verbatim: Self.text(for: query))
            .font(.callout)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24).padding(.horizontal, 12)
    }
}
