import SwiftUI
import GrafttyProtocol
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Shared by Mac and mobile. The column stays readable in a wide pane and
/// yields its width to the device, including larger accessibility text.
struct AgentChatTranscriptView: View {
    let snapshot: AgentChatSnapshot
    let presentation: AgentChatPresentation.Transcript
    let markdown: AgentChatMarkdown.Cache
    let explanations: FiveWhysHistory
    let disclosureForeground: Color
    @State private var why: FiveWhysHistory.Trail?

    private func explain(_ item: AgentChatItem, passage: String? = nil) {
        guard let context = FiveWhysContext(reply: item, passage: passage, items: snapshot.items) else { return }
        let trail = explanations.open(context, binding: snapshot.binding)
        why = trail
        Task { await trail.askIfNew() }
    }

    var body: some View {
        let rows = presentation.rows
        let currentStep = rows.last?.currentStep(in: snapshot)
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(rows) { row in
                if row.isHidden { EmptyView() }
                else if row.isActivity {
                    AgentChatActivityRow(row: row, disclosureForeground: disclosureForeground,
                                         currentStep: row.id == rows.last?.id ? currentStep : nil)
                        .equatable()
                        .environment(\.chatExplainActivity, snapshot.canAskWhy ? explain : nil)
                } else if let item = row.items.first {
                    AgentChatMessageRow(item: item, markdown: markdown, explain: snapshot.canAskWhy ? { passage in
                        explain(item, passage: passage)
                    } : nil)
                        .padding(.top, item.kind == .user && item.id != rows.first?.id ? 16 : 0)
                }
            }
            if snapshot.queuedMessages == nil, snapshot.turnState == .active,
               snapshot.endedReason == nil, currentStep == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Working…").font(.callout).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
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
        .padding(.horizontal, 20).padding(.top, 24).padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct ChatPreviewKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) -> Void)? = nil
}

public extension EnvironmentValues {
    var openChatPreview: (@MainActor @Sendable (String) -> Void)? {
        get { self[ChatPreviewKey.self] }
        set { self[ChatPreviewKey.self] = newValue }
    }
}

private struct AgentChatMessageRow: View {
    @Environment(\.openChatPreview) private var openPreview
    let item: AgentChatItem
    let markdown: AgentChatMarkdown.Cache
    let explain: ((String?) -> Void)?

    var body: some View {
        switch item.kind {
        case .user:
            let parts = AgentChatPresentation.promptParts(item.text)
            ForEach(parts.indices, id: \.self) { index in
                switch parts[index] {
                case .user(let prompt):
                    AgentChatUserMessage(id: item.id, text: prompt)
                case .notes(let sender, let messages):
                    DisclosureGroup(messages.count == 1 ? "\(sender) sent a note" : "\(sender) sent \(messages.count) notes") {
                        ForEach(messages.indices, id: \.self) { index in
                            Text(messages[index]).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.font(.callout).foregroundStyle(.secondary)
                }
            }
        case .agent:
            if item.isComplete {
                AgentChatMarkdownView(blocks: markdown.blocks(for: item)).environment(\.chatExplainPassage, explain)
                if let files = item.cloudPreviews, let first = files.first, let openPreview {
                    Button { openPreview(item.id) } label: {
                        Label(files.count == 1 ? "Preview \(first.filename)" : "Preview \(files.count) files",
                              systemImage: "doc.richtext")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                AgentChatStreamingMarkdownView(item: item, markdown: markdown)
            }
        case .notice:
            Label(item.text, systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }
}

struct AgentChatUserMessage: View {
    let id: String
    let text: String
    @State private var expanded = false
    @State private var collapsedHeight: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .onPreferenceChange(Text.LayoutKey.self) { layouts in
                    guard let layout = layouts.first?.layout, layout.count > 9 else {
                        collapsedHeight = nil
                        return
                    }
                    let ninth = layout[8]
                    collapsedHeight = ceil(ninth.origin.y + ninth.typographicBounds.descent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(maxHeight: expanded ? nil : collapsedHeight, alignment: .topLeading)
                .clipped()
            if collapsedHeight != nil {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(expanded ? "Show less" : "Show more")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 30)
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("agent.chat.message.\(id).expand")
            }
        }
        .lineSpacing(4)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.055)).padding(.horizontal, -12) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your message")
    }
}

struct AgentChatActivityRow: View, Equatable {
    let row: AgentChatPresentation.Row
    let disclosureForeground: Color
    var currentStep: AgentChatItem? = nil
    @State private var expanded = false
    @Environment(\.chatExplainActivity) private var explainActivity

    private func action(for item: AgentChatItem?) -> ((String?) -> Void)? {
        guard let item, item.isComplete, let explainActivity else { return nil }
        return { explainActivity(item, $0) }
    }


    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row
            && lhs.disclosureForeground == rhs.disclosureForeground
            && lhs.currentStep == rhs.currentStep
    }

    #if os(macOS)
    private static let disclosureMinHeight: CGFloat = 26
    #else
    private static let disclosureMinHeight: CGFloat = 44
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(currentStep.map { step in row.steps.first { $0.id == step.id }?.text ?? "Working…" } ?? row.summary)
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
            .modifier(PassageMenu(explain: action(for: row.items.last), text: { row.summary }))
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.steps) { item in
                        AgentChatActivityItem(item: item, explain: action(for: item)) {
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

private struct AgentChatActivityItem: View {
    let item: AgentChatItem
    let explain: ((String?) -> Void)?
    let original: () -> String
    @State private var showOutput = false

    @State private var showStep = false

    private var symbol: String {
        switch item.kind {
        case .command: "terminal"
        case .fileChange: "doc.badge.plus"
        case .reasoning: "text.alignleft"
        default: "wrench.and.screwdriver"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
                Button { showStep.toggle() } label: {
                    Text(item.text)
                        .font(item.kind == .command ? .system(.callout, design: .monospaced) : .callout)
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Show step details")
                .popover(isPresented: $showStep) {
                    ScrollView { Text(original()).textSelection(.enabled).padding() }
                        .frame(idealWidth: 360, idealHeight: 180)
                }
                if item.detail?.isEmpty == false {
                    Button(showOutput ? "Hide output" : "Show output") { showOutput.toggle() }
                        .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.tint)
                        .accessibilityIdentifier("agent.chat.output.\(item.id).expand")
                }
            }
            .modifier(PassageMenu(explain: explain, text: original))
            if showOutput, let output = item.detail {
                AgentChatOutputView(text: output).padding(.leading, 22)
                    .modifier(PassageMenu(explain: explain, text: { output }))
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                AgentChatResourceView(url: url, title: String(block.text.characters), isImage: block.kind == .image)
                    .id(url)
            }
        case .paragraph:
            Text(block.text).frame(maxWidth: 640, alignment: .leading)
        case .heading(let level):
            Text(block.text).font(level <= 2 ? .title3.weight(.semibold) : .headline)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .bullet:
            listItem(block, marker: "•")
        case .numbered(let number):
            listItem(block, marker: "\(number).")
        case .listContinuation:
            Text(block.text).frame(maxWidth: 640, alignment: .leading)
                .padding(.leading, CGFloat(block.depth) * 18 + 26)
        case .table:
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 20, verticalSpacing: 8) {
                    ForEach(block.tableRows.indices, id: \.self) { row in
                        GridRow {
                            ForEach(block.tableRows[row].indices, id: \.self) { column in
                                Text(block.tableRows[row][column])
                                    .fontWeight(row == 0 ? .semibold : .regular)
                            }
                        }
                        if row == 0, block.tableRows.count > 1 {
                            Divider().opacity(0.45)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        case .quote:
            Text(block.text).foregroundStyle(.secondary).padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.2)).frame(width: 2) }
        case .code(let language):
            AgentChatCodeBlock(language: language, code: String(block.text.characters))
        }
    }

    private func listItem(_ block: AgentChatMarkdown.Block, marker: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(marker).frame(minWidth: 18, alignment: .trailing).accessibilityHidden(block.kind == .bullet)
            Text(block.text).frame(maxWidth: 640, alignment: .leading)
        }
        .padding(.leading, CGFloat(block.depth) * 18)
    }
}

/// A transcript may contain links supplied by tools. Opening the conversation
/// alone must not contact third-party servers.
private struct AgentChatResourceView: View {
    let url: URL
    let title: String
    let isImage: Bool
    @State private var loadImage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: isImage ? "photo" : "doc.text")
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
                            .accessibilityLabel(title)
                    default:
                        Text("Couldn’t load image.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 640, alignment: .leading)
    }
}

private struct AgentChatCodeBlock: View {
    let language: String?
    let code: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let language, !language.isEmpty {
                    Text(language).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                AgentChatCopyButton(text: code)
            }
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12).padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Coalesces Markdown parsing to ~10 Hz while tokens stream so long replies
/// render formatted Markdown without O(N²) main-thread reparses on every delta.
private struct AgentChatStreamingMarkdownView: View {
    let item: AgentChatItem
    let markdown: AgentChatMarkdown.Cache
    @State private var rendered: [AgentChatMarkdown.Block]?
    @State private var lastRender = ContinuousClock.now

    var body: some View {
        AgentChatMarkdownView(blocks: rendered ?? markdown.blocks(for: item))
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
