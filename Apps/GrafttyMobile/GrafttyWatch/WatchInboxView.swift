import GrafttyWatchKit
import SwiftUI

struct WatchInboxView: View {
    let connection: WatchPhoneConnection
    @State private var path: [String] = []
    @State private var filter: WatchHome.Filter = .all
    @State private var showsFilters = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var dimmed
    private var inbox: WatchInboxModel { connection.inbox }

    init(connection: WatchPhoneConnection) {
        self.connection = connection
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--watch-preview-filters") {
            _showsFilters = State(initialValue: true)
        }
        if ProcessInfo.processInfo.arguments.contains("--watch-preview-terminal") {
            _path = State(initialValue: ["terminal-preview"])
        }
        if ProcessInfo.processInfo.arguments.contains("--watch-preview-reply"),
           let card = connection.inbox.snapshot.cards.first(where: { $0.replyKind == .reply }) {
            _path = State(initialValue: [card.id])
        }
        if ProcessInfo.processInfo.arguments.contains("--watch-preview-question"), let card = connection.inbox.snapshot.cards.first {
            _path = State(initialValue: [card.id])
        }
        #endif
    }

    var body: some View {
        let activity = WatchActivity(active: scenePhase == .active, dimmed: dimmed, reachable: connection.isReachable,
                                     direct: connection.hasDirectAccess)
        TimelineView(.everyMinute) { timeline in
            homeView(now: timeline.date)
        }
        .task(id: activity) {
            await inbox.refreshIfNeeded(activity: activity, using: connection.send)
        }
    }

    private func homeView(now: Date) -> some View {
        let home = WatchHome(cards: inbox.snapshot.cards, filter: filter, now: now)
        return NavigationStack(path: $path) {
            List {
                if inbox.snapshot.isEnabled && connection.prefersDirect {
                    Label("Direct access · enrolled Macs only", systemImage: "desktopcomputer")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !inbox.snapshot.isEnabled {
                    Label("Enable Apple Watch in Graftty's Hosts screen on your iPhone.", systemImage: "iphone")
                        .font(.footnote)
                } else if home.projects.isEmpty && filter != .all {
                    Text("Nothing waiting in \(filter.title)").font(.headline)
                    Button("Show all") { filter = .all }
                } else if inbox.snapshot.cards.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: emptyIcon)
                            .font(.title2).foregroundStyle(.mint)
                        Text(emptyTitle).font(.headline)
                        Text(emptyDetail)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach(home.projects) { project in
                        WatchProjectSection(project: project, inbox: inbox, now: now)
                    }
                }
                if inbox.snapshot.omittedCount > 0 {
                    Text("\(inbox.snapshot.omittedCount) more requests on iPhone.").font(.footnote)
                }
                if !inbox.snapshot.unavailableHosts.isEmpty {
                    Text("Unavailable: " + inbox.snapshot.unavailableHosts.joined(separator: ", ") + ". Requests may be out of date.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if let error = inbox.error { Text(error).font(.footnote).foregroundStyle(.orange) }
                if !connection.isReachable && !connection.hasDirectAccess {
                    Text("Waiting for iPhone").font(.footnote).foregroundStyle(.secondary)
                }
                Button { Task { await connection.refresh() } } label: {
                    if inbox.isRefreshing { ProgressView("Updating…") }
                    else { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                .disabled(inbox.isRefreshing)
                if inbox.snapshot.updatedAt != .distantPast {
                    Text("Updated \(inbox.snapshot.updatedAt, style: .relative) ago")
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel("Time since last update")
                }
            }
            .navigationTitle(filter == .all ? "Home" : filter.title)
            .toolbar {
                if inbox.snapshot.isEnabled {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showsFilters = true } label: {
                            Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel("Filter requests")
                        .accessibilityValue(filter.title)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            WatchTerminalListView(connection: connection)
                        } label: { Label("Terminals", systemImage: "terminal") }
                    }
                }
            }
            .sheet(isPresented: $showsFilters) {
                NavigationStack {
                    List(WatchHome.Filter.allCases, id: \.self) { option in
                        Button {
                            filter = option
                            showsFilters = false
                        } label: {
                            HStack {
                                Image(systemName: option.icon).foregroundStyle(option.tint)
                                Text(option.title)
                                Spacer()
                                Text("\(home.count(for: option))").monospacedDigit()
                                if option == filter { Image(systemName: "checkmark").foregroundStyle(.mint) }
                            }
                        }
                        .accessibilityAddTraits(option == filter ? .isSelected : [])
                    }
                    .navigationTitle("Filter")
                }
            }
            .navigationDestination(for: String.self) { cardID in
                #if DEBUG
                if cardID == "terminal-preview" {
                    WatchTerminalView(connection: connection, target: WatchPhoneConnection.previewTerminal)
                } else {
                    WatchQuestionView(connection: connection, cardID: cardID)
                }
                #else
                WatchQuestionView(connection: connection, cardID: cardID)
                #endif
            }
        }
    }

    private var emptyIcon: String {
        if inbox.snapshot.updatedAt == .distantPast { return "arrow.triangle.2.circlepath" }
        return inbox.snapshot.omittedCount > 0 ? "iphone" : "checkmark.bubble"
    }

    private var emptyTitle: String {
        if inbox.snapshot.updatedAt == .distantPast { return "Connect to iPhone" }
        if inbox.snapshot.omittedCount > 0 { return "Requests on iPhone" }
        return inbox.snapshot.unavailableHosts.isEmpty ? "All caught up" : "Hosts unavailable"
    }

    private var emptyDetail: String {
        if inbox.snapshot.updatedAt == .distantPast { return "Your worktree questions will appear here." }
        if inbox.snapshot.omittedCount > 0 { return "Open Graftty on iPhone to view the remaining requests." }
        return inbox.snapshot.unavailableHosts.isEmpty ? "No worktrees need an answer." : "Refresh when your hosts are back online."
    }
}

private extension WatchHome.Filter {
    var title: String {
        switch self {
        case .all: "All"
        case .quick: "Quick"
        case .reply: "Reply"
        case .terminal: "Terminal"
        }
    }

    var icon: String {
        switch self {
        case .all: "tray.full.fill"
        case .quick: "bolt.fill"
        case .reply: "bubble.left.fill"
        case .terminal: "terminal"
        }
    }

    var tint: Color {
        switch self {
        case .all: .primary
        case .quick: .orange
        case .reply: .mint
        case .terminal: .cyan
        }
    }
}

private struct WatchProjectSection: View {
    let project: WatchHome.Project
    let inbox: WatchInboxModel
    let now: Date
    @State private var expanded = false

    var body: some View {
        Section {
            ForEach(project.visible) { card in row(card) }
            if !foldedSummary.isEmpty {
                Button { expanded.toggle() } label: {
                    HStack {
                        Text(expanded ? "Show less" : foldedSummary)
                        Spacer(minLength: 2)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }
                    .font(.footnote)
                }
                if expanded {
                    ForEach(project.overflow) { card in row(card) }
                    ForEach(project.older) { card in row(card, kind: "Older") }
                    ForEach(project.notices) { card in row(card, kind: "Update") }
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text(project.name.prefix(1).uppercased())
                    .font(.caption.bold())
                    .foregroundStyle(.mint)
                    .frame(width: 24, height: 24)
                    .background(.mint.opacity(0.2), in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(project.name).font(.headline).foregroundStyle(.primary)
                    Text(project.host).font(.caption2).foregroundStyle(.secondary).minimumScaleFactor(0.8)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if project.liveCount > 0 {
                    Text("\(project.liveCount)")
                        .font(.caption.bold()).monospacedDigit()
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(.orange, in: Capsule())
                        .accessibilityLabel("\(project.liveCount) waiting")
                }
            }
            .textCase(nil)
            .accessibilityElement(children: .combine)
        }
    }

    private var foldedSummary: String {
        var parts: [String] = []
        if !project.overflow.isEmpty { parts.append("\(project.overflow.count) more") }
        if !project.older.isEmpty { parts.append("\(project.older.count) older") }
        if !project.notices.isEmpty { parts.append(project.notices.count == 1 ? "1 update" : "\(project.notices.count) updates") }
        return parts.joined(separator: " · ")
    }

    private func row(_ card: WatchAttentionCard, kind: String? = nil) -> some View {
        NavigationLink(value: card.id) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(card.worktree).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let timestamp = card.timestamp {
                        Text(now.timeIntervalSince(timestamp) < 60 ? "now" : timestamp.formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
                Text(card.question).font(.headline).lineLimit(3)
                if inbox.replyState(for: card) == .sent {
                    Label("Sent", systemImage: "checkmark").foregroundStyle(.mint)
                } else if let kind {
                    Label(kind, systemImage: card.isNotice == true ? "bell" : "clock").foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: card.replyKind.icon)
                        Text(card.replyKind.title)
                        if let suggestion = card.options.first(where: \.suggested), card.target != nil {
                            Text("· " + suggestion.label)
                                .lineLimit(1)
                                .accessibilityLabel("Suggested answer, " + suggestion.label)
                        }
                    }
                    .foregroundStyle(card.replyKind.tint)
                }
            }
            .font(.caption2.bold())
            .padding(.vertical, 4)
        }
    }
}

private struct WatchQuestionView: View {
    let connection: WatchPhoneConnection
    let cardID: String
    @State private var reply = ""

    private var card: WatchAttentionCard? { connection.inbox.snapshot.cards.first { $0.id == cardID } }

    var body: some View {
        ScrollView {
            if let card {
                VStack(alignment: .leading, spacing: 12) {
                    Text(card.project + " · " + card.host).font(.caption2).foregroundStyle(.secondary)
                    Text(card.question).font(.headline)
                    replyStatus(card)
                    if connection.inbox.canAnswer(card) {
                        ForEach(Array(card.options.enumerated()), id: \.offset) { _, option in
                            Button { answer(card, text: option.label) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(option.label).font(.body.weight(.semibold))
                                        if option.suggested { Image(systemName: "star.fill").font(.caption2) }
                                    }
                                    if let cost = option.cost { Text(cost).font(.caption2).foregroundStyle(.secondary) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .tint(option.suggested ? .mint : .gray)
                            .foregroundStyle(.white)
                        }
                        TextField("Your reply", text: $reply)
                        Button("Send reply") { answer(card, text: reply) }
                            .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else if card.target == nil && card.isNotice != true {
                        Text("Open the agent's terminal on iPhone or Mac to respond to this prompt.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let terminal = card.terminal {
                        NavigationLink {
                            WatchTerminalView(connection: connection, target: terminal)
                        } label: { Label("View terminal", systemImage: "terminal") }
                    }
                }
                .padding(.horizontal, 4)
            } else {
                Label("This request has cleared.", systemImage: "checkmark.bubble")
            }
        }
        // Observe the nil transition too, while the question branch is absent.
        .onChange(of: card?.questionID) { _, _ in reply = "" }
        .navigationTitle(card?.worktree ?? "Request")
        .toolbar {
            if let context = card?.context, !context.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        ScrollView { Text(context).font(.body).padding(.horizontal, 4) }
                            .navigationTitle("Context")
                    } label: { Label("Context", systemImage: "info.circle") }
                }
            }
        }
    }

    @ViewBuilder private func replyStatus(_ card: WatchAttentionCard) -> some View {
        switch connection.inbox.replyState(for: card) {
        case .idle: EmptyView()
        case .sending: ProgressView("Sending…")
        case .sent: Label("Sent to agent", systemImage: "checkmark.circle.fill").foregroundStyle(.mint)
        case .failed(let message): Text(message).font(.footnote).foregroundStyle(.orange)
        }
    }

    private func answer(_ card: WatchAttentionCard, text: String) {
        Task {
            await connection.answer(card, text: text)
            if connection.inbox.replyState(for: card) == .sent { reply = "" }
        }
    }
}
