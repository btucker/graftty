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
    let disclosureForeground: Color

    var body: some View {
        let rows = presentation.rows
        let currentStep = rows.last?.currentStep(in: snapshot)
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(rows) { row in
                if row.isActivity {
                    AgentChatActivityRow(row: row, disclosureForeground: disclosureForeground,
                                         currentStep: row.id == rows.last?.id ? currentStep : nil)
                        .equatable()
                } else if let item = row.items.first {
                    AgentChatMessageRow(item: item, markdown: markdown)
                        .padding(.top, item.kind == .user && item.id != rows.first?.id ? 6 : 0)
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

private struct AgentChatMessageRow: View {
    let item: AgentChatItem
    let markdown: AgentChatMarkdown.Cache

    var body: some View {
        switch item.kind {
        case .user:
            AgentChatUserMessage(id: item.id, text: AgentChatPresentation.userText(item.text), isSteered: item.isSteer == true)
        case .agent:
            if item.isComplete {
                AgentChatMarkdownView(blocks: markdown.blocks(for: item))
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

/// Variant 1: unbordered recessed left-aligned prompt block that shares the
/// transcript's single reading axis without extra chrome or eyebrows.
struct AgentChatUserMessage: View {
    let id: String
    let text: String
    var isSteered = false
    @State private var expanded = false
    @State private var fullHeight: CGFloat = 0
    @State private var lineHeight: CGFloat = 0

    private var collapsedHeight: CGFloat { 9 * lineHeight + 8 * 4 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isSteered {
                Label("Sent while working", systemImage: "arrow.turn.down.right")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullHeight = $0 }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(maxHeight: expanded || lineHeight == 0 ? nil : collapsedHeight, alignment: .topLeading)
                .clipped()
                .background {
                    // Measure one glyph at the actual environment font and Dynamic Type size.
                    Text("M").fixedSize().hidden().accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { lineHeight = $0 }
                }
            if lineHeight > 0 && fullHeight > collapsedHeight + 1 {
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
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .leading) {
            if isSteered { Capsule().fill(.orange.opacity(0.65)).frame(width: 2).padding(.vertical, 6) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isSteered ? "Message sent while working" : "Your message")
    }


}

struct AgentChatActivityRow: View, Equatable {
    let row: AgentChatPresentation.Row
    let disclosureForeground: Color
    var currentStep: AgentChatItem? = nil
    @State private var expanded = false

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
                .font(.callout).foregroundStyle(disclosureForeground)
                .frame(minHeight: Self.disclosureMinHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("agent.chat.activity.\(row.id)")
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.steps) { item in
                        AgentChatActivityItem(item: item)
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
    @State private var showOutput = false

    private var output: String? {
        if let detail = item.detail, !detail.isEmpty { return detail }
        // The compact row retains a way to read its full text.
        return item.text.count > 80 || item.text.contains("\n") || item.kind == .reasoning || item.kind == .agent ? item.text : nil
    }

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
                Text(item.text)
                    .font(item.kind == .command ? .system(.callout, design: .monospaced) : .callout)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                if output != nil {
                    Button(showOutput ? "Hide output" : "Show output") { showOutput.toggle() }
                        .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.tint)
                        .accessibilityIdentifier("agent.chat.output.\(item.id).expand")
                }
            }
            if showOutput, let output {
                AgentChatOutputView(text: output).padding(.leading, 22)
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

struct AgentChatMarkdownView: View {
    let blocks: [AgentChatMarkdown.Block]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index])
            }
        }
        .lineSpacing(4)
        .textSelection(.enabled)
    }

    @ViewBuilder private func block(_ block: AgentChatMarkdown.Block) -> some View {
        switch block.kind {
        case .paragraph:
            Text(block.text).frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level):
            Text(block.text).font(level <= 2 ? .title3.weight(.semibold) : .headline)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .bullet:
            listItem(block, marker: "•")
        case .numbered(let number):
            listItem(block, marker: "\(number).")
        case .listContinuation:
            Text(block.text).frame(maxWidth: .infinity, alignment: .leading)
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
            Text(block.text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(block.depth) * 18)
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
    @State private var rendered: AgentChatItem
    @State private var lastRender = ContinuousClock.now

    init(item: AgentChatItem, markdown: AgentChatMarkdown.Cache) {
        self.item = item
        self.markdown = markdown
        _rendered = State(initialValue: item)
    }

    var body: some View {
        AgentChatMarkdownView(blocks: markdown.blocks(for: rendered))
            .task(id: item.text) {
                let elapsed = lastRender.duration(to: .now)
                if elapsed < .milliseconds(100) {
                    try? await Task.sleep(for: .milliseconds(100) - elapsed)
                }
                guard !Task.isCancelled else { return }
                rendered = item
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
