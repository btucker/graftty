#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// Dedicated iPhone Home screen implementing the C+D Project-Grouped Two-Speed
/// Hub, Top Project Dock, inline 2-tap quick answers, persistent snooze, and
/// Home / Working bottom tabs (IOS-13.23, IOS-13.24, IOS-13.46, IOS-13.47, IOS-13.48).
struct MobileHomeHubView<PendingCreationContent: View>: View {
    enum Tab: Hashable {
        case home
        case working
    }

    struct WorkingAgentItem: Identifiable {
        let id: String
        let item: SidebarActivityItem
        let worktree: WorktreePanes
    }

    struct DecisionSheetTarget: Identifiable, Equatable {
        let host: Host
        let itemID: String
        let occurrence: SidebarAttentionOccurrence?
        var preview: MobileHomePreviewReference?
        var id: String {
            "\(host.id.uuidString):\(itemID):\(occurrence?.text ?? ""):\(occurrence?.timestamp?.timeIntervalSinceReferenceDate ?? 0)"
        }
    }

    private struct ExpandedDecision: Equatable {
        let itemID: String
        let occurrence: SidebarAttentionOccurrence?
    }

    let projection: SidebarListProjection
    let projects: [SidebarProject]
    let icons: [String: Data]
    let needingYou: [MergedWorktreeRow]
    let approvals: [HostApprovalsModel.Entry]
    let onOpenApproval: (HostApprovalsModel.Entry) -> Void
    let workingAgents: [WorkingAgentItem]
    let projectWorkingCounts: [String: Int]
    let listEditMode: EditMode
    let orderMutationInFlight: Bool
    @Binding var isTouchingList: Bool

    let hostForWorktree: (WorktreePanes) -> Host?
    let confirmedPreviewFilename: (Host, SidebarWorktreeContext) -> String?
    let reportPopover: (WorktreePanes, SidebarWorktreeContext) -> ReportPopover
    let onOpenAsk: (MobileHomeDecisionItem) -> Void
    let onOpenTerminal: (MobileHomeDecisionItem) -> Void
    /// Opens the agent of the closed sheet, in its terminal or following the mode.
    let onOpenFromSheet: (MobileHomeDecisionItem, _ inTerminal: Bool) -> Void
    let onExplainAsk: (MobileHomeDecisionItem) -> Void
    let onDismissWorktree: (WorktreePanes) -> Void
    let onOpenWorktree: (WorktreePanes) -> Void
    let onOpenWorkingAgent: (WorkingAgentItem) -> Void
    let onMoveProject: (String, String, Bool) -> Void
    @ViewBuilder let pendingCreationRows: () -> PendingCreationContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var snoozeStore: MobileDecisionSnoozeStore
    @State private var activeTab: Tab = .home
    @State private var speedFilter: MobileHomeSpeedFilter = .all
    @State private var expandedDecision: ExpandedDecision?
    @State private var expandedNoiseProjects: Set<String> = []
    @State private var activeSheet: DecisionSheetTarget?
    /// What the sheet opens once it has closed.
    @State private var pendingOpen: (item: MobileHomeDecisionItem, inTerminal: Bool)?
    @State private var sentOccurrenceKeys: Set<String> = []
    @State private var clockNow: Date = .now
    @State private var heldHub: MobileHomeHub?
    @State private var statusBanner: String?
    @State private var statusBannerTask: Task<Void, Never>?

    init(
        projection: SidebarListProjection,
        projects: [SidebarProject],
        icons: [String: Data],
        needingYou: [MergedWorktreeRow],
        approvals: [HostApprovalsModel.Entry],
        onOpenApproval: @escaping (HostApprovalsModel.Entry) -> Void,
        workingAgents: [WorkingAgentItem],
        projectWorkingCounts: [String: Int],
        snoozeStore: MobileDecisionSnoozeStore? = nil,
        listEditMode: EditMode,
        orderMutationInFlight: Bool,
        isTouchingList: Binding<Bool>,
        hostForWorktree: @escaping (WorktreePanes) -> Host?,
        confirmedPreviewFilename: @escaping (Host, SidebarWorktreeContext) -> String?,
        reportPopover: @escaping (WorktreePanes, SidebarWorktreeContext) -> ReportPopover,
        onOpenAsk: @escaping (MobileHomeDecisionItem) -> Void,
        onOpenTerminal: @escaping (MobileHomeDecisionItem) -> Void,
        onOpenFromSheet: @escaping (MobileHomeDecisionItem, _ inTerminal: Bool) -> Void,
        onExplainAsk: @escaping (MobileHomeDecisionItem) -> Void,
        onDismissWorktree: @escaping (WorktreePanes) -> Void,
        onOpenWorktree: @escaping (WorktreePanes) -> Void,
        onOpenWorkingAgent: @escaping (WorkingAgentItem) -> Void,
        onMoveProject: @escaping (String, String, Bool) -> Void,
        @ViewBuilder pendingCreationRows: @escaping () -> PendingCreationContent
    ) {
        self.projection = projection
        self.projects = projects
        self.icons = icons
        self.needingYou = needingYou
        self.approvals = approvals
        self.onOpenApproval = onOpenApproval
        self.workingAgents = workingAgents
        self.projectWorkingCounts = projectWorkingCounts
        self._snoozeStore = State(initialValue: snoozeStore ?? MobileDecisionSnoozeStore())
        self.listEditMode = listEditMode
        self.orderMutationInFlight = orderMutationInFlight
        self._isTouchingList = isTouchingList
        self.hostForWorktree = hostForWorktree
        self.confirmedPreviewFilename = confirmedPreviewFilename
        self.reportPopover = reportPopover
        self.onOpenAsk = onOpenAsk
        self.onOpenTerminal = onOpenTerminal
        self.onOpenFromSheet = onOpenFromSheet
        self.onExplainAsk = onExplainAsk
        self.onDismissWorktree = onDismissWorktree
        self.onOpenWorktree = onOpenWorktree
        self.onOpenWorkingAgent = onOpenWorkingAgent
        self.onMoveProject = onMoveProject
        self.pendingCreationRows = pendingCreationRows
    }

    private func buildHub() -> MobileHomeHub {
        // Observe snooze version so snoozing updates immediately.
        _ = snoozeStore.version
        return MobileHomeHub.build(
            projection: projection,
            needingYou: needingYou,
            workingCounts: projectWorkingCounts,
            snoozeStore: snoozeStore,
            confirmedPreviewFilename: { context in
                guard let host = hostForWorktree(context.worktree) else { return nil }
                return confirmedPreviewFilename(host, context)
            },
            filter: speedFilter,
            now: clockNow
        )
    }

    private func occurrenceKey(for item: MobileHomeDecisionItem) -> String {
        let occ = item.context.questionOccurrence
        return "\(item.id):\(occ?.text ?? ""):\(occ?.timestamp?.timeIntervalSinceReferenceDate ?? 0)"
    }

    private func resolvedSheetItem(in hub: MobileHomeHub) -> MobileHomeDecisionItem? {
        guard let target = activeSheet,
              let item = hub.allLiveItemsByID[target.itemID],
              item.context.questionOccurrence == target.occurrence else {
            return nil
        }
        return item
    }

    private var isHoldingHub: Bool { isTouchingList || expandedDecision != nil }

    var body: some View {
        let liveHub = listEditMode.isEditing ? nil : buildHub()
        let currentHub = isHoldingHub ? (heldHub ?? liveHub) : liveHub
        let sheetItem = liveHub.flatMap(resolvedSheetItem(in:))
        VStack(spacing: 0) {
            Group {
                if listEditMode.isEditing {
                    reorderProjectsList
                } else if activeTab == .working {
                    workingTabView
                } else if let currentHub {
                    homeTabView(currentHub)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !listEditMode.isEditing {
                bottomTabBar(waitingCount: (currentHub?.allLiveCount ?? 0) + approvals.count)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityElement(children: .contain)
        .overlay(alignment: .bottom) {
            if let statusBanner {
                Text(statusBanner)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.primary.opacity(0.92), in: Capsule())
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let pending = pendingOpen {
                pendingOpen = nil
                onOpenFromSheet(pending.item, pending.inTerminal)
            }
        }) { target in
            if let item = sheetItem, let preview = target.preview {
                MobileHomeAttachmentSheet(host: target.host, context: item.context, reference: preview)
            } else if let item = sheetItem {
                MobileHomeDecisionSheet(
                    host: target.host,
                    item: item,
                    alreadySent: sentOccurrenceKeys.contains(occurrenceKey(for: item)),
                    onClose: { activeSheet = nil },
                    onAnswered: { label in
                        sentOccurrenceKeys.insert(occurrenceKey(for: item))
                        clearExpandedIfMatching(item)
                        activeSheet = nil
                        showBanner("Sent “\(label)” to \(item.row.row.displayName)")
                    },
                    onSnooze: { duration in
                        snoozeStore.snooze(item.context, duration: duration, now: clockNow)
                        clearExpandedIfMatching(item)
                        activeSheet = nil
                        showBanner("Snoozed \(item.row.row.displayName)")
                    },
                    onOpen: { inTerminal in
                        pendingOpen = (item, inTerminal)
                        activeSheet = nil
                    }
                )
                .id(target.id)
            }
        }
        .onChange(of: isHoldingHub) { _, holding in
            heldHub = holding ? buildHub() : nil
        }
        .onChange(of: snoozeStore.version) { _, _ in
            if isHoldingHub { heldHub = buildHub() }
        }
        .onChange(of: speedFilter) { _, _ in
            if isHoldingHub { heldHub = buildHub() }
        }
        .onChange(of: activeSheet != nil && sheetItem == nil) { _, stale in
            if stale {
                activeSheet = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                let now = Date.now
                clockNow = now
                snoozeStore.pruneExpired(now: now)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                let now = Date.now
                clockNow = now
                snoozeStore.pruneExpired(now: now)
            }
        }
        .onDisappear {
            statusBannerTask?.cancel()
        }
    }

    private func clearExpandedIfMatching(_ item: MobileHomeDecisionItem) {
        if expandedDecision?.itemID == item.id {
            expandedDecision = nil
        }
    }

    // MARK: - Home Tab

    private func homeTabView(_ hub: MobileHomeHub) -> some View {
        List {
            HostApprovalRows(entries: approvals, onOpen: onOpenApproval)
            pendingCreationRows()

            if !projects.isEmpty {
                topProjectDock(hub)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 4, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            if hub.allLiveCount > 0 || speedFilter != .all {
                speedFilterStrip(hub)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 6, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            if hub.projects.isEmpty && speedFilter != .all {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Nothing waiting in \(speedFilter.label)")
                        .font(.subheadline.weight(.semibold))
                    Button("Show All") { speedFilter = .all }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                ForEach(hub.projects) { group in
                    projectCard(group)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ListTouchTracker(isTouching: $isTouchingList))
    }

    // MARK: - Top Project Dock

    @ViewBuilder
    private func topProjectDock(_ hub: MobileHomeHub) -> some View {
        let row = HStack(spacing: 12) {
            ForEach(projects) { project in
                let liveCount = hub.liveCountsByProject[project.id, default: 0]
                let workingCount = projectWorkingCounts[project.id, default: 0]
                NavigationLink(value: ProjectStep(project: project)) {
                    VStack(spacing: 5) {
                        ProjectIdentityView(project: project, imageData: icons[project.id], size: 44)
                            .overlay(alignment: .topTrailing) {
                                if liveCount > 0 {
                                    Text("\(liveCount)")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .frame(minWidth: 18, minHeight: 18)
                                        .background(SidebarAttentionStyle.text(isDark: colorScheme == .dark), in: Capsule())
                                        .offset(x: 6, y: -5)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if workingCount > 0 {
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 10, height: 10)
                                        .overlay(Circle().stroke(Color(uiColor: .systemGroupedBackground), lineWidth: 2))
                                        .offset(x: 2, y: 2)
                                }
                            }
                        Text(project.name)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 60)
                    }
                    .frame(minWidth: 56, minHeight: 62)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to \(project.name)")
                .accessibilityValue("\(liveCount) waiting, \(workingCount) working")
                .accessibilityIdentifier("home.projectDock.\(project.id)")
            }
            if projects.count <= 5 { Spacer(minLength: 0) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)

        if projects.count <= 5 {
            row
        } else {
            ScrollView(.horizontal, showsIndicators: false) { row }
                .accessibilityElement(children: .contain)
        }
    }

    // MARK: - Speed Filter Strip

    private func speedFilterStrip(_ hub: MobileHomeHub) -> some View {
        HStack(spacing: 8) {
            filterPill(.all, count: hub.allLiveCount, icon: nil, tint: nil)
            filterPill(.quick, count: hub.quickCount, icon: "bolt.fill", tint: SidebarAttentionStyle.text(isDark: colorScheme == .dark))
            if hub.previewCount > 0 || speedFilter == .preview {
                filterPill(.preview, count: hub.previewCount, icon: "doc.richtext", tint: .purple)
            }
            filterPill(.terminal, count: hub.terminalCount, icon: "terminal", tint: nil)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }

    private func filterPill(_ filter: MobileHomeSpeedFilter, count: Int, icon: String?, tint: Color?) -> some View {
        let selected = speedFilter == filter
        let activeBackground = tint ?? Color.primary
        return Button {
            withAnimation(.snappy(duration: 0.18)) { speedFilter = filter }
        } label: {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(filter.label)
                    .font(.footnote.weight(.semibold))
                Text("\(count)")
                    .font(.caption.weight(.semibold))
                    .opacity(0.75)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? (tint != nil ? Color.white : Color(uiColor: .systemBackground)) : Color.primary)
            .background(selected ? activeBackground : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(selected ? 0 : 0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("home.speedFilter.\(filter.rawValue)")
    }

    // MARK: - Project Card

    private func projectCard(_ group: MobileHomeProjectGroup) -> some View {
        let summary = projectSummary(group)
        let showsNoise = expandedNoiseProjects.contains(group.project.id)
        return VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: ProjectStep(project: group.project)) {
                HStack(spacing: 10) {
                    ProjectIdentityView(project: group.project, imageData: icons[group.project.id], size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.project.name)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if group.workingCount > 0 {
                        SidebarActivityBadge(group.workingCount, kind: .working)
                    }
                    if group.liveDecisionCount > 0 {
                        SidebarActivityBadge(group.liveDecisionCount)
                    }
                }
                .padding(.leading, 13)
                .padding(.vertical, 11)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .padding(.trailing, 13)
            .buttonStyle(.plain)
            .accessibilityLabel(group.project.name)
            .accessibilityValue(summary)

            if !group.quickItems.isEmpty {
                tierHeader("Ready to decide", count: group.quickItems.count, isAttention: true)
                ForEach(group.quickItems) { item in
                    Divider().padding(.leading, 13)
                    quickDecisionRow(item)
                }
            }

            if !group.terminalItems.isEmpty {
                tierHeader("Needs terminal", count: group.terminalItems.count, isAttention: false)
                ForEach(group.terminalItems) { item in
                    Divider().padding(.leading, 13)
                    terminalDecisionRow(item)
                }
            }

            if group.hasFoldedNoise && speedFilter == .all {
                Divider()
                projectNoiseFooter(group, expanded: showsNoise)
                if showsNoise {
                    ForEach(group.overflowItems) { item in
                        Divider().padding(.leading, 13)
                        if item.tier == .readyToDecide {
                            quickDecisionRow(item)
                        } else {
                            terminalDecisionRow(item)
                        }
                    }
                    ForEach(group.staleRows) { row in
                        Divider().padding(.leading, 13)
                        foldedRow(row, label: "Older")
                    }
                    ForEach(group.noticeRows) { row in
                        Divider().padding(.leading, 13)
                        foldedRow(row, label: "Update")
                    }
                }
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }

    private func projectSummary(_ group: MobileHomeProjectGroup) -> String {
        var parts: [String] = []
        if group.totalQuickCount > 0 { parts.append("\(group.totalQuickCount) quick") }
        if group.totalTerminalCount > 0 { parts.append("\(group.totalTerminalCount) terminal") }
        if parts.isEmpty {
            if let status = group.project.ownerSubtitle(localDeviceID: nil) { return status }
            return "All clear"
        }
        return parts.joined(separator: " · ")
    }

    private func tierHeader(_ title: String, count: Int, isAttention: Bool) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(isAttention ? SidebarAttentionStyle.text(isDark: colorScheme == .dark) : .secondary)
            Spacer()
            Text("\(count)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.025))
    }

    // MARK: - Quick Decision Row

    @ViewBuilder
    private func quickDecisionRow(_ item: MobileHomeDecisionItem) -> some View {
        let wt = item.row.row
        let report = reportPopover(wt, item.context)
        let key = ExpandedDecision(itemID: item.id, occurrence: item.context.questionOccurrence)
        let isExpanded = expandedDecision == key && item.hasInlineChoices
        let isSent = sentOccurrenceKeys.contains(occurrenceKey(for: item))

        VStack(alignment: .leading, spacing: 6) {
            rowHeader(item, report: report)

            if let preview = item.previewReference {
                let host = hostForWorktree(wt)
                MobileHomePreviewDecision(question: item.card.question, preview: preview,
                    canPreview: host != nil, openDecision: { openDecisionSheet(for: item) },
                    openPreview: {
                        guard let host else { return }
                        activeSheet = DecisionSheetTarget(host: host, itemID: item.id,
                            occurrence: item.context.questionOccurrence, preview: preview)
                    })
            } else {
                // Keep tap-to-expand/open scoped to the question button so taps inside
                // InlineQuickDecisionComposer (TextField, Menu, disabled Send) never collapse it.
                Button {
                    activateQuickDecision(item, key: key)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.card.question)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(isExpanded ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                        if !isExpanded {
                            let suggested = item.context.questionOptions.first { $0.suggested == true }?.label
                            Label(
                                isSent ? "Sent · waiting for agent"
                                    : (suggested.map { "\(item.context.questionOptions.count) choices · \($0)" }
                                       ?? "\(item.context.questionOptions.count) choices · tap to decide"),
                                systemImage: isSent ? "checkmark.circle.fill" : "bolt.fill"
                            )
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .foregroundStyle(isSent ? Color.secondary : SidebarAttentionStyle.text(isDark: colorScheme == .dark))
                            .background(
                                (isSent ? Color.secondary : SidebarAttentionStyle.text(isDark: colorScheme == .dark)).opacity(0.12),
                                in: Capsule()
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.card.question)
            }

            if isExpanded {
                InlineQuickDecisionComposer(
                    item: item,
                    alreadySent: isSent,
                    onAnswered: { label in
                        sentOccurrenceKeys.insert(occurrenceKey(for: item))
                        expandedDecision = nil
                        showBanner("Sent “\(label)” to \(wt.displayName)")
                    },
                    onSnooze: { duration in
                        snoozeStore.snooze(item.context, duration: duration, now: clockNow)
                        expandedDecision = nil
                        showBanner("Snoozed \(wt.displayName)")
                    },
                    onOpen: { onOpenAsk(item) }
                )
                .id(occurrenceKey(for: item))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(report)
        .contextMenu { decisionContextMenu(item, report: report) }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show report") { report.isPresented = true }
    }

    private func activateQuickDecision(_ item: MobileHomeDecisionItem, key: ExpandedDecision) {
        if item.hasInlineChoices {
            withAnimation(.snappy(duration: 0.2)) {
                expandedDecision = expandedDecision == key ? nil : key
            }
        } else {
            openDecisionSheet(for: item)
        }
    }

    // MARK: - Terminal Decision Row

    private func terminalDecisionRow(_ item: MobileHomeDecisionItem) -> some View {
        let wt = item.row.row
        let report = reportPopover(wt, item.context)
        return VStack(alignment: .leading, spacing: 5) {
            rowHeader(item, report: report)
            Button {
                onOpenTerminal(item)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.card.question)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Label("Open terminal", systemImage: "terminal")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.card.question)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(report)
        .contextMenu { decisionContextMenu(item, report: report) }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show report") { report.isPresented = true }
    }

    private func rowHeader(_ item: MobileHomeDecisionItem, report: ReportPopover) -> some View {
        let wt = item.row.row
        let hostText = SidebarMergedRows.hostText(item.row, isLocal: false)
        return HStack(spacing: 6) {
            if let emoji = wt.effectiveEmoji, !emoji.isEmpty {
                Text(emoji).font(.caption)
            }
            Text(wt.displayName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityAction(named: "Show report") { report.isPresented = true }
            if let hostText {
                Text(hostText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            if item.isPinned {
                Text("Pinned")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
            Spacer(minLength: 4)
            if let ageDate = item.ageDate {
                TimelineView(.periodic(from: .now, by: 60)) { timeline in
                    Text(WorktreeActivitySections.ageText(since: ageDate, now: timeline.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func decisionContextMenu(_ item: MobileHomeDecisionItem, report: ReportPopover) -> some View {
        Button("Show Report", systemImage: "doc.text") { report.isPresented = true }
        Button("Explain more", systemImage: "text.bubble") { onExplainAsk(item) }
        Menu("Snooze", systemImage: "clock") {
            ForEach(MobileDecisionSnoozeStore.Duration.allCases, id: \.self) { duration in
                Button(duration.label) {
                    snoozeStore.snooze(item.context, duration: duration, now: clockNow)
                    clearExpandedIfMatching(item)
                    showBanner("Snoozed \(item.row.row.displayName)")
                }
            }
        }
        Button("Dismiss request", systemImage: "bell.slash", role: .destructive) {
            clearExpandedIfMatching(item)
            onDismissWorktree(item.row.row)
        }
    }

    // MARK: - Folded Noise Footer (Overflow, Older & Updates)

    private func projectNoiseFooter(_ group: MobileHomeProjectGroup, expanded: Bool) -> some View {
        let parts: [String] = [
            group.overflowCount > 0 ? "+\(group.overflowCount) more" : nil,
            group.staleRows.isEmpty ? nil : "\(group.staleRows.count) older",
            group.noticeRows.isEmpty ? nil : (group.noticeRows.count == 1 ? "1 update" : "\(group.noticeRows.count) updates"),
        ].compactMap { $0 }
        let label = parts.joined(separator: " · ")

        return HStack(spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    if expanded {
                        expandedNoiseProjects.remove(group.project.id)
                    } else {
                        expandedNoiseProjects.insert(group.project.id)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)

            Spacer(minLength: 4)

            if group.hasClearableNoise {
                Button("Clear") {
                    for row in group.staleRows + group.noticeRows {
                        onDismissWorktree(row.row)
                    }
                    if group.overflowItems.isEmpty {
                        expandedNoiseProjects.remove(group.project.id)
                    }
                    showBanner("Cleared \(group.project.name) updates")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.02))
    }

    private func foldedRow(_ row: MergedWorktreeRow, label: String) -> some View {
        let wt = row.row
        let context = projection.context(for: wt)
        let hostText = SidebarMergedRows.hostText(row, isLocal: false)
        let report = reportPopover(wt, context)
        let status = SidebarRowStatus.resolve(context: context, worktree: wt, isCached: row.availability == .wakeable)
        let summaryText: String = switch status {
        case .question(let text, _), .notification(let text, _), .working(let text), .whereWeAre(let text, _): text
        case .none: wt.displayBranch
        }
        return Button {
            if let card = AttentionAskCard(context: context) {
                let item = MobileHomeDecisionItem(row: row, context: context, card: card,
                    tier: .needsTerminal, isPinned: false, ageDate: nil, previewReference: nil)
                onOpenAsk(item)
            } else {
                onOpenWorktree(wt)
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(wt.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let hostText {
                        Text(hostText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(-1)
                    }
                    Text(label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let date = WorktreeActivitySections.rowDate(wt, context: context) {
                        TimelineView(.periodic(from: .now, by: 60)) { timeline in
                            Text(WorktreeActivitySections.ageText(since: date, now: timeline.date))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize()
                    }
                }
                Text(summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(report)
        .contextMenu {
            Button("Show Report", systemImage: "doc.text") { report.isPresented = true }
            Button("Dismiss request", systemImage: "bell.slash", role: .destructive) { onDismissWorktree(wt) }
        }
    }

    // MARK: - Working Tab

    private var workingTabView: some View {
        List {
            pendingCreationRows()
            if workingAgents.isEmpty {
                ContentUnavailableView {
                    Label("No working agents", systemImage: "moon.zzz")
                } description: {
                    Text("Running agents across your projects will appear here.")
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(workingAgents) { agent in
                        let source = [agent.item.projectName, agent.item.worktreeName, agent.worktree.origin?.deviceLabel]
                            .compactMap { $0 }.joined(separator: " · ")
                        Button { onOpenWorkingAgent(agent) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(agent.item.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(source)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(agent.item.title)
                        .accessibilityValue(source)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                } header: {
                    Text("Working · \(workingAgents.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ListTouchTracker(isTouching: $isTouchingList))
    }

    // MARK: - Reorder Projects (Edit Mode)

    private var reorderProjectsList: some View {
        List {
            Section("Reorder projects") {
                ForEach(projects) { project in
                    HStack(spacing: 10) {
                        ProjectIdentityView(project: project, imageData: icons[project.id])
                        Text(project.name)
                        Spacer()
                    }
                }
                .onMove { offsets, destination in
                    guard let source = offsets.first, source != destination, source + 1 != destination else { return }
                    let target = destination > source ? destination - 1 : destination
                    guard projects.indices.contains(target) else { return }
                    onMoveProject(projects[source].id, projects[target].id, destination > source)
                }
                .moveDisabled(orderMutationInFlight)
            }
        }
    }

    // MARK: - Bottom Tab Bar

    private func bottomTabBar(waitingCount: Int) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                tabButton(
                    tab: .home,
                    title: "Home",
                    systemImage: activeTab == .home ? "square.grid.2x2.fill" : "square.grid.2x2",
                    badge: waitingCount > 0 ? "\(waitingCount)" : nil,
                    badgeColor: SidebarAttentionStyle.text(isDark: colorScheme == .dark)
                )
                tabButton(
                    tab: .working,
                    title: workingAgents.isEmpty ? "Working" : "Working · \(workingAgents.count)",
                    systemImage: activeTab == .working ? "bolt.circle.fill" : "bolt.circle",
                    badge: nil,
                    badgeColor: .accentColor
                )
            }
            .padding(.top, 6)
            .padding(.bottom, 6)
        }
        .background(.bar)
    }

    private func tabButton(tab: Tab, title: String, systemImage: String, badge: String?, badgeColor: Color) -> some View {
        let selected = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .overlay(alignment: .topTrailing) {
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(badgeColor, in: Capsule())
                                .offset(x: 12, y: -5)
                        }
                    }
                Text(title)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(tab == .home ? "home.tab.home" : "home.tab.working")
    }

    // MARK: - Helpers

    private func openDecisionSheet(for item: MobileHomeDecisionItem) {
        guard let host = hostForWorktree(item.row.row),
              item.context.questionIsStoppedTurn,
              item.context.questionPaneID != nil,
              item.context.questionOccurrence != nil else {
            onOpenAsk(item)
            return
        }
        activeSheet = DecisionSheetTarget(host: host, itemID: item.id, occurrence: item.context.questionOccurrence)
    }

    private func showBanner(_ text: String) {
        statusBannerTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) { statusBanner = text }
        statusBannerTask = Task {
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.2)) { statusBanner = nil }
        }
    }
}

// MARK: - Inline 2-Tap Quick Decision Composer

private struct InlineQuickDecisionComposer: View {
    let item: MobileHomeDecisionItem
    let alreadySent: Bool
    let onAnswered: (String) -> Void
    let onSnooze: (MobileDecisionSnoozeStore.Duration) -> Void
    let onOpen: () -> Void

    @Environment(\.worktreeContextActions) private var actions
    @State private var selectedOption: String?
    @State private var draft = ""
    @State private var sending = false
    @State private var failure: String?

    private var validatedSelection: String? {
        if let selectedOption, item.context.questionOptions.contains(where: { $0.label == selectedOption }) {
            return selectedOption
        }
        return item.context.questionOptions.first(where: { $0.suggested == true })?.label
    }

    private var effectiveAnswer: String {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        return validatedSelection ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let catchUp = item.card.catchUp ?? item.card.lastCompleted {
                Text(catchUp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 6) {
                ForEach(item.context.questionOptions, id: \.label) { option in
                    let isPicked = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && validatedSelection == option.label
                    Button {
                        draft = ""
                        selectedOption = option.label
                        failure = nil
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: isPicked ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(isPicked ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.label)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if let cost = option.cost {
                                    Text(cost)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            if option.suggested == true {
                                Text("Suggested")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .background(isPicked ? Color.accentColor.opacity(0.1) : Color(uiColor: .systemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isPicked ? Color.accentColor : Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .disabled(alreadySent || sending)
                }
            }

            TextField("Or type your own reply…", text: $draft, axis: .vertical)
                .font(.footnote)
                .lineLimit(1...3)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(uiColor: .systemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .disabled(alreadySent || sending)

            if let failure {
                Text(failure)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(MobileDecisionSnoozeStore.Duration.allCases, id: \.self) { duration in
                        Button(duration.label) { onSnooze(duration) }
                    }
                } label: {
                    Text("Snooze")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                }

                Button("Open", action: onOpen)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Spacer(minLength: 0)

                Button {
                    Task { await send() }
                } label: {
                    if sending {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(alreadySent ? "Sent" : "Send")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(alreadySent || sending || effectiveAnswer.isEmpty || actions?.answerQuestion == nil || item.context.questionPaneID == nil || item.context.questionOccurrence == nil)
            }
        }
        .padding(.top, 2)
    }

    private func send() async {
        guard !alreadySent, !sending,
              let answerAction = actions?.answerQuestion,
              let paneID = item.context.questionPaneID,
              let occurrence = item.context.questionOccurrence else { return }
        let text = effectiveAnswer
        guard !text.isEmpty else { return }
        sending = true
        failure = nil
        let result = await answerAction(AttentionAnswer.make(
            worktree: item.context.worktree,
            paneID: paneID,
            occurrence: occurrence,
            text: text
        ))
        sending = false
        if let result {
            failure = result
        } else {
            onAnswered(text)
        }
    }
}

struct MobileHomePreviewDecision: View {
    let question: String
    let preview: MobileHomePreviewReference
    let canPreview: Bool
    let openDecision: () -> Void
    let openPreview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: openDecision) {
                HStack(spacing: 10) {
                    Text(question)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(question)
            .accessibilityHint("Opens the decision")

            Button(action: openPreview) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                    Text(preview.filename ?? "Open preview")
                        .font(.footnote.weight(.medium))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .disabled(!canPreview)
            .accessibilityLabel(preview.filename.map { "Preview \($0)" } ?? "Open preview")
        }
        .buttonStyle(.plain)
    }
}

/// Presented immediately so closing the sheet also cancels an in-flight request.
private struct MobileHomeAttachmentSheet: View {
    let host: Host
    let context: SidebarWorktreeContext
    let reference: MobileHomePreviewReference

    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.biometricGate) private var gate
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var preview: DownloadedPreview?
    @State private var error: String?
    @State private var refresh: RemoteOpenOffer?

    private var worktree: String { context.worktree.path }
    private var ready: Bool { LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) }
    private var pollKey: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktree) }

    var body: some View {
        Group {
            if let preview {
                MobilePreviewCollection(urls: preview.files, snapshot: preview, theme: .fallback, dismiss: { dismiss() })
                    .mobileAgentLinks(host: host, worktree: context.worktree)
                    .task(id: ready) {
                        guard ready, let coordinator else { return }
                        await coordinator.resourceOfferPolls.watch(pollKey) {
                            try ResourceOfferPolls.offers(in: await coordinator.sendWorktreeManagement(
                                .openResource(worktreeID: worktree, request: .list), to: host, wake: .never))
                        }
                    }
                    .onChange(of: coordinator?.resourceOfferPolls.snapshot(for: pollKey)) { _, snapshot in
                        guard ready, refresh == nil, let snapshot else { return }
                        // Retry failed reads on the next poll without interrupting a slow download.
                        refresh = snapshot.offers.first {
                            $0.id == preview.offer.id && ($0.contentRevision ?? 0) > (preview.offer.contentRevision ?? 0)
                        }
                    }
                    .task(id: refresh) {
                        guard let refresh, let coordinator else { return }
                        try? await display(refresh, using: coordinator)
                        self.refresh = nil
                    }
            } else {
                NavigationStack {
                    Group {
                        if let error {
                            ContentUnavailableView("Could not open preview", systemImage: "doc",
                                                   description: Text(error))
                        } else {
                            ProgressView("Loading preview…")
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    }
                }
                .task { await load() }
            }
        }
        .onChange(of: gate.isUnlocked) { _, unlocked in if !unlocked { dismiss() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                refresh = nil
                if preview == nil { dismiss() }
            }
        }
    }

    private func load() async {
        guard let coordinator, ready else {
            error = "Connect to the host to view this file."
            return
        }
        do {
            let response = try await coordinator.sendWorktreeManagement(
                .openResource(worktreeID: worktree, request: .list), to: host)
            guard let offers = try ResourceOfferPolls.offers(in: response),
                  let offer = reference.offer(in: offers, for: context) else {
                error = "This preview is no longer available."
                return
            }
            try await display(offer, using: coordinator)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func display(_ offer: RemoteOpenOffer, using coordinator: RemoteConnectionCoordinator) async throws {
        let file = try await FilePreviewDownload.download(offer) { offset in
            try await coordinator.readPreviewChunk(offer, offset: offset, worktree: worktree, host: host)
        }
        let downloaded = DownloadedPreview(files: [file], offer: offer)
        try Task.checkCancellation()
        guard MobilePreviewCollection.canPreview(file) else { throw FilePreviewDownload.Failure.invalidOffer }
        preview = downloaded
    }
}

// MARK: - Standalone Decision Sheet Over Home (ready for MobileWorktreeDecision seam)

private struct MobileHomeDecisionSheet: View {
    let host: Host
    let item: MobileHomeDecisionItem
    let alreadySent: Bool
    let onClose: () -> Void
    let onAnswered: (String) -> Void
    let onSnooze: (MobileDecisionSnoozeStore.Duration) -> Void
    let onOpen: (_ inTerminal: Bool) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.card.question)
                        .font(.title3.weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)

                    if !item.context.questionFiles.isEmpty {
                        Label(item.context.questionFiles.joined(separator: ", "), systemImage: "doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    InlineQuickDecisionComposer(
                        item: item,
                        alreadySent: alreadySent,
                        onAnswered: onAnswered,
                        onSnooze: onSnooze,
                        onOpen: { onOpen(false) }
                    )
                }
                .padding(18)
            }
            .navigationTitle(item.row.row.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onClose)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    WorktreePreviewMenu(host: host, worktree: item.row.row.path, theme: .fallback)
                    Button { onOpen(true) } label: {
                        Label("Open terminal", systemImage: "terminal")
                    }
                }
            }
        }
    }
}
#endif
