import GrafttyProtocol
import SwiftUI

/// Every question of an ask with its choices, and what the picked ones change.
struct AskChoices: View {
    let content: AskContent
    let answer: AskAnswer
    let style: AskStyle
    let submit: () -> Void
    @FocusState private var focused: Row?

    private struct Row: Hashable {
        let question: Int
        let choice: Int
    }

    private var metrics: AskMetrics { style.metrics }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.gap) {
            ForEach(content.questions.indices, id: \.self) { index in
                let question = content.questions[index]
                if content.questions.count > 1 { heading(question) }
                if question.multiSelect { quiet("Pick any that apply") }
                if question.choices.isEmpty {
                    AskTextAnswer(question: question, answer: answer, style: style, submit: submit)
                } else {
                    choices(question, at: index)
                }
                ForEach(answer.picked(in: question), id: \.label) { AskFacts(facts: $0.facts, style: style) }
            }
        }
        .disabled(!answer.canEdit)
    }

    @ViewBuilder private func heading(_ question: AskContent.Question) -> some View {
        Text(question.text).askText(metrics.shared.body, ConversationMetrics.strong).foregroundStyle(style.palette.text)
            .padding(.horizontal, metrics.textInset).accessibilityAddTraits(.isHeader)
    }

    private func quiet(_ text: String) -> some View {
        Text(text).askText(metrics.shared.small).foregroundStyle(style.palette.quiet).padding(.horizontal, metrics.textInset)
    }

    private func choices(_ question: AskContent.Question, at index: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(question.choices.indices, id: \.self) { number in
                let choice = question.choices[number], row = Row(question: index, choice: number)
                AskChoiceRow(choice: choice, isPicked: answer.isPicked(choice, in: question), multiSelect: question.multiSelect, style: style) {
                    answer.toggle(choice, in: question, of: content)
                }
                .focused($focused, equals: row)
                .onKeyPress(.upArrow) { move(from: row, by: -1) }
                .onKeyPress(.downArrow) { move(from: row, by: 1) }
                .accessibilityIdentifier("conversation.ask.choice.\(index).\(number)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question.text)
    }

    private func move(from row: Row, by step: Int) -> KeyPress.Result {
        let rows = content.questions.indices.flatMap { question in
            content.questions[question].choices.indices.map { Row(question: question, choice: $0) }
        }
        guard let index = rows.firstIndex(of: row), rows.indices.contains(index + step) else { return .ignored }
        focused = rows[index + step]
        return .handled
    }
}

private struct AskTextAnswer: View {
    let question: AskContent.Question
    let answer: AskAnswer
    let style: AskStyle
    let submit: () -> Void
    @State private var isFocused = false

    var body: some View {
        AskNote(text: Binding(get: { answer.texts[question.id] ?? "" }, set: { answer.texts[question.id] = $0 }),
                isFocused: $isFocused, prompt: "Write your answer", metrics: style.metrics, theme: style.theme, palette: style.palette, submit: submit)
    }
}

private struct AskChoiceRow: View {
    let choice: AskContent.Choice
    let isPicked: Bool
    let multiSelect: Bool
    let style: AskStyle
    let toggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        let metrics = style.metrics, shape = RoundedRectangle(cornerRadius: metrics.shared.choiceRadius)
        Button(action: toggle) {
            HStack(alignment: .top, spacing: metrics.markGap) {
                mark.frame(height: metrics.shared.body.line)
                VStack(alignment: .leading, spacing: 0) {
                    Text(choice.name).askText(metrics.shared.body, ConversationMetrics.strong).foregroundStyle(style.palette.text)
                        .background {
                            if isPicked {
                                GeometryReader { Color.clear.preference(key: AskPickedNameKey.self, value: AskPickedNameKey.place(of: $0)) }
                            }
                        }
                    if let about = choice.about {
                        Text(about).askText(metrics.shared.small).foregroundStyle(style.palette.quiet)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(metrics.choiceInsets)
            .frame(minHeight: metrics.choiceMinHeight)
            .background(isPicked ? style.theme.background : isHovered ? style.theme.background.opacity(0.25) : .clear, in: shape)
            .overlay(shape.strokeBorder(isPicked ? style.palette.yours : .clear, lineWidth: metrics.shared.questionOutline))
            .contentShape(shape)
        }
        .buttonStyle(AskPressStyle())
        .onHover { isHovered = $0 }
        .accessibilityLabel([choice.name, choice.about].compactMap(\.self).joined(separator: ". "))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    @ViewBuilder private var mark: some View {
        let metrics = style.metrics
        let shape = RoundedRectangle(cornerRadius: multiSelect ? metrics.mark / 4 : metrics.mark / 2, style: .circular)
        shape.strokeBorder(isPicked ? style.palette.yours : style.palette.quiet, lineWidth: isPicked ? metrics.pickedMarkLine : metrics.markLine)
            .background(isPicked ? style.palette.sunk : .clear, in: shape)
            .frame(width: metrics.mark, height: metrics.mark)
            .accessibilityHidden(true)
    }
}

/// Where the first picked choice shows its name. Nil while every one is scrolled away.
struct AskPickedNameKey: PreferenceKey {
    static let space = "conversation.ask"
    static let defaultValue: CGPoint? = nil
    static func reduce(value: inout CGPoint?, nextValue: () -> CGPoint?) { value = value ?? nextValue() }

    static func place(of name: GeometryProxy) -> CGPoint? {
        guard name.bounds(of: .scrollView)?.intersects(CGRect(origin: .zero, size: name.size)) == true else { return nil }
        return name.frame(in: .named(space)).origin
    }
}

/// What a choice changes, in lists that are never cut.
struct AskFacts: View {
    let facts: [AskContent.Facts]
    let style: AskStyle

    var body: some View {
        if !facts.isEmpty {
            VStack(alignment: .leading, spacing: style.metrics.gap) {
                ForEach(facts.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 0) {
                        if let title = facts[index].title {
                            Text(title).askText(style.metrics.shared.small, ConversationMetrics.strong).accessibilityAddTraits(.isHeader)
                        }
                        ForEach(facts[index].lines.indices, id: \.self) { line in
                            Text(facts[index].lines[line]).askText(style.metrics.shared.small).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .foregroundStyle(style.palette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, style.metrics.textInset)
            .accessibilityElement(children: .contain)
        }
    }
}
