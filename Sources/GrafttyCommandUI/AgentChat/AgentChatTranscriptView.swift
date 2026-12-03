import SwiftUI
import GrafttyProtocol

/// Shared by Mac and mobile. The column stays readable in a wide pane and
/// yields its width to the device, including larger accessibility text.
struct AgentChatTranscriptView: View {
    let snapshot: AgentChatSnapshot
    let disclosureForeground: Color

    var body: some View {
        let rows = AgentChatPresentation.rows(snapshot.items)
        let currentStep = rows.last?.currentStep(in: snapshot)
        LazyVStack(alignment: .leading, spacing: 24) {
            ForEach(rows) { row in
                if row.isActivity {
                    AgentChatActivityRow(row: row, disclosureForeground: disclosureForeground,
                                         currentStep: row.id == rows.last?.id ? currentStep : nil)
                } else if let item = row.items.first {
                    AgentChatMessageRow(item: item)
                }
            }
            if snapshot.turnState == .active, snapshot.endedReason == nil, currentStep == nil {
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
        .padding(.horizontal, 20).padding(.vertical, 28)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct AgentChatMessageRow: View {
    let item: AgentChatItem

    var body: some View {
        switch item.kind {
        case .user:
            AgentChatUserMessage(id: item.id, text: item.text)
        case .agent:
            if item.isComplete {
                AgentChatMarkdownView(source: item.text).equatable()
            } else {
                Text(item.text).lineSpacing(4).textSelection(.enabled)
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
    @State private var fullHeight: CGFloat = 0
    @State private var collapsedHeight: CGFloat = 0

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: 40)
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .lineLimit(expanded ? nil : 9)
                    .textSelection(.enabled)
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
                        .frame(minHeight: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("agent.chat.message.\(id).expand")
                }
            }
            .lineSpacing(4)
            .padding(16)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Your message")
        }
    }

    /// These labels measure the same width without participating in layout.
    /// A character threshold cannot tell whether a prompt wraps on a phone.
    private func measuredText(lines: Int?, height: @escaping (CGFloat) -> Void) -> some View {
        Text(text).lineLimit(lines).fixedSize(horizontal: false, vertical: true)
            .hidden().accessibilityHidden(true).allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: height)
    }
}

struct AgentChatActivityRow: View {
    let row: AgentChatPresentation.Row
    let disclosureForeground: Color
    var currentStep: AgentChatItem? = nil
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(currentStep == nil ? "Work details" : "Working")
                    Text("\(row.items.count) \(row.items.count == 1 ? "step" : "steps")")
                }
                .font(.callout).foregroundStyle(disclosureForeground)
                .frame(minHeight: 44, alignment: .leading)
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
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(row.items) { item in
                        AgentChatActivityItem(item: item)
                    }
                }
                .padding(.leading, 18)
                .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1) }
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
        VStack(alignment: .leading, spacing: 8) {
            Label {
                if item.kind == .reasoning, item.isComplete {
                    AgentChatMarkdownView(source: item.text).equatable().font(.callout)
                } else {
                    Text(item.text)
                        .font(item.kind == .command || item.kind == .fileChange
                              ? .system(.callout, design: .monospaced) : .callout)
                        .textSelection(.enabled)
                }
            } icon: {
                Image(systemName: symbol).frame(width: 18)
            }
            .foregroundStyle(.secondary)
            if let detail = item.detail, !detail.isEmpty {
                Button(showOutput ? "Hide output" : "Show output") { showOutput.toggle() }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("agent.chat.output.\(item.id).expand")
                if showOutput {
                    ScrollView(.horizontal) {
                        Text(detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .padding(12)
                    }
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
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
                    }
                }
            }
        case .quote:
            Text(block.text).foregroundStyle(.secondary).padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.2)).frame(width: 3) }
        case .code(let language):
            VStack(alignment: .leading, spacing: 0) {
                if let language, !language.isEmpty {
                    Text(language).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 14).padding(.top, 10)
                }
                ScrollView(.horizontal) {
                    Text(String(block.text.characters))
                        .font(.system(.callout, design: .monospaced))
                        .fixedSize(horizontal: true, vertical: false).padding(14)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08)))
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
