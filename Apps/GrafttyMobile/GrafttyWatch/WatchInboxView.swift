import GrafttyWatchKit
import SwiftUI
import ImageIO

struct WatchInboxView: View {
    let connection: WatchPhoneConnection
    @State private var path: [String] = []
    @State private var filter: WatchHome.Filter = .all
    @State private var showsFilters = false
    @State private var showsOlder = false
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
           let card = connection.inbox.snapshot.cards.first(where: { $0.target != nil && $0.options.isEmpty }) {
            _path = State(initialValue: [card.questionID])
        }
        if ProcessInfo.processInfo.arguments.contains("--watch-preview-question"), let card = connection.inbox.snapshot.cards.first {
            _path = State(initialValue: [card.questionID])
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
        let home = inbox.home(filter: filter, now: now)
        return NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if inbox.snapshot.isEnabled && connection.prefersDirect {
                        Label("Direct access · enrolled Macs only", systemImage: "desktopcomputer")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !inbox.snapshot.isEnabled {
                        Label("Enable Apple Watch in Graftty's Hosts screen on your iPhone.", systemImage: "iphone")
                            .font(.footnote)
                    } else if home.projects.isEmpty && home.terminal.isEmpty && filter != .all {
                        Text("Nothing waiting in \(filter.title)").font(.headline)
                        Button("Show all") { filter = .all }
                    } else if home.projects.isEmpty && home.older.isEmpty && home.terminal.isEmpty && home.notices.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: emptyIcon)
                                .font(.title2).foregroundStyle(.mint)
                            Text(emptyTitle).font(.headline)
                            Text(emptyDetail)
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ledger(home, now: now)
                    }
                    if inbox.snapshot.isEnabled {
                        NavigationLink {
                            WatchTerminalListView(connection: connection)
                        } label: { Label("Terminals", systemImage: "terminal") }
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
                .padding(.horizontal, 3)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showsFilters = true } label: {
                        HStack(spacing: 4) {
                            Text(filter == .all ? "Inbox" : filter.title).font(.headline)
                            Text("\(home.count(for: filter))").foregroundStyle(.mint).monospacedDigit()
                            Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Filter requests")
                    .disabled(!inbox.snapshot.isEnabled)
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
                    question(cardID, home: home)
                }
                #else
                question(cardID, home: home)
                #endif
            }
        }
    }

    private func question(_ id: String, home: WatchHome) -> some View {
        WatchQuestionView(connection: connection, questionID: id, next: home.nextQuestion) {
            path = [$0.questionID]
        }
        .id(id)
    }

    @ViewBuilder private func ledger(_ home: WatchHome, now: Date) -> some View {
        ForEach(home.projects) { project in
            let art = project.visible.compactMap(\.artwork).first
            let tint = art?.projectColor.map(Color.init(rgb:)) ?? .teal
            HStack(spacing: 5) {
                Text(art?.projectInitials ?? project.name.prefix(1).uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
                    .frame(width: 18, height: 18)
                    .background(tint.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityHidden(true)
                Text(project.name).lineLimit(1)
                if home.projects.contains(where: { $0.name == project.name && $0.id != project.id }) {
                    Text(project.host).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("\(project.liveCount)").foregroundStyle(tint).monospacedDigit()
            }
            .font(.footnote.bold())
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            rows(project.visible, now: now, rail: tint)
        }
        if !home.older.isEmpty {
            Button {
                showsOlder.toggle()
            } label: {
                HStack {
                    Text("Older · \(home.older.count)")
                    Spacer()
                    Text(showsOlder ? "Hide" : "Show").foregroundStyle(.secondary)
                    Image(systemName: showsOlder ? "chevron.up" : "chevron.down")
                }
                .font(.footnote.weight(.medium))
            }
            if showsOlder { rows(home.older, now: now) }
        }
        if !home.terminal.isEmpty {
            Label("Terminal only", systemImage: "lock.fill")
                .font(.footnote.bold()).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            rows(home.terminal, now: now)
        }
        if !home.notices.isEmpty {
            Label("Notices", systemImage: "bell.fill")
                .font(.footnote.bold()).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            rows(home.notices, now: now)
        }
    }

    private func rows(_ cards: [WatchAttentionCard], now: Date, rail: Color? = nil) -> some View {
        ForEach(cards) { card in
            NavigationLink(value: card.questionID) {
                WatchLedgerRow(card: card, now: now, rail: rail)
            }
            .buttonStyle(.plain)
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

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double(rgb >> 16 & 255) / 255,
                  green: Double(rgb >> 8 & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

private struct WatchArtwork: View {
    let art: WatchAttentionCard.Artwork
    let size: CGFloat

    var body: some View {
        Group {
            if let data = art.png,
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 56
               ] as CFDictionary) {
                Image(decorative: image, scale: 2).resizable().scaledToFit()
            } else if let glyph = art.glyph {
                Text(glyph).font(.system(size: size * 0.8, weight: .bold))
                    .minimumScaleFactor(0.45).lineLimit(1)
            }
        }
        .frame(width: size, height: size)
        .rotationEffect(.degrees(-5))
        .accessibilityHidden(true)
    }
}

private struct WorktreeWash: View {
    let art: WatchAttentionCard.Artwork?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            Color(white: 0.085)
            if !reduceTransparency, let primary = art?.primary {
                RadialGradient(colors: [Color(rgb: primary).opacity(0.38),
                                        Color(rgb: art?.accent ?? primary).opacity(0.13), .clear],
                               center: UnitPoint(x: 0.88, y: 0.45), startRadius: 0, endRadius: 135)
            }
        }
    }
}

private struct WatchLedgerRow: View {
    let card: WatchAttentionCard
    let now: Date
    let rail: Color?
    @ScaledMetric(relativeTo: .footnote) private var titleSize = 13
    @ScaledMetric(relativeTo: .caption2) private var captionSize = 11

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(card.question)
                    .font(.system(size: titleSize, weight: .semibold))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text(rail == nil ? card.project + " · " + card.worktree : card.worktree)
                        .lineLimit(1).truncationMode(.middle)
                    if let timestamp = card.timestamp {
                        Text("·")
                        Text(age(of: timestamp)).monospacedDigit().fixedSize()
                    }
                }
                .font(.system(size: captionSize, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let art = card.artwork, art.png != nil || art.glyph != nil { WatchArtwork(art: art, size: art.png == nil ? 26 : 32) }
        }
        .padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 5)
        .frame(minHeight: 44)
        .background(WorktreeWash(art: card.artwork))
        .overlay(alignment: .leading) {
            if let rail { Capsule().fill(rail).frame(width: 2).padding(.vertical, 7) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            if card.target == nil && card.isNotice != true {
                RoundedRectangle(cornerRadius: 11).strokeBorder(.secondary, style: StrokeStyle(dash: [3, 3]))
            }
        }
        .contentShape(Rectangle())
    }

    private func age(of date: Date) -> String {
        let minutes = Int(max(0, min(now.timeIntervalSince(date) / 60, Double(Int32.max))))
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1440 { return "\(minutes / 60)h" }
        return "\(minutes / 1440)d"
    }
}

private struct WatchQuestionView: View {
    let connection: WatchPhoneConnection
    let questionID: String
    let next: WatchAttentionCard?
    let advance: (WatchAttentionCard) -> Void
    @State private var reply = ""

    private var card: WatchAttentionCard? {
        connection.inbox.snapshot.cards.first { $0.questionID == questionID }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let card {
                    let state = connection.inbox.replyState(for: card)
                    if state == .sent {
                        Text(card.question).font(.footnote.bold())
                    } else {
                        header(card)
                    }
                    switch state {
                    case .idle: EmptyView()
                    case .sending: ProgressView("Sending…")
                    case .sent:
                        Label("Sent to agent", systemImage: "checkmark.circle.fill").foregroundStyle(.mint)
                        nextButton
                    case .failed(let message): Text(message).font(.footnote).foregroundStyle(.orange)
                    }
                    if connection.inbox.canAnswer(card) {
                        answers(card)
                    } else if card.target == nil && card.isNotice != true {
                        Label("Respond in the terminal on iPhone or Mac.", systemImage: "lock.fill")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let terminal = card.terminal {
                        NavigationLink {
                            WatchTerminalView(connection: connection, target: terminal)
                        } label: { Label("View terminal", systemImage: "terminal") }
                    }
                } else {
                    Label("This request has cleared.", systemImage: "checkmark.bubble")
                    nextButton
                }
            }
            .padding(.horizontal, 3)
        }
        .onChange(of: card?.questionID) { _, _ in reply = "" }
        .navigationTitle(card?.worktree ?? "Request")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func header(_ card: WatchAttentionCard) -> some View {
        if let context = card.context, !context.isEmpty {
            NavigationLink {
                ScrollView { Text(context).font(.body).padding(.horizontal, 4) }
                    .navigationTitle("Context")
            } label: {
                summary(card, context: context)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Read full context")
        } else {
            summary(card, context: nil)
        }
    }

    private func summary(_ card: WatchAttentionCard, context: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 2) {
                Text(card.project + " · " + card.host)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                if let art = card.artwork, art.png != nil || art.glyph != nil { WatchArtwork(art: art, size: 22) }
            }
            Text(card.question).font(.footnote.bold()).fixedSize(horizontal: false, vertical: true)
            if let context {
                HStack(spacing: 4) {
                    Text(context).lineLimit(1)
                    Image(systemName: "chevron.right")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(WorktreeWash(art: card.artwork)).clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private var nextButton: some View {
        if let next, connection.inbox.canAnswer(next) {
            Button("Next question") { advance(next) }
        }
    }

    @ViewBuilder private func answers(_ card: WatchAttentionCard) -> some View {
        ForEach(Array(card.options.enumerated()), id: \.offset) { _, option in
            Button { answer(card, text: option.label) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(option.label).font(.footnote.weight(.semibold))
                        if option.suggested {
                            Image(systemName: "star.fill").font(.caption2).foregroundStyle(.mint)
                                .accessibilityLabel("Suggested")
                        }
                    }
                    if let cost = option.cost { Text(cost).font(.system(size: 11)).foregroundStyle(.secondary) }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .tint(option.suggested ? .mint : .gray)
            .foregroundStyle(.white)
        }
        TextField("Your reply", text: $reply)
        Button("Send reply") { answer(card, text: reply) }
            .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func answer(_ card: WatchAttentionCard, text: String) {
        Task {
            await connection.answer(card, text: text)
            if connection.inbox.replyState(for: card) == .sent { reply = "" }
        }
    }
}
