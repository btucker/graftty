import Foundation
import GrafttyProtocol
#if canImport(SwiftUI)
import SwiftUI
#endif

public enum ArchiveFilter: String, CaseIterable, Hashable, Sendable {
    case all = "All", merged = "Merged", open = "Open PR", edits = "Local edits", deleted = "Deleted"

    func includes(_ row: WorktreePanes, dirty: Bool) -> Bool {
        includes(pr: row.prBadge?.state, dirty: dirty, deleted: row.state == .stale)
    }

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

/// Which queue sections a project has open. Its owner holds it so keyboard
/// stepping can skip rows the sidebar isn't showing.
public struct WorktreeQueueDisclosure: Equatable, Sendable {
    public var blockedClosed = false
    public var archiveClosed = true
    public var filter = ArchiveFilter.all

    public init() {}
}

extension [String: WorktreeQueueDisclosure] {
    /// A project's disclosure, at its defaults until changed. Bindable,
    /// unlike the `default:` subscript.
    public subscript(project id: String) -> WorktreeQueueDisclosure {
        get { self[id] ?? .init() }
        set { self[id] = newValue }
    }

    /// The entry of the project shown for `selected`, which briefly holds a
    /// member ID while a report opens. The others reset.
    public func keeping(selected: String?, in merged: SidebarMergedRows) -> Self {
        let shown = merged.selectedProjectID(for: selected)
        return filter { $0.key == shown }
    }
}

extension DeletedWorktree {
    func archiveSubtitle(host: String?) -> String {
        [host, "Deleted", branch == name ? nil : branch].compactMap { $0 }.joined(separator: " · ")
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
    let isSidebar: Bool
    let color: Color
    let dirty: (MergedWorktreeRow) -> Bool
    let row: (MergedWorktreeRow) -> Row
    let branches: (MergedWorktreeRow) async -> [String]?
    let restore: (MergedWorktreeRow, String, String) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var disclosure: WorktreeQueueDisclosure

    public init(sections: WorktreeActivitySections, color: Color, isSidebar: Bool = true,
                disclosure: Binding<WorktreeQueueDisclosure>,
                dirty: @escaping (MergedWorktreeRow) -> Bool = { $0.row.stats?.hasUncommittedChanges == true },
                @ViewBuilder row: @escaping (MergedWorktreeRow) -> Row,
                branches: @escaping (MergedWorktreeRow) async -> [String]?,
                restore: @escaping (MergedWorktreeRow, String, String) -> Void) {
        self.isSidebar = isSidebar
        self.sections = sections
        self.color = color
        self._disclosure = disclosure
        self.dirty = dirty
        self.row = row
        self.branches = branches
        self.restore = restore
    }

    public var body: some View {
        if !sections.blocked.isEmpty {
            WorktreeListSectionTitle("Blocked", count: sections.blocked.count,
                                     tone: .standard(color), isCollapsed: $disclosure.blockedClosed)
            if !disclosure.blockedClosed {
                ForEach(sections.blocked) { item in
                    row(item)
                }
            }
        }
        let total = sections.archived.count + sections.deleted.count
        if total > 0 || !sections.repositories.isEmpty {
            WorktreeListSectionTitle("Archive", count: total == 0 ? nil : total, tone: .standard(color), isCollapsed: $disclosure.archiveClosed)
            if !disclosure.archiveClosed {
                HStack {
                    Picker("Filter archive", selection: $disclosure.filter) {
                        ForEach(ArchiveFilter.allCases, id: \.self) { option in
                            Text(option == .all ? "All worktrees" : option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, SidebarWorktreeListStyle.contentInset)
                let archived = sections.archived.filter { disclosure.filter.includes($0.row, dirty: dirty($0)) }
                let deleted = sections.deleted.filter { disclosure.filter.includes(pr: $0.item.pr, dirty: false, deleted: true) }
                if archived.isEmpty && deleted.isEmpty && disclosure.filter != .all {
                    Text("No matches").font(.caption).foregroundStyle(color).padding(.horizontal, 8)
                }
                ForEach(archived) { item in row(item) }
                ForEach(deleted) { record in
                    let item = record.item
                    let host = record.parent.showsHostLabel ? record.parent.hostLabel : nil
                    SidebarWorktreeRowLayout(isSidebar: isSidebar) {
                        Image(systemName: "trash").foregroundStyle(color)
                    } content: {
                        let layout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                            : AnyLayout(HStackLayout(spacing: 6))
                        layout {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                    .truncationMode(.middle)
                                if let state = item.pr {
                                    Text("PR \(state.rawValue) at deletion").font(.caption).foregroundStyle(color)
                                }
                                Text(item.archiveSubtitle(host: host))
                                    .font(.caption).foregroundStyle(color)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                            }
                            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                            Button("Restore") { restore(record.parent, item.name, item.branch) }
                                .font(.caption.weight(.medium))
                                .buttonStyle(.borderless)
                                .fixedSize()
                                .disabled(record.parent.availability != .reachable)
                                .accessibilityLabel("Restore \(item.branch)")
                        }
                    }
                    #if os(macOS)
                    .padding(.horizontal, SidebarWorktreeListStyle.contentInset)
                    .padding(.bottom, 6)
                    #endif
                }
                if disclosure.filter == .all {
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

/// Check freshness stays with the name. The condition and any result share the text column.
public struct BlockedWorktreeCard<Identity: View, Heading: View, Details: View>: View {
    private let blocker: WorktreeBlocker
    private let isSidebar: Bool
    private let isActive: Bool
    private let foreground: Color
    private let identity: Identity
    private let heading: Heading
    private let details: Details

    public init(blocker: WorktreeBlocker, isSidebar: Bool = true, isActive: Bool, foreground: Color,
                @ViewBuilder identity: () -> Identity, @ViewBuilder heading: () -> Heading,
                @ViewBuilder details: () -> Details) {
        self.blocker = blocker
        self.isSidebar = isSidebar
        self.isActive = isActive
        self.foreground = foreground
        self.identity = identity()
        self.heading = heading()
        self.details = details()
    }

    public var body: some View {
        SidebarWorktreeRowLayout(isSidebar: isSidebar) {
            identity
        } content: {
            if blocker.interval == nil && blocker.reason == nil {
                heading
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        heading.frame(minWidth: 64, maxWidth: .infinity, alignment: .leading)
                        checkBadge
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        heading.frame(maxWidth: .infinity, alignment: .leading)
                        checkBadge
                    }
                }
            }
            details.foregroundStyle(foreground.opacity(0.68))
        }
        #if os(macOS)
        .padding(.horizontal, SidebarWorktreeListStyle.contentInset)
        .padding(.bottom, 6)
        #endif
        .background(isActive ? foreground.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }

    private var checkBadge: some View {
        freshness
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .foregroundStyle(foreground.opacity(0.68))
            .padding(.horizontal, 5).padding(.vertical, 2)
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
                Text("\(Image(systemName: "arrow.clockwise")) \(age)")
                    .fixedSize()
                    .accessibilityLabel(age == "now" ? "Last checked just now" : "Last checked \(age) ago")
            }
        } else {
            Text("\(Image(systemName: "clock")) Pending").accessibilityLabel("First check pending")
        }
    }
}

public struct WorktreeQueueStatus: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: WorktreePanes

    public init(_ row: WorktreePanes) { self.row = row }

    public var body: some View {
        if let blocker = row.sidebar?.queue?.blocker {
            let reason = blocker.reason ?? (blocker.interval == nil ? "Paused manually" : "Waiting for a check")
            VStack(alignment: .leading, spacing: 1) {
                Text(reason).font(.caption).help(reason)
                if let message = blocker.checkMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(blocker.failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .help(message)
                }
            }
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if row.sidebar?.queue == .archived && row.stats?.hasUncommittedChanges == true {
            Text("Local edits").font(.caption).foregroundStyle(.orange)
        }
    }
}
#endif
