import GrafttyProtocol
import SwiftUI

extension EnvironmentValues {
    @Entry var worktreeIdentitySize = SidebarWorktreeListStyle.artworkSize(isSidebar: true)
}

/// Reserve one leading artwork column for compact rows, including deletion records.
public struct SidebarWorktreeRowLayout<Identity: View, Content: View>: View {
    /// @spec LAYOUT-2.230
    /// While a Mac worktree appears in Recent, the application shall give its identity a 42 by 28 point slot that a wide drawing fills, start the row's text after that slot, and keep emoji and project icons at most 32 points.
    public static var identityWidth: CGFloat { SidebarWorktreeListStyle.artworkSize(isSidebar: true).width }
    public static var identityHeight: CGFloat { SidebarWorktreeListStyle.artworkSize(isSidebar: true).height }

    private let identity: Identity
    private let content: Content
    private let size: CGSize

    public init(isSidebar: Bool = true, @ViewBuilder identity: () -> Identity, @ViewBuilder content: () -> Content) {
        self.size = SidebarWorktreeListStyle.artworkSize(isSidebar: isSidebar)
        self.identity = identity()
        self.content = content()
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 8) {
            identity.frame(width: size.width, height: size.height)
            VStack(alignment: .leading, spacing: 1) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(macOS)
        .padding(.top, 6)
        #else
        .padding(.horizontal, SidebarWorktreeListStyle.contentInset)
        .padding(.vertical, 8)
        .frame(minHeight: SidebarWorktreeListStyle.minimumHeight, alignment: .top)
        #endif
    }
}

/// Keep each logo mounted while the stack expands. When it crowds the status
/// or its Git indicators, give the status the full width above the logos.
public struct SidebarWorkingLine<Logos: View, Status: View>: View {
    private let logos: Logos
    private let status: Status

    public init(@ViewBuilder logos: () -> Logos, @ViewBuilder status: () -> Status) {
        self.logos = logos()
        self.status = status()
    }

    public var body: some View {
        WorkingLineLayout {
            VStack { logos }
            VStack(alignment: .leading, spacing: 0) { status }
        }
    }
}

private struct WorkingLineLayout: Layout {
    private func measure(_ views: Subviews, width: CGFloat?) -> (size: CGSize, logos: CGRect, status: CGRect) {
        let logos = views[0].sizeThatFits(.unspecified)
        let gap: CGFloat = logos.width > 0 ? 6 : 0
        let available = width ?? (logos.width + gap + views[1].sizeThatFits(.unspecified).width)
        // Five expanded logos use 112 pt. Reserve their full width even
        // before hover so expansion cannot move them away from the pointer.
        let stacked = logos.width > 0 && available < 112 + 6 + 92
        let offset = stacked ? 0 : logos.width + gap
        let status = views[1].sizeThatFits(.init(width: max(0, available - offset), height: nil))
        let height = stacked ? status.height + 3 + logos.height : max(logos.height, status.height)
        return (CGSize(width: available, height: height),
                CGRect(origin: CGPoint(x: 0, y: stacked ? status.height + 3 : (height - logos.height) / 2), size: logos),
                CGRect(origin: CGPoint(x: offset, y: stacked ? 0 : (height - status.height) / 2), size: status))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(subviews, width: proposal.width.flatMap { $0.isFinite ? $0 : nil }).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = measure(subviews, width: bounds.width)
        for (index, frame) in [frames.logos, frames.status].enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  proposal: ProposedViewSize(frame.size))
        }
    }
}

/// @spec LAYOUT-2.211
/// While the Mac sidebar shows a Recent worktree on a connected host, the application shall display its artwork at full opacity.
public struct SidebarWorktreeRowIdentity: View {
    @Environment(\.worktreeIdentitySize) private var size
    public let identity: WorktreeIconIdentity
    public let project: SidebarProject
    public var imageData: Data?

    public init(identity: WorktreeIconIdentity, project: SidebarProject, imageData: Data? = nil) {
        self.identity = identity
        self.project = project
        self.imageData = imageData
    }

    public var body: some View {
        WorktreeIdentityView(identity: identity, project: project, imageData: imageData,
                             size: size.height, maxWidth: size.width)
    }
}

/// Section headings share an inset with the artwork below.
public struct WorktreeListSectionTitle: View {
    @Environment(\.colorScheme) private var colorScheme
    public enum Tone { case attention, standard(Color) }

    private let title: String
    private let count: Int?
    private let tone: Tone
    private let isCollapsed: Binding<Bool>?

    public init(_ title: String, count: Int? = nil, tone: Tone, isCollapsed: Binding<Bool>? = nil) {
        self.title = title
        self.count = count
        self.tone = tone
        self.isCollapsed = isCollapsed
    }

    public static func workingLabel(count: Int) -> String {
        "Working · \(count) \(count == 1 ? "worktree" : "worktrees")"
    }

    private var color: Color {
        switch tone {
        case .attention: return SidebarAttentionStyle.text(isDark: colorScheme == .dark)
        case .standard(let color): return color
        }
    }

    public var body: some View {
        Group {
            if let isCollapsed {
                Button { isCollapsed.wrappedValue.toggle() } label: {
                    HStack(spacing: 6) {
                        label
                        Spacer(minLength: 0)
                        Image(systemName: isCollapsed.wrappedValue ? "chevron.right" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .frame(minHeight: SidebarWorktreeListStyle.minimumHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isCollapsed.wrappedValue ? "Collapsed" : "Expanded")
            } else {
                HStack { label; Spacer(minLength: 0) }
            }
        }
        .foregroundStyle(color)
        .frame(minHeight: SidebarWorktreeListStyle.minimumHeight)
        .padding(.horizontal, SidebarWorktreeListStyle.contentInset)
        .accessibilityAddTraits(.isHeader)
    }

    private var label: some View {
        Text(count.map { "\(title) · \($0)" } ?? title)
            .font(.footnote.weight(.semibold))
    }
}
