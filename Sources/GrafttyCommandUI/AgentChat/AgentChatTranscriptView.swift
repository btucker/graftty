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
    let disclosureForeground: Color

    var body: some View {
        let rows = AgentChatPresentation.rows(snapshot.items)
        let currentStep = rows.last?.currentStep(in: snapshot)
        LazyVStack(alignment: .leading, spacing: 20) {
            ForEach(rows) { row in
                if row.isActivity {
                    AgentChatActivityRow(row: row, disclosureForeground: disclosureForeground,
                                         currentStep: row.id == rows.last?.id ? currentStep : nil)
                        .equatable()
                } else if let item = row.items.first {
                    AgentChatMessageRow(item: item)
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

    var body: some View {
        switch item.kind {
        case .user:
            AgentChatUserMessage(id: item.id, text: item.text, isSteered: item.isSteer == true)
        case .agent:
            if item.isComplete {
                AgentChatMarkdownView(source: item.text).equatable()
            } else {
                AgentChatStreamingMarkdownView(source: item.text)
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
    @State private var collapsedHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isSteered {
                Label("Sent while working", systemImage: "arrow.turn.down.right")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(text)
                .lineLimit(expanded ? nil : 9)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    measuredText(lines: nil) { fullHeight = $0 }
                    measuredText(lines: 9) { collapsedHeight = $0 }
                }
            if fullHeight > collapsedHeight + 1 {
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

    /// These labels measure the same width without participating in layout.
    /// A character threshold cannot tell whether a prompt wraps on a phone.
    private func measuredText(lines: Int?, height: @escaping (CGFloat) -> Void) -> some View {
        Text(text).lineLimit(lines).fixedSize(horizontal: false, vertical: true)
            .hidden().accessibilityHidden(true).allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: height)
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
    private static let disclosureMinHeight: CGFloat = 32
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
                    Text(currentStep == nil ? row.summary : "Working")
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
            if !expanded, let currentStep {
                Text(currentStep.text).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).padding(.leading, 18)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(row.items) { item in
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
            Label {
                if item.kind == .reasoning {
                    if item.isComplete {
                        AgentChatMarkdownView(source: item.text).equatable()
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        AgentChatStreamingMarkdownView(source: item.text)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else if item.kind == .command {
                    Text(item.text)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                } else if item.kind == .fileChange {
                    Text(item.text)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.85))
                        .textSelection(.enabled)
                } else {
                    Text(item.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } icon: {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
            }
            if let detail = item.detail, !detail.isEmpty {
                HStack(spacing: 12) {
                    Button(showOutput ? "Hide output" : "Show output") { showOutput.toggle() }
                        .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.tint)
                        .accessibilityIdentifier("agent.chat.output.\(item.id).expand")
                    if showOutput {
                        AgentChatCopyButton(text: detail)
                    }
                }
                .padding(.leading, 24)
                if showOutput {
                    ScrollView(.horizontal) {
                        Text(detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .padding(10)
                    }
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.leading, 24)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Command output")
                }
            }
        }
    }
}

struct AgentChatMarkdownView: View, Equatable {
    let source: String

    var body: some View {
        let blocks = AgentChatMarkdown.blocks(source)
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
    let source: String
    @State private var rendered: String
    @State private var lastRender = ContinuousClock.now

    init(source: String) {
        self.source = source
        _rendered = State(initialValue: source)
    }

    var body: some View {
        AgentChatMarkdownView(source: rendered).equatable()
            .task(id: source) {
                let elapsed = lastRender.duration(to: .now)
                if elapsed < .milliseconds(100) {
                    try? await Task.sleep(for: .milliseconds(100) - elapsed)
                }
                guard !Task.isCancelled else { return }
                rendered = source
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
