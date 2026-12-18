import Foundation
import GrafttyProtocol
#if canImport(SwiftUI)
import SwiftUI
#endif

public enum ArchiveFilter: String, CaseIterable, Hashable {
    case all = "All", merged = "Merged", open = "Open PR", edits = "Local edits", deleted = "Deleted"

    public func includes(pr: PRInfo.State?, dirty: Bool, deleted: Bool) -> Bool {
        switch self {
        case .all: true
        case .merged: pr == .merged
        case .open: pr == .open
        case .edits: dirty && !deleted
        case .deleted: deleted
        }
    }
}

extension WorktreeBlocker {
    var checkMessage: String? {
        if let failure { return "Check failed · \(failure)" }
        guard let result = result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty,
              result.caseInsensitiveCompare(reason ?? "") != .orderedSame else { return nil }
        return result
    }
}

#if canImport(SwiftUI)
/// Each project owns its disclosure and filter. Deleted records use their
/// main checkout's route, never the path of a different host's branch.
public struct WorktreeQueueSections<Row: View>: View {
    let sections: WorktreeActivitySections
    let color: Color
    let dirty: (MergedWorktreeRow) -> Bool
    let row: (MergedWorktreeRow) -> Row
    let branches: (MergedWorktreeRow) async -> [String]?
    let restore: (MergedWorktreeRow, String, String) -> Void
    @State private var blockedClosed = false
    @State private var archiveClosed = true
    @State private var filter = ArchiveFilter.all

    public init(sections: WorktreeActivitySections, color: Color,
                dirty: @escaping (MergedWorktreeRow) -> Bool = { $0.row.stats?.hasUncommittedChanges == true },
                @ViewBuilder row: @escaping (MergedWorktreeRow) -> Row,
                branches: @escaping (MergedWorktreeRow) async -> [String]?,
                restore: @escaping (MergedWorktreeRow, String, String) -> Void) {
        self.sections = sections
        self.color = color
        self.dirty = dirty
        self.row = row
        self.branches = branches
        self.restore = restore
    }

    public var body: some View {
        if !sections.blocked.isEmpty {
            WorktreeListSectionTitle("Blocked", count: sections.blocked.count,
                                     tone: .standard(color), isCollapsed: $blockedClosed)
            if !blockedClosed {
                ForEach(sections.blocked) { item in
                    row(item)
                }
            }
        }
        let total = sections.archived.count + sections.deleted.count
        if total > 0 || !sections.repositories.isEmpty {
            WorktreeListSectionTitle("Archive", count: total == 0 ? nil : total, tone: .standard(color), isCollapsed: $archiveClosed)
            if !archiveClosed {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(ArchiveFilter.allCases, id: \.self) { option in
                            Button { filter = option } label: {
                                Text(option.rawValue).font(.caption.weight(.medium)).fixedSize()
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background((filter == option ? Color.accentColor : color).opacity(filter == option ? 0.32 : 0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(filter == option ? .isSelected : [])
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 5)
                }
                let live = sections.archived.filter {
                    filter.includes(pr: $0.row.prBadge?.state, dirty: dirty($0), deleted: false)
                }
                let deleted = sections.deleted.filter { filter.includes(pr: $0.item.pr, dirty: false, deleted: true) }
                if live.isEmpty && deleted.isEmpty && filter != .all {
                    Text("No matches").font(.caption).foregroundStyle(color).padding(.horizontal, 8)
                }
                ForEach(live) { item in row(item) }
                ForEach(deleted) { record in
                    HStack {
                        Image(systemName: "trash").foregroundStyle(color)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.item.name).lineLimit(1).truncationMode(.middle)
                            if let state = record.item.pr {
                                Text("PR \(state.rawValue) at deletion").font(.caption).foregroundStyle(color)
                            }
                            Text([record.parent.showsHostLabel ? record.parent.hostLabel : nil,
                                  "Deleted", record.item.branch].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(color).lineLimit(1)
                        }
                        Spacer()
                        Button("Restore") { restore(record.parent, record.item.name, record.item.branch) }
                            .buttonStyle(.borderless).disabled(record.parent.availability != .reachable)
                            .accessibilityLabel("Restore \(record.item.branch)")
                    }.padding(8)
                }
                if filter == .all {
                    ForEach(sections.repositories) { parent in
                        OtherLocalBranches(parent: parent, mounts: sections.mounts(for: parent), load: branches, restore: restore)
                    }
                }
            }
        }
    }
}

/// Before Graftty retained deletion records, an unmounted branch alone
/// could not establish whether a worktree ever existed.
private struct OtherLocalBranches: View {
    let parent: MergedWorktreeRow
    let mounts: WorktreeActivitySections.Mounts
    let load: (MergedWorktreeRow) async -> [String]?
    let restore: (MergedWorktreeRow, String, String) -> Void
    @State private var expanded = false
    @State private var names: [String]?
    @State private var loading = false
    @State private var query = ""

    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            Label(parent.showsHostLabel ? "Other local branches · \(parent.hostLabel)" : "Other local branches",
                  systemImage: expanded ? "chevron.down" : "chevron.right")
                .font(.caption.weight(.medium)).padding(8)
        }.buttonStyle(.plain).disabled(parent.availability != .reachable)
        if expanded {
            VStack(alignment: .leading, spacing: 6) {
                if loading {
                    ProgressView().controlSize(.small)
                } else if let names {
                    let known = Set((parent.row.sidebar?.deletedWorktrees ?? []).map(\.branch))
                    let matches = names.filter { !known.contains($0) && (query.isEmpty || $0.localizedCaseInsensitiveContains(query)) }
                    TextField("Find a local branch", text: $query)
                    if matches.isEmpty { Text("No other matching branches").font(.caption) }
                    ForEach(matches.prefix(20), id: \.self) { branch in
                        Button {
                            restore(parent, WorktreeNameSanitizer.restoreName(branch, occupied: mounts.names), branch)
                        } label: {
                            Label(branch, systemImage: "plus").lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(.borderless)
                    }
                    if matches.count > 20 { Text("Showing 20 of \(matches.count) · Refine your search").font(.caption) }
                } else {
                    Text("Branches unavailable").font(.caption)
                }
            }
            .padding(.horizontal, 8)
            .task(id: mounts) {
                loading = true
                let result = await load(parent)
                guard !Task.isCancelled else { return }
                names = result
                loading = false
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var worktreeIdentitySize: CGSize?
}

/// The platform owns the row's buttons and context menu. The shared layout
/// keeps the waiting condition and latest check clear of the icon column.
public struct BlockedWorktreeCard<Identity: View, Heading: View, Details: View>: View {
    private let blocker: WorktreeBlocker
    private let isActive: Bool
    private let foreground: Color
    private let size: CGSize
    private let identity: Identity
    private let heading: Heading
    private let details: Details

    public init(blocker: WorktreeBlocker, isActive: Bool, foreground: Color,
                size: CGSize = CGSize(width: 42, height: 28),
                @ViewBuilder identity: () -> Identity, @ViewBuilder heading: () -> Heading,
                @ViewBuilder details: () -> Details) {
        self.blocker = blocker
        self.isActive = isActive
        self.foreground = foreground
        self.size = size
        self.identity = identity()
        self.heading = heading()
        self.details = details()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                identity.environment(\.worktreeIdentitySize, size)
                    .frame(width: size.width, height: size.height)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        // Leave room for a name even with a PR badge and trash button.
                        heading.frame(minWidth: 136, idealWidth: 136, maxWidth: .infinity, alignment: .leading)
                        checkBadge
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        heading.frame(maxWidth: .infinity, alignment: .leading)
                        checkBadge
                    }
                }
            }
            details
        }
        .foregroundStyle(foreground.opacity(0.82))
        .padding(.horizontal, 11).padding(.vertical, 9)
        .background(isActive ? foreground.opacity(0.14) : Color.black.opacity(0.12), in: shape)
        .background(foreground.opacity(0.04), in: shape)
        .overlay {
            shape.strokeBorder(foreground.opacity(isActive ? 0.28 : 0.18),
                               style: StrokeStyle(lineWidth: 1, dash: isActive ? [] : [4, 4]))
                .allowsHitTesting(false)
        }
    }

    private var checkBadge: some View {
        freshness
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .foregroundStyle(foreground.opacity(0.68))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(foreground.opacity(0.08), in: Capsule())
            .fixedSize()
    }

    @ViewBuilder
    private var freshness: some View {
        if blocker.interval == nil {
            Text("\(Image(systemName: "pause.fill")) Manual").accessibilityLabel("No automatic checks")
        } else if let date = blocker.lastChecked {
            TimelineView(.periodic(from: .now, by: 60)) { tick in
                let age = WorktreeActivitySections.ageText(since: date, now: tick.date)
                let label = age == "now" ? "now" : "\(age) ago"
                Text("\(Image(systemName: "arrow.clockwise")) \(label)")
                    .fixedSize()
                    .accessibilityLabel(age == "now" ? "Last checked just now" : "Last checked \(age) ago")
            }
        } else {
            Text("\(Image(systemName: "clock")) Pending").accessibilityLabel("First check pending")
        }
    }
}

public struct WorktreeQueueStatus: View {
    let row: WorktreePanes

    public init(_ row: WorktreePanes) { self.row = row }

    public var body: some View {
        if let blocker = row.sidebar?.queue?.blocker {
            VStack(alignment: .leading, spacing: 6) {
                Text(blocker.reason ?? "Manually blocked")
                    .font(.caption).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                if let message = blocker.checkMessage {
                    HStack(spacing: 6) {
                        Circle().frame(width: 5, height: 5).accessibilityHidden(true)
                        Text(message).lineLimit(1).help(message)
                    }
                    .font(.caption2)
                    .foregroundStyle(blocker.failure == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.orange))
                    .opacity(blocker.failure == nil ? 0.78 : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                }
            }
        } else if row.sidebar?.queue == .archived && row.stats?.hasUncommittedChanges == true {
            Text("Local edits").font(.caption).foregroundStyle(.orange)
        }
    }
}
#endif
