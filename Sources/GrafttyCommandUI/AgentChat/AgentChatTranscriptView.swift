import SwiftUI
import GrafttyProtocol
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Shared by Mac and mobile. Styled with Messages-inspired bubbles and rich
/// native blocks (syntax highlighting, expandable diffs, GFM tables, task lists,
/// callouts, and inline preview/media cards) themed from the viewer's Ghostty palette.
struct AgentChatTranscriptView: View {
    static let bottomAnchorID = "agent.chat.transcript.bottom"
    static let contentCoordinateSpace = "agent.chat.transcript.content"

    let snapshot: AgentChatSnapshot
    let presentation: AgentChatPresentation.Transcript
    let markdown: AgentChatMarkdown.Cache
    let explanations: FiveWhysHistory
    let theme: GhosttyThemeColors
    var worktreePath: String? = nil
    var onDismissKeyboard: (() -> Void)? = nil
    @State private var why: FiveWhysHistory.Trail?

    private func explain(_ item: AgentChatItem, passage: String? = nil) {
        guard let context = FiveWhysContext(reply: item, passage: passage, items: snapshot.items) else { return }
        let trail = explanations.open(context, binding: snapshot.binding)
        why = trail
        Task { await trail.askIfNew() }
    }

    var body: some View {
        let rows = presentation.rows
        let liveLabel = rows.last?.liveLabel(in: snapshot)
        // Use VStack instead of LazyVStack so SwiftUI never mis-estimates offscreen
        // variable-height Markdown/diff rows and causes scroll jumps during streaming.
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rows) { row in
                if row.isHidden { EmptyView() }
                else if row.isActivity {
                    AgentChatActivityRow(
                        row: row,
                        disclosureForeground: theme.chatDisclosureForeground,
                        theme: theme,
                        worktreePath: worktreePath,
                        progress: row.progress(in: snapshot, isCurrentTurn: row.turn == rows.last?.turn)
                    )
                    .equatable()
                    .environment(\.chatExplainActivity, snapshot.canAskWhy ? explain : nil)
                } else if let item = row.items.first {
                    AgentChatMessageRow(
                        item: item,
                        markdown: markdown,
                        theme: theme,
                        canAskWhy: snapshot.canAskWhy,
                        isFirst: item.id == rows.first?.id
                    )
                    .equatable()
                    .environment(\.chatExplainActivity, snapshot.canAskWhy ? explain : nil)
                }
            }
            if snapshot.turnState == .active, snapshot.endedReason == nil {
                AgentChatTypingBubble(label: liveLabel ?? "Working…", theme: theme)
                    .padding(.top, 2)
            }
            Color.clear
                .frame(height: 1)
                .id(Self.bottomAnchorID)
                .accessibilityHidden(true)
        }
        .sheet(item: $why) { trail in
            FiveWhysView(trail: trail, needsApproval: snapshot.turnState == .waitingOnRequest || !snapshot.requests.isEmpty) { why = nil }
        }
        .onChange(of: snapshot.binding) { _, _ in why = nil }
        #if os(macOS)
        .font(.system(size: 15))
        #else
        .font(.body)
        #endif
        .frame(maxWidth: 760, alignment: .leading)
        .padding(.horizontal, Self.horizontalPadding).padding(.top, 16).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .center)
        .coordinateSpace(name: Self.contentCoordinateSpace)
        .contentShape(Rectangle())
        #if os(iOS)
        .simultaneousGesture(
            TapGesture().onEnded { onDismissKeyboard?() },
            including: onDismissKeyboard != nil ? .all : .subviews
        )
        #endif
    }

    #if os(macOS)
    private static let horizontalPadding: CGFloat = 20
    #else
    private static let horizontalPadding: CGFloat = 14
    #endif
}

private struct ChatPreviewKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) -> Void)? = nil
}

private struct ChatWorktreePreviewKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) -> Void)? = nil
}

public extension EnvironmentValues {
    var openChatPreview: (@MainActor @Sendable (String) -> Void)? {
        get { self[ChatPreviewKey.self] }
        set { self[ChatPreviewKey.self] = newValue }
    }

    var openChatWorktreePreview: (@MainActor @Sendable (String) -> Void)? {
        get { self[ChatWorktreePreviewKey.self] }
        set { self[ChatWorktreePreviewKey.self] = newValue }
    }
}

private struct AgentChatMessageRow: View, Equatable {
    @Environment(\.openChatPreview) private var openPreview
    @Environment(\.chatExplainActivity) private var explainActivity
    let item: AgentChatItem
    let markdown: AgentChatMarkdown.Cache
    let theme: GhosttyThemeColors
    let canAskWhy: Bool
    let isFirst: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.isFirst == rhs.isFirst
            && lhs.theme == rhs.theme
            && lhs.canAskWhy == rhs.canAskWhy
            && lhs.markdown === rhs.markdown
    }

    private var explain: ((String?) -> Void)? {
        guard canAskWhy, let explainActivity else { return nil }
        return { passage in explainActivity(item, passage) }
    }

    var body: some View {
        switch item.kind {
        case .user:
            let parts = AgentChatPresentation.promptParts(item.text)
            // The equatable row centers loose parts, so they need their own stack.
            VStack(alignment: .leading, spacing: 10) {
                ForEach(parts.indices, id: \.self) { index in
                    let markID = AgentChatScrollRail.markID(itemID: item.id, partIndex: index, partCount: parts.count)
                    switch parts[index] {
                    case .user(let prompt):
                        AgentChatUserMessage(id: item.id, text: prompt, theme: theme)
                            .id(markID)
                            .reportChatRailRowTop(id: markID)
                            // A person's message opens a new exchange. Automated lines stay close together.
                            .padding(.top, index == 0 && !isFirst ? 14 : 0)
                    case .notice(let notice, let text):
                        AgentChatNoticeLine(notice: notice, text: text)
                    case .notes(let sender, let messages):
                        DisclosureGroup(messages.count == 1 ? "\(sender) sent a note" : "\(sender) sent \(messages.count) notes") {
                            ForEach(messages.indices, id: \.self) { index in
                                Text(agentText: messages[index]).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.font(.callout).foregroundStyle(.secondary)
                            .id(markID)
                            .reportChatRailRowTop(id: markID)
                    }
                }
            }
        case .agent:
            HStack(alignment: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    if item.isComplete {
                        AgentChatMarkdownView(blocks: markdown.blocks(for: item), theme: theme)
                            .environment(\.chatExplainPassage, explain)
                        if let files = item.cloudPreviews, let first = files.first, let openPreview {
                            Button { openPreview(item.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "doc.richtext")
                                        .font(.title3)
                                        .foregroundStyle(theme.chatTint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(files.count == 1 ? first.filename : "\(files.count) preview files")
                                            .font(.callout.weight(.semibold))
                                            .lineLimit(1).truncationMode(.middle)
                                        Text("Tap to open preview")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                    Text("Open")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(theme.chatTint.opacity(0.18), in: Capsule())
                                }
                                .padding(10)
                                .background(theme.chatCodeBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.chatTint.opacity(0.3)))
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        AgentChatStreamingMarkdownView(item: item, markdown: markdown, theme: theme)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(
                    theme.chatAgentBubbleBackground,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: 18,
                        bottomLeadingRadius: 5,
                        bottomTrailingRadius: 18,
                        topTrailingRadius: 18,
                        style: .continuous
                    )
                )
                .overlay(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 18,
                        bottomLeadingRadius: 5,
                        bottomTrailingRadius: 18,
                        topTrailingRadius: 18,
                        style: .continuous
                    )
                    .strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75)
                )
                Spacer(minLength: Self.agentTrailingMargin)
            }
            .id(item.id)
            .reportChatRailRowTop(id: item.id)
        case .notice:
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                Text(agentText: item.text)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 2)
        default:
            EmptyView()
        }
    }

    #if os(macOS)
    private static let agentTrailingMargin: CGFloat = 24
    #else
    private static let agentTrailingMargin: CGFloat = 12
    #endif
}

/// AGENT-6.388: a message that Graftty, a forge or a background task put in the
/// agent's input.
struct AgentChatNoticeLine: View {
    let notice: ChatNotice
    let text: String
    @State private var expanded = false

    private var symbol: String {
        switch notice.kind {
        case .graftty: "square.stack"
        case .forge: "arrow.triangle.branch"
        case .task:
            switch notice.status {
            case "completed": "checkmark.circle"
            case "failed": "exclamationmark.circle"
            default: "clock"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if notice.detail == nil {
                line
            } else {
                Button { expanded.toggle() } label: { line.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }
            if expanded, let detail = notice.detail {
                Text(agentText: detail).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 23)
            }
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol).frame(width: 16).accessibilityHidden(true)
            // With nothing to expand, the whole line has to be readable as it is.
            Text("\(Text(notice.source).fontWeight(.semibold)) · \(text)")
                .lineLimit(notice.detail == nil || expanded ? nil : 1)
                .multilineTextAlignment(.leading)
            if notice.detail != nil {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0)).accessibilityHidden(true)
            }
        }
        #if os(iOS)
        .frame(minHeight: notice.detail == nil ? nil : 44)
        #endif
        .accessibilityElement(children: .combine)
    }
}

struct AgentChatUserMessage: View {
    let id: String
    let text: String
    var theme: GhosttyThemeColors = .fallback
    @State private var expanded = false
    @State private var exceedsLineLimit = false

    private var content: AgentChatPresentation.UserMessageContent {
        AgentChatPresentation.userMessageContent(text)
    }

    var body: some View {
        let parsed = content
        HStack(spacing: 0) {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 6) {
                if !parsed.attachments.isEmpty {
                    userAttachmentChips(parsed.attachments)
                }
                if !parsed.text.isEmpty || parsed.attachments.isEmpty {
                    let displayText = parsed.text.isEmpty ? text : parsed.text
                    VStack(alignment: .leading, spacing: 6) {
                        // Apply lineLimit immediately so the bubble never renders
                        // unclamped and snaps shorter on a second layout pass.
                        Text(agentText: displayText)
                            .lineLimit(expanded ? nil : 9)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .background {
                                // Measure natural line count out-of-band to decide whether
                                // Show more / Show less is needed (AGENT-6.199).
                                Text(displayText)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .hidden()
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                                    .onPreferenceChange(Text.LayoutKey.self) { layouts in
                                        let wraps = (layouts.first?.layout.count ?? 0) > 9
                                        if exceedsLineLimit != wraps { exceedsLineLimit = wraps }
                                    }
                            }
                        if exceedsLineLimit {
                            Button {
                                expanded.toggle()
                            } label: {
                                HStack(spacing: 5) {
                                    Text(expanded ? "Show less" : "Show more")
                                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.chatUserBubbleForeground.opacity(0.85))
                                .frame(minHeight: 28)
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                            .accessibilityIdentifier("agent.chat.message.\(id).expand")
                        }
                    }
                    .lineSpacing(3)
                    .foregroundStyle(theme.chatUserBubbleForeground)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        theme.chatUserBubbleBackground,
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 18,
                            bottomLeadingRadius: 18,
                            bottomTrailingRadius: 5,
                            topTrailingRadius: 18,
                            style: .continuous
                        )
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your message")
    }

    private func userAttachmentChips(_ attachments: [AgentChatPresentation.UserAttachment]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    AgentChatUserAttachmentChip(attachment: attachment, theme: theme)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

#if os(macOS)
private enum AgentChatThumbnailCache {
    @MainActor
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        return cache
    }()
}
#endif

private struct AgentChatUserAttachmentChip: View {
    @Environment(\.openChatWorktreePreview) private var openWorktreePreview
    let attachment: AgentChatPresentation.UserAttachment
    let theme: GhosttyThemeColors
    #if os(macOS)
    @State private var thumbnail: NSImage?
    #endif

    var body: some View {
        #if os(macOS)
        Group {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 120, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 1)
                    )
                    .accessibilityLabel(attachment.label)
            } else {
                pill
            }
        }
        .task(id: attachment.path) {
            // Only load local disk thumbnails for local Mac workspaces (where
            // openChatWorktreePreview is wired), never probing local disk for remote paths.
            guard attachment.isImage, openWorktreePreview != nil, let path = attachment.path else { return }
            if let cached = AgentChatThumbnailCache.images.object(forKey: path as NSString) {
                thumbnail = cached
                return
            }
            let loaded = await Task.detached(priority: .utility) { () -> NSImage? in
                guard FileManager.default.fileExists(atPath: path) else { return nil }
                return NSImage(contentsOfFile: path)
            }.value
            if let loaded, !Task.isCancelled {
                AgentChatThumbnailCache.images.setObject(loaded, forKey: path as NSString)
                thumbnail = loaded
            }
        }
        #else
        pill
        #endif
    }

    private var pill: some View {
        HStack(spacing: 6) {
            Image(systemName: attachment.isImage ? "photo" : "doc.text")
                .font(.caption)
                .foregroundStyle(theme.chatTint)
            Text(attachment.label)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.chatAgentBubbleBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75))
    }
}

/// Messages-style pulsing indicator shown inside the transcript while a turn is running.
private struct AgentChatTypingBubble: View {
    let label: String
    let theme: GhosttyThemeColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if reduceMotion {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                TypingDots(color: theme.foreground.opacity(0.6))
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            theme.chatAgentBubbleBackground,
            in: UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 5,
                bottomTrailingRadius: 16,
                topTrailingRadius: 16,
                style: .continuous
            )
        )
        .overlay(
            UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 5,
                bottomTrailingRadius: 16,
                topTrailingRadius: 16,
                style: .continuous
            )
            .strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
    }

    private struct TypingDots: View {
        let color: Color
        @State private var phase = false

        var body: some View {
            HStack(spacing: 3.5) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(color)
                        .frame(width: 5.5, height: 5.5)
                        .opacity(phase ? 1 : 0.3)
                        .scaleEffect(phase ? 1 : 0.8)
                        .animation(
                            .easeInOut(duration: 0.65)
                                .repeatForever(autoreverses: true)
                                .delay(Double(index) * 0.16),
                            value: phase
                        )
                }
            }
            .onAppear { phase = true }
        }
    }
}

struct AgentChatActivityRow: View, Equatable {
    let row: AgentChatPresentation.Row
    let disclosureForeground: Color
    var theme: GhosttyThemeColors = .fallback
    var worktreePath: String? = nil
    /// Nil shows what the row's items prove on their own.
    var progress: AgentChatPresentation.Progress? = nil
    @State private var expanded = false
    @Environment(\.chatExplainActivity) private var explainActivity

    private var headline: String { progress?.headline ?? row.summary }

    private func action(for item: AgentChatItem?) -> ((String?) -> Void)? {
        guard let item, item.isComplete, let explainActivity else { return nil }
        return { explainActivity(item, $0) }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row
            && lhs.disclosureForeground == rhs.disclosureForeground
            && lhs.theme == rhs.theme
            && lhs.worktreePath == rhs.worktreePath
            && lhs.progress == rhs.progress
    }

    #if os(macOS)
    private static let disclosureMinHeight: CGFloat = 26
    #else
    private static let disclosureMinHeight: CGFloat = 44
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.subheadline).foregroundStyle(disclosureForeground)
                .frame(minHeight: Self.disclosureMinHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("agent.chat.activity.\(row.id)")
            .modifier(PassageMenu(explain: action(for: row.items.last), text: { headline }))

            if !row.fileDiffs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(row.fileDiffs) { fileDiff in
                        AgentChatDiffCard(summary: fileDiff, theme: theme)
                    }
                }
            }

            if !row.previewAttachments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(row.previewAttachments) { preview in
                        AgentChatPreviewCard(preview: preview, worktreePath: worktreePath, theme: theme)
                    }
                }
            }

            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(row.steps) { item in
                        AgentChatActivityItem(item: item, status: progress?.statuses[item.id] ?? .init(item), theme: theme, explain: action(for: item)) {
                            row.items.first { $0.id == item.id }?.text ?? item.text
                        }
                    }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.primary.opacity(0.14)).frame(width: 1).padding(.leading, 4)
                }
            }
        }
    }
}

/// Expandable colored unified diff card surfaced directly for file edits.
struct AgentChatDiffCard: View {
    let summary: AgentChatPresentation.FileDiffSummary
    let theme: GhosttyThemeColors
    @State private var expanded = false
    @State private var showFullDiff = false

    #if os(macOS)
    private static let headerMinHeight: CGFloat = 34
    #else
    private static let headerMinHeight: CGFloat = 44
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.plus")
                        .font(.caption)
                        .foregroundStyle(theme.chatTint)
                    Text(summary.title)
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        if summary.diff.additions > 0 {
                            Text("+\(summary.diff.additions)")
                                .foregroundStyle(theme.chatAdditionColor)
                        }
                        if summary.diff.deletions > 0 {
                            Text("-\(summary.diff.deletions)")
                                .foregroundStyle(theme.chatDeletionColor)
                        }
                    }
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: Self.headerMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent.chat.diff.\(summary.id)")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded {
                Divider().opacity(0.35)
                AgentChatDiffLinesView(diff: summary.diff, maxLines: 24, theme: theme)
                HStack(spacing: 12) {
                    AgentChatCopyButton(text: summary.rawDiff)
                    if summary.diff.lines.count > 24 {
                        Button("Full diff (\(summary.diff.lines.count) lines)") { showFullDiff = true }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(theme.chatTint)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(theme.chatAgentBubbleBackground.opacity(0.6))
            }
        }
        .background(theme.chatCodeBackground, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75))
        .sheet(isPresented: $showFullDiff) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(summary.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    AgentChatCopyButton(text: summary.rawDiff)
                    Button("Done") { showFullDiff = false }
                }
                ScrollView([.vertical, .horizontal]) {
                    AgentChatDiffLinesView(diff: summary.diff, maxLines: nil, theme: theme, scrollable: false)
                }
            }
            .padding()
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 380)
            #endif
        }
    }
}

private struct AgentChatDiffLinesView: View {
    let diff: AgentChatDiff
    let maxLines: Int?
    let theme: GhosttyThemeColors
    var scrollable = true

    var body: some View {
        if scrollable {
            ScrollView(.horizontal, showsIndicators: true) {
                content
            }
            .textSelection(.enabled)
        } else {
            content
                .textSelection(.enabled)
        }
    }

    private var content: some View {
        let displayed = maxLines.map { Array(diff.lines.prefix($0)) } ?? diff.lines
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(displayed) { line in
                Text(line.text.isEmpty ? " " : line.text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(foreground(for: line.kind))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 1.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(background(for: line.kind))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.vertical, 6)
    }

    private func foreground(for kind: AgentChatDiff.LineKind) -> Color {
        switch kind {
        case .addition: theme.chatAdditionColor
        case .deletion: theme.chatDeletionColor
        case .hunk: theme.chatTint
        case .header: theme.foreground.opacity(0.65)
        case .context: theme.foreground.opacity(0.88)
        }
    }

    private func background(for kind: AgentChatDiff.LineKind) -> Color {
        switch kind {
        case .addition: theme.chatAdditionBackground
        case .deletion: theme.chatDeletionBackground
        case .hunk: theme.chatTint.opacity(0.08)
        case .header, .context: .clear
        }
    }
}

/// Inline Messages-style attachment card for files published via `graftty preview`.
private struct AgentChatPreviewCard: View {
    @Environment(\.openChatWorktreePreview) private var openWorktreePreview
    let preview: AgentChatPresentation.PreviewAttachment
    let worktreePath: String?
    let theme: GhosttyThemeColors

    private var symbol: String {
        let ext = (preview.filename as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "sparkles.rectangle.stack"
        case "png", "jpg", "jpeg", "webp", "gif", "heic", "svg": return "photo"
        case "pdf": return "doc.richtext"
        default: return "doc.text"
        }
    }

    private var resolvedPath: String {
        if preview.rawPath.hasPrefix("/") { return preview.rawPath }
        if let worktreePath { return (worktreePath as NSString).appendingPathComponent(preview.rawPath) }
        return preview.rawPath
    }

    var body: some View {
        let card = HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(theme.chatTint.opacity(0.18))
                .frame(width: 38, height: 38)
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(theme.chatTint)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(preview.filename)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(preview.displayPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if openWorktreePreview != nil {
                Text("Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.chatTint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.chatTint.opacity(0.16), in: Capsule())
            }
        }
        .padding(10)
        .background(theme.chatAgentBubbleBackground, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(theme.chatTint.opacity(0.28), lineWidth: 0.75))
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

        if let openWorktreePreview {
            Button { openWorktreePreview(resolvedPath) } label: { card }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(preview.filename)")
        } else {
            card
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Preview \(preview.filename)")
        }
    }
}

private struct AgentChatActivityItem: View {
    let item: AgentChatItem
    let status: AgentChatPresentation.StepStatus
    let theme: GhosttyThemeColors
    let explain: ((String?) -> Void)?
    let original: () -> String
    @State private var showOutput = false
    @State private var showStep = false

    private var symbol: String {
        if item.kind != .reasoning, let symbol = status.symbol { return symbol }
        return switch item.kind {
        case .command: "terminal"
        case .fileChange: "doc.badge.plus"
        case .reasoning: "text.alignleft"
        default: "wrench.and.screwdriver"
        }
    }

    var body: some View {
        let parsedDiff: AgentChatDiff? = if item.kind == .fileChange, let output = item.detail, !output.isEmpty {
            {
                let diff = AgentChatDiff.parse(output)
                return diff.looksLikeUnifiedDiff ? diff : nil
            }()
        } else {
            nil
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
                Button { showStep.toggle() } label: {
                    Text(agentText: item.text)
                        .font(item.kind == .command ? .system(.callout, design: .monospaced) : .callout)
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(status.label(for: item))
                .accessibilityHint("Show step details")
                .popover(isPresented: $showStep) {
                    ScrollView { Text(agentText: original()).textSelection(.enabled).padding() }
                        .frame(idealWidth: 360, idealHeight: 180)
                }
                if item.detail?.isEmpty == false {
                    let isDiff = parsedDiff != nil
                    Button(showOutput ? (isDiff ? "Hide diff" : "Hide output") : (isDiff ? "Show diff" : "Show output")) {
                        showOutput.toggle()
                    }
                    .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.tint)
                    .accessibilityIdentifier("agent.chat.output.\(item.id).expand")
                }
            }
            .modifier(PassageMenu(explain: explain, text: original))
            if showOutput, let output = item.detail {
                if let diff = parsedDiff {
                    VStack(alignment: .leading, spacing: 4) {
                        AgentChatDiffLinesView(diff: diff, maxLines: 16, theme: theme)
                            .background(theme.chatCodeBackground, in: RoundedRectangle(cornerRadius: 8))
                        AgentChatCopyButton(text: output)
                    }
                    .padding(.leading, 22)
                    .modifier(PassageMenu(explain: explain, text: { output }))
                } else {
                    AgentChatOutputView(text: output).padding(.leading, 22)
                        .modifier(PassageMenu(explain: explain, text: { output }))
                }
            }
        }
    }
}

struct AgentChatOutputView: View {
    let text: String
    @State private var fullOutput = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal) {
                Text(text.components(separatedBy: "\n").suffix(8).joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(8)
            }
            .frame(maxHeight: 160)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                AgentChatCopyButton(text: text)
                Button("Full output") { fullOutput = true }.font(.caption)
            }
        }
        .sheet(isPresented: $fullOutput) {
            VStack(alignment: .leading) {
                HStack {
                    Text("Full output").font(.headline)
                    Spacer()
                    AgentChatCopyButton(text: text)
                    Button("Done") { fullOutput = false }
                }
                ScrollView([.vertical, .horizontal]) {
                    Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
            }
            .padding()
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 300)
            #endif
        }
    }
}

private struct ExplainActivityKey: EnvironmentKey {
    static let defaultValue: ((AgentChatItem, String?) -> Void)? = nil
}
private struct ExplainPassageKey: EnvironmentKey {
    static let defaultValue: ((String?) -> Void)? = nil
}
private extension EnvironmentValues {
    var chatExplainActivity: ((AgentChatItem, String?) -> Void)? {
        get { self[ExplainActivityKey.self] }
        set { self[ExplainActivityKey.self] = newValue }
    }
    var chatExplainPassage: ((String?) -> Void)? {
        get { self[ExplainPassageKey.self] }
        set { self[ExplainPassageKey.self] = newValue }
    }
}

private extension AgentChatMarkdown.Block {
    var plainText: String {
        if tableRows.isEmpty { return String(text.characters) }
        return tableRows.map { $0.map { String($0.characters) }.joined(separator: " | ") }.joined(separator: "\n")
    }
}

struct AgentChatMarkdownView: View {
    @Environment(\.chatExplainPassage) private var explain
    let blocks: [AgentChatMarkdown.Block]
    var theme: GhosttyThemeColors = .fallback

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { index in
                let passage = blocks[index]
                if let explain {
                    block(passage)
                        #if os(iOS)
                        .textSelection(.disabled)
                        #endif
                        .modifier(PassageMenu(explain: explain, text: { passage.plainText }))
                } else { block(passage) }
            }
        }
        .lineSpacing(4)
        .textSelection(.enabled)
    }

    @ViewBuilder private func block(_ block: AgentChatMarkdown.Block) -> some View {
        switch block.kind {
        case .image, .document:
            if let url = block.resource {
                AgentChatResourceView(url: url, title: String(block.text.characters), isImage: block.kind == .image, theme: theme)
                    .id(url)
            }
        case .paragraph:
            Text(block.text).frame(maxWidth: 640, alignment: .leading)
        case .heading(let level):
            Text(block.text)
                .font(headingFont(for: level))
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .bullet:
            listItem(block, marker: "•")
        case .numbered(let number):
            listItem(block, marker: "\(number).")
        case .taskItem(let checked):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.callout)
                    .foregroundStyle(checked ? theme.chatAdditionColor : theme.foreground.opacity(0.45))
                    .frame(minWidth: 18, alignment: .center)
                Text(block.text)
                    .frame(maxWidth: 640, alignment: .leading)
                    .foregroundStyle(checked ? theme.foreground.opacity(0.75) : theme.foreground)
            }
            .padding(.leading, CGFloat(block.depth) * 18)
        case .listContinuation:
            Text(block.text).frame(maxWidth: 640, alignment: .leading)
                .padding(.leading, CGFloat(block.depth) * 18 + 26)
        case .table:
            styledTable(rows: block.tableRows, alignments: block.tableAlignments)
        case .quote:
            Text(block.text)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(theme.chatTint.opacity(0.45)).frame(width: 2.5)
                }
        case .callout(let kind):
            calloutBox(kind: kind, text: block.text)
        case .divider:
            Rectangle()
                .fill(theme.foreground.opacity(0.14))
                .frame(height: 1)
                .padding(.vertical, 4)
        case .code(let language):
            AgentChatCodeBlock(language: language, code: String(block.text.characters), theme: theme)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: .title2.weight(.bold)
        case 2: .title3.weight(.semibold)
        default: .headline
        }
    }

    private func listItem(_ block: AgentChatMarkdown.Block, marker: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(marker).frame(minWidth: 18, alignment: .trailing).accessibilityHidden(block.kind == .bullet)
            Text(block.text).frame(maxWidth: 640, alignment: .leading)
        }
        .padding(.leading, CGFloat(block.depth) * 18)
    }

    private func styledTable(rows: [[AttributedString]], alignments: [AgentChatMarkdown.TableAlignment]) -> some View {
        let columnCount = rows.map(\.count).max() ?? 0
        return ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(rows.indices, id: \.self) { rowIndex in
                    GridRow {
                        ForEach(0..<columnCount, id: \.self) { colIndex in
                            let cell = colIndex < rows[rowIndex].count ? rows[rowIndex][colIndex] : AttributedString("")
                            let alignment = colIndex < alignments.count ? alignments[colIndex] : .leading
                            Text(cell)
                                .font(.callout)
                                .fontWeight(rowIndex == 0 ? .semibold : .regular)
                                .multilineTextAlignment(textAlignment(for: alignment))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .frame(maxWidth: 280, alignment: frameAlignment(for: alignment))
                        }
                    }
                    .background(rowBackground(rowIndex))
                    if rowIndex < rows.count - 1 {
                        Divider()
                            .opacity(rowIndex == 0 ? 0.55 : 0.25)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
        }
        .background(theme.chatCodeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75))
    }

    private func rowBackground(_ index: Int) -> Color {
        if index == 0 { return theme.foreground.opacity(theme.isDark ? 0.08 : 0.06) }
        if index % 2 == 0 { return theme.foreground.opacity(theme.isDark ? 0.025 : 0.02) }
        return .clear
    }

    private func textAlignment(for alignment: AgentChatMarkdown.TableAlignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func frameAlignment(for alignment: AgentChatMarkdown.TableAlignment) -> Alignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func calloutBox(kind: AgentChatMarkdown.CalloutKind, text: AttributedString) -> some View {
        let accent = calloutAccent(for: kind)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: kind.symbol)
                    .font(.caption.weight(.semibold))
                Text(kind.title.uppercased())
                    .font(.caption2.weight(.bold))
                    .tracking(0.5)
            }
            .foregroundStyle(accent)
            if !text.characters.isEmpty {
                Text(text)
                    .font(.callout)
                    .frame(maxWidth: 640, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 640, alignment: .leading)
        .background(accent.opacity(theme.isDark ? 0.13 : 0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(accent).frame(width: 3)
                .padding(.vertical, 4)
        }
    }

    private func calloutAccent(for kind: AgentChatMarkdown.CalloutKind) -> Color {
        switch kind {
        case .note: theme.chatTint
        case .tip: theme.chatAdditionColor
        case .important: theme.chatSyntaxColor(ansiIndex: 5, darkFallback: 0xc397d8, lightFallback: 0x8250df)
        case .warning: theme.chatSyntaxColor(ansiIndex: 3, darkFallback: 0xf0c674, lightFallback: 0x9a6700)
        case .caution: theme.chatDeletionColor
        }
    }
}

/// A transcript may contain links supplied by tools. Opening the conversation
/// alone must not contact third-party servers.
private struct AgentChatResourceView: View {
    let url: URL
    let title: String
    let isImage: Bool
    let theme: GhosttyThemeColors
    @State private var loadImage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: isImage ? "photo" : "doc.text")
                    .foregroundStyle(theme.chatTint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.callout.weight(.medium)).lineLimit(2)
                    Text(url.host ?? "").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isImage && !loadImage {
                    Button("Load image") { loadImage = true }
                        .font(.callout)
                }
                Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                    .accessibilityLabel("Open \(title)")
            }
            if isImage && loadImage {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .empty: ProgressView().frame(maxWidth: .infinity)
                    case .success(let image):
                        image.resizable().scaledToFit().frame(maxHeight: 360)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel(title)
                    default:
                        Text("Couldn’t load image.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .background(theme.chatCodeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75))
        .frame(maxWidth: 640, alignment: .leading)
    }
}

private struct AgentChatCodeBlock: View, Equatable {
    let language: String?
    let code: String
    let theme: GhosttyThemeColors

    private var isDiffFence: Bool {
        guard let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return lang == "diff" || lang == "patch"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                AgentChatCopyButton(text: code)
            }
            .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 5)
            .background(theme.foreground.opacity(theme.isDark ? 0.035 : 0.03))
            Divider().opacity(0.25)
            if isDiffFence {
                AgentChatDiffLinesView(diff: AgentChatDiff.parse(code), maxLines: nil, theme: theme)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(AgentChatSyntaxHighlighter.cachedHighlight(code, language: language, theme: theme))
                        .font(.system(.callout, design: .monospaced))
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.chatCodeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 0.75))
    }
}

/// Coalesces Markdown parsing to ~10 Hz while tokens stream so long replies
/// render formatted Markdown without O(N²) main-thread reparses on every delta.
private struct AgentChatStreamingMarkdownView: View {
    let item: AgentChatItem
    let markdown: AgentChatMarkdown.Cache
    let theme: GhosttyThemeColors
    @State private var rendered: [AgentChatMarkdown.Block]
    @State private var lastRender = ContinuousClock.now

    init(item: AgentChatItem, markdown: AgentChatMarkdown.Cache, theme: GhosttyThemeColors) {
        self.item = item
        self.markdown = markdown
        self.theme = theme
        _rendered = State(initialValue: markdown.blocks(for: item))
    }

    var body: some View {
        AgentChatMarkdownView(blocks: rendered, theme: theme)
            .task(id: item.text) {
                let elapsed = lastRender.duration(to: .now)
                if elapsed < .milliseconds(100) {
                    try? await Task.sleep(for: .milliseconds(100) - elapsed)
                }
                guard !Task.isCancelled else { return }
                rendered = markdown.blocks(for: item)
                lastRender = .now
            }
    }
}

private struct AgentChatCopyButton: View {
    let text: String
    @State private var copied = false
    @State private var copyGeneration = 0

    #if os(macOS)
    private static let minHitHeight: CGFloat = 22
    #else
    private static let minHitHeight: CGFloat = 44
    #endif

    var body: some View {
        Button {
            AgentChatClipboard.copy(text)
            copied = true
            copyGeneration &+= 1
        } label: {
            Text(copied ? "Copied" : "Copy")
                .font(.caption.weight(.medium))
                .foregroundStyle(copied ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 6)
                .frame(minHeight: Self.minHitHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied" : "Copy")
        .task(id: copyGeneration) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

private enum AgentChatClipboard {
    static func copy(_ text: String) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }
}

/// Avoid competing with iOS's built-in long-press selection recognizer.
/// Select opens the native range editor in read-only mode.
private struct PassageMenu: ViewModifier {
    let explain: ((String?) -> Void)?
    let text: () -> String
    @State private var selecting = false

    @ViewBuilder func body(content: Content) -> some View {
        if let explain {
            content
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Select", systemImage: "selection.pin.in.out") { selecting = true }
                    Button("Why?", systemImage: "questionmark.bubble") { explain(text()) }
                }
                .accessibilityAction(named: "Select") { selecting = true }
                .accessibilityAction(named: "Why?") { explain(text()) }
                .sheet(isPresented: $selecting) {
                    VStack(spacing: 12) {
                        HStack {
                            Text("Select text").font(.headline)
                            Spacer()
                            Button("Done") { selecting = false }.keyboardShortcut(.cancelAction)
                        }
                        PassageSelection(text: text())
                    }
                    .padding()
                    #if os(macOS)
                    .frame(width: 500, height: 360)
                    #else
                    .presentationDetents([.medium, .large])
                    #endif
                }
        } else { content }
    }
}

#if os(macOS)
private struct PassageSelection: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.font = .systemFont(ofSize: 15)
            view.string = text
            view.selectAll(nil)
        }
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
#else
private struct PassageSelection: UIViewRepresentable {
    let text: String
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.text = text
        view.selectedRange = NSRange(location: 0, length: view.text.utf16.count)
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {}
}
#endif
