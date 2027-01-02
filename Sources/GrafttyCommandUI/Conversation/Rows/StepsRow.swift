import GrafttyProtocol
import SwiftUI

/// The steps between two messages: one line, and below it the steps once it is open.
struct StepsRow: View {
    let group: ConversationStepGroup
    let part: ConversationPart
    let context: ConversationRowContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let detail = part.place.detail {
            StepDetail(piece: detail, part: part, context: context)
        } else if part.place.index > 0 {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(group.entries) { entry in
                    switch entry.body {
                    case .step(let step): StepLine(record: entry, step: step, part: part, context: context)
                    case .message(let note):
                        Text(note.text).conversationText(context.metrics.body).foregroundStyle(context.palette.text)
                            .textSelection(.enabled).leading().padding(ConversationMetrics.stepPadding)
                    default: EmptyView()
                    }
                }
            }
            .padding(.leading, ConversationMetrics.stepIndent)
        } else if group.steps.isEmpty {
            #if os(macOS)
            ActivityLine(group: group, since: part.setting.workingSince, context: context)
                .conversationText(context.metrics.small)
                .foregroundStyle(context.palette.quiet)
            #else
            PhoneActivityLine(group: group, since: part.setting.workingSince, context: context)
            #endif
        } else {
            summary
        }
    }

    private var isOpen: Bool { context.open.ids.contains(part.id) }

    private var summary: some View {
        Button { context.open.toggle(part.id, in: part.id) } label: {
            #if os(macOS)
            line
            #else
            if group.isCurrent { PhoneActivityLine(group: group, since: part.setting.workingSince, context: context) } else { line }
            #endif
        }
        .buttonStyle(ConversationQuietStyle(context: context))
        .accessibilityValue(isOpen ? "Open" : "Closed")
        .leading()
    }

    private var line: some View {
        HStack(spacing: 0) {
            Image(systemName: "chevron.right").imageScale(.small)
                .rotationEffect(.degrees(isOpen ? 90 : 0))
                .animation(ConversationMotion.animation(ConversationMotion.arrow, reduceMotion: reduceMotion), value: isOpen)
                .frame(width: ConversationMetrics.stepIndent, alignment: .leading)
                .accessibilityHidden(true)
            if group.isCurrent {
                ActivityLine(group: group, since: part.setting.workingSince, context: context)
            } else {
                Text(ConversationStepText.summary(group)).multilineTextAlignment(.leading)
            }
        }
        .conversationText(context.metrics.small)
        .padding(.vertical, ConversationMetrics.spaceAfterName)
    }
}

private struct StepLine: View {
    let record: ConversationRecord
    let step: ConversationStep
    let part: ConversationPart
    let context: ConversationRowContext

    private var isOpen: Bool { context.open.outputs[record.id] != nil }

    private var by: String { if case .subagent(_, let name?) = record.actor { name + ": " } else { "" } }

    var body: some View {
        Button { context.open.toggleStep(record, in: part.id, load: { [model = context.model] in await model.detail($0, offset: $1) }) } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ConversationMetrics.codeRadius) {
                    Text(by + ConversationStepText.name(step)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    outcome.fontWeight(ConversationMetrics.strong).fixedSize()
                }
                .conversationText(context.metrics.stepCode, design: .monospaced)
                if let approval = ConversationStepText.approval(step) {
                    Text(approval).conversationText(context.metrics.small).multilineTextAlignment(.leading)
                }
            }
            .padding(ConversationMetrics.stepPadding)
        }
        .buttonStyle(ConversationQuietStyle(context: context, fills: true))
        .accessibilityValue(isOpen ? "Open" : "Closed")
        .contextMenu {
            if let command = step.command { Button("Copy Command") { ConversationClipboard.copy(ConversationStepText.command(command)) } }
            if let output = context.open.outputs[record.id]?.copyText { Button("Copy Output") { ConversationClipboard.copy(output) } }
        }
    }

    @ViewBuilder private var outcome: some View {
        if step.state == .failed {
            Text("Failed").foregroundStyle(context.palette.failed)
        } else if step.state == .stopped {
            Text("Stopped").foregroundStyle(context.palette.text)
        } else if step.added != nil || step.removed != nil {
            ChangedLines(added: step.added, removed: step.removed, context: context)
        }
    }
}

struct ChangedLines: View {
    let added: Int?
    let removed: Int?
    let context: ConversationRowContext

    var body: some View {
        HStack(spacing: ConversationMetrics.smallRadius) {
            if let added { Text("+\(added)").foregroundStyle(context.palette.added).accessibilityLabel("\(added) lines added") }
            if let removed { Text("−\(removed)").foregroundStyle(context.palette.removed).accessibilityLabel("\(removed) lines removed") }
        }
    }
}
