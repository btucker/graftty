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

public struct WorktreeQueueStatus: View {
    let row: WorktreePanes

    public init(_ row: WorktreePanes) { self.row = row }

    public var body: some View {
        if let blocker = row.sidebar?.queue?.blocker {
            VStack(alignment: .leading, spacing: 2) {
                Text(blocker.reason ?? "Manually blocked").lineLimit(2)
                if let date = blocker.lastChecked {
                    TimelineView(.periodic(from: .now, by: 60)) { tick in
                        let age = WorktreeActivitySections.ageText(since: date, now: tick.date)
                        Text(age == "now" ? "Last checked just now" : "Last checked \(age) ago")
                    }
                } else if blocker.interval != nil {
                    Text("First check pending")
                }
                if blocker.interval == nil { Text("No automatic checks") }
                if let failure = blocker.failure {
                    Text("Check failed · \(failure)").foregroundStyle(.orange).lineLimit(2)
                } else if let result = blocker.result {
                    Text(result).lineLimit(1)
                }
            }.font(.caption).foregroundStyle(.secondary)
        } else if row.sidebar?.queue == .archived && row.stats?.hasUncommittedChanges == true {
            Text("Local edits").font(.caption).foregroundStyle(.orange)
        }
    }
}
#endif
