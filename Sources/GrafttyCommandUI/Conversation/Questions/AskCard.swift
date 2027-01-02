import GrafttyProtocol
import SwiftUI

/// The question beside a panel, or in a wide window. Its words scroll, and its buttons stay.
struct AskCard: View {
    let actions: AskActions
    let style: AskStyle
    @State private var isNoteFocused = false

    private var content: AskContent { actions.content }
    private var answer: AskAnswer { actions.answer }
    private var metrics: AskMetrics { style.metrics }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: metrics.shared.questionRadius)
        VStack(alignment: .leading, spacing: metrics.fieldGap) {
            AskFit {
                ScrollView { words }.scrollBounceBehavior(.basedOnSize)
            }
            footer.layoutPriority(1)
        }
        .padding(metrics.cardInsets)
        .background(style.palette.raised, in: shape)
        .overlay(shape.strokeBorder(style.palette.needsYou, lineWidth: metrics.shared.questionOutline).allowsHitTesting(false))
        .padding(metrics.outerInsets)
        .frame(maxWidth: ConversationMetrics.maximumBoxWidth)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.ask")
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: metrics.gap) {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if let asker = content.asker {
                        Text("\(asker) asks").askText(metrics.shared.small).foregroundStyle(style.palette.quiet)
                    }
                    Text(content.title).askText(metrics.shared.questionTitle, ConversationMetrics.strong).foregroundStyle(style.palette.text)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    AskProblem(answer: answer, style: style)
                }
                .padding(.horizontal, metrics.textInset)
                AskDetail(content: content, answer: answer, style: style) { actions.model.panel = .diff(answer.askID) }
            }
            if let panel = actions.panel, actions.model.panel != panel {
                AskButton(title: content.plan != nil ? "Open the plan" : "Show the picture", look: .quiet, style: style) { actions.model.panel = panel }
                    .accessibilityIdentifier("conversation.ask.panel")
            }
            switch content.answer {
            case .choices: AskChoices(content: content, answer: answer, style: style, submit: actions.sendOnReturn)
            case .buttons: EmptyView()
            case .terminal: AskTerminalNote(agentName: actions.host.agentName, style: style)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: metrics.footGap) {
            if content.answer != .terminal {
                AskNote(text: Binding(get: { answer.note }, set: { answer.note = $0 }), isFocused: $isNoteFocused, prompt: actions.notePrompt,
                        metrics: metrics, theme: style.theme, palette: style.palette, submit: actions.sendOnReturn)
                    .disabled(!answer.canEdit)
            }
            if content.answer == .buttons, let rule = content.sessionRule { AskRule(rule: rule, style: style) }
            AskButtonRow(gap: metrics.buttonGap) {
                AskButton(title: "Write a message instead", look: .quiet, style: style, action: actions.writeMessage)
                    .accessibilityIdentifier("conversation.ask.fold")
                if actions.offersTerminal, let open = actions.host.openTerminal {
                    AskButton(title: "Open terminal", look: content.answer == .terminal ? .main : .outlined, style: style, action: open)
                        .accessibilityIdentifier("conversation.ask.terminal")
                }
                switch content.answer {
                case .choices:
                    AskButton(title: actions.sendTitle, look: .main, style: style, action: actions.send)
                        .disabled(!actions.canSend)
                        .accessibilityIdentifier("conversation.ask.send")
                case .buttons:
                    AskApprovalButtons(actions: actions, style: style)
                case .terminal:
                    EmptyView()
                }
            }
        }
    }
}

/// Approve, Decline, and the session's rule when the agent named it.
struct AskApprovalButtons: View {
    let actions: AskActions
    let style: AskStyle
    var isWide = false

    var body: some View {
        Group {
            if actions.content.sessionRule != nil { button("Allow for this session", .acceptForSession, .outlined, "session") }
            button("Decline", .decline, .outlined, "decline")
            button("Approve", .accept, .main, "approve")
        }
        .disabled(!actions.answer.canEdit)
    }

    private func button(_ name: String, _ decision: AgentChatDecision, _ look: AskButton.Look, _ id: String) -> some View {
        AskButton(title: actions.approvalTitle(decision, name), look: look, style: style, isWide: isWide) { actions.send(approving: decision) }
            .accessibilityIdentifier("conversation.ask.\(id)")
    }
}

/// Names the exact rule that Allow for this session adds.
struct AskRule: View {
    let rule: String
    let style: AskStyle

    var body: some View {
        let shared = style.metrics.shared
        let name = Text(verbatim: AskDetail.visible(rule)).font(.system(size: shared.stepCode.size, design: .monospaced)).foregroundStyle(style.palette.text)
        Text("Allowing it for this session covers \(name)")
            .askText(shared.detail).foregroundStyle(style.palette.quiet)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, style.metrics.textInset)
            .accessibilityIdentifier("conversation.ask.rule")
    }
}

struct AskProblem: View {
    let answer: AskAnswer
    let style: AskStyle

    var body: some View {
        if let problem = answer.problem {
            HStack(alignment: .top, spacing: style.metrics.markGap) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(style.palette.failed).accessibilityHidden(true)
                Text("\(Text(problem.title).fontWeight(ConversationMetrics.strong)) \(problem.text)")
                    .foregroundStyle(style.palette.text).fixedSize(horizontal: false, vertical: true)
            }
            .askText(style.metrics.shared.small)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("conversation.ask.problem")
        }
    }
}

struct AskTerminalNote: View {
    let agentName: String
    let style: AskStyle

    var body: some View {
        Text("\(agentName) can’t take this answer through Chat. Answer it in its terminal.")
            .askText(style.metrics.shared.small).foregroundStyle(style.palette.text)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, style.metrics.textInset)
            .accessibilityIdentifier("conversation.ask.elsewhere")
    }
}
