import GrafttyProtocol
import SwiftUI

/// What the row beneath the box says. What the agent does not report is nil.
struct SessionControlValues: Equatable {
    struct Value: Equatable {
        let text: String
        let canChange: Bool
    }

    let mode: Value?
    let model: Value?
    let contextUsed: Double?

    var isEmpty: Bool { mode == nil && model == nil && contextUsed == nil }

    init(_ settings: ConversationSettings, choices: [SentState.Setting: String]) {
        mode = (choices[.mode] ?? settings.mode).map { mode in
            .init(text: settings.modes.label(of: mode), canChange: settings.canSet(.mode) && !settings.offeredModes.isEmpty)
        }
        let words = [settings.chosenModel(choices).map(settings.models.label), settings.chosenEffort(choices).map(Self.effortLabel)].compactMap { $0 }
        model = words.isEmpty ? nil : .init(text: words.joined(separator: " · "), canChange: !settings.modelSections(choices).isEmpty)
        contextUsed = settings.contextUsed
    }

    /// Agents report only the name they use themselves.
    static func effortLabel(_ effort: String) -> String { effort.prefix(1).uppercased() + effort.dropFirst() }
}

private extension [ConversationChoice] {
    func label(of id: String) -> String { first { $0.id == id }?.label ?? id }
}

extension ConversationSettings {
    /// An agent with this capability shares its session with its terminal.
    static let appliesInTerminal = "settingsApplyInTerminal"

    fileprivate func canSet(_ setting: SentState.Setting) -> Bool {
        switch setting {
        case .model: capabilities.contains("setModel")
        case .effort: capabilities.contains("setEffort")
        case .mode: capabilities.contains("setMode")
        }
    }

    fileprivate var offeredModes: [ConversationChoice] { modes.filter { $0.id != "bypassPermissions" } }

    fileprivate func chosenModel(_ choices: [SentState.Setting: String]) -> String? { choices[.model] ?? model }

    /// Nil when the model is known to have none.
    fileprivate func chosenEffort(_ choices: [SentState.Setting: String]) -> String? {
        let effort = choices[.effort] ?? effort
        guard let known = models.first(where: { $0.id == chosenModel(choices) }) else { return effort }
        return known.efforts.isEmpty ? nil : effort
    }

    fileprivate func modelSections(_ choices: [SentState.Setting: String]) -> [MessageBoxMenu.Section] {
        let model = chosenModel(choices), effort = chosenEffort(choices), efforts = models.first { $0.id == model }?.efforts ?? []
        var sections: [MessageBoxMenu.Section] = []
        if canSet(.model), !models.isEmpty {
            sections.append(.init(title: "Model", rows: models.map { .init(title: $0.label, about: $0.about, isPicked: $0.id == model, action: .set(.model, $0.id)) }))
        }
        if canSet(.effort), !efforts.isEmpty {
            sections.append(.init(title: "Effort", rows: efforts.map { .init(title: SessionControlValues.effortLabel($0), isPicked: $0 == effort, action: .set(.effort, $0)) }))
        }
        return sections
    }
}

extension MessageBoxMenu {
    static func settings(_ setting: SentState.Setting, _ settings: ConversationSettings, choices: [SentState.Setting: String], agentName: String) -> Self {
        let note = settings.capabilities.contains(ConversationSettings.appliesInTerminal) ? "This also applies in \(agentName)’s terminal." : nil
        switch setting {
        case .model, .effort:
            return .init(title: "Model and effort", sections: settings.modelSections(choices), note: note)
        case .mode:
            let mode = choices[.mode] ?? settings.mode
            let rows = settings.offeredModes.map { Row(title: $0.label, about: $0.about, isPicked: $0.id == mode, action: .set(.mode, $0.id)) }
            return .init(title: "Permission mode", sections: [.init(title: "Permission mode", rows: rows)], note: note)
        }
    }

    static func context(_ settings: ConversationSettings, agentName: String, isPhone: Bool = false) -> Self {
        let used = settings.contextUsed ?? 0, shorten = settings.commands.first { $0.name == "compact" }
        return .init(title: "Context used", sections: [.init(title: "Context", rows: [])], meter: used, text: "\(ContextRing.percent(used))% \(isPhone ? "of what \(agentName) can keep in mind" : "used")",
                     note: shorten.map { _ in "\(agentName) shortens the conversation by itself when it gets full." },
                     button: shorten.map { .init(title: isPhone ? "Shorten the conversation" : "Shorten it now", action: .send($0)) })
    }
}

/// The permission mode, the model with its effort, and the context used, without a frame.
struct SessionControls: View {
    let values: SessionControlValues
    let agentName: String
    let style: MessageBoxStyle
    let openMenu: MessageBoxMenu.Kind?
    let open: (MessageBoxMenu.Kind) -> Void

    var body: some View {
        HStack(spacing: style.controlSpacing) {
            if let mode = values.mode { control(mode, .mode, "Permission mode: \(mode.text)", "conversation.box.mode") }
            Spacer(minLength: 0)
            if let model = values.model { control(model, .model, "Model and effort: \(model.text)", "conversation.box.model") }
            if let used = values.contextUsed {
                SessionControl(style: style, isOpen: openMenu == .context, action: { open(.context) }) { isHovered in
                    ContextRing(used: used, style: style, isHovered: isHovered && !style.isPhone)
                }
                .accessibilityLabel("\(ContextRing.percent(used))% of context used")
                .accessibilityIdentifier("conversation.box.context")
            }
        }
        .conversationText(style.metrics.small)
        .lineLimit(1)
        .padding(style.controlsInsets)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(agentName)’s settings")
    }

    @ViewBuilder private func control(_ value: SessionControlValues.Value, _ kind: MessageBoxMenu.Kind, _ label: String, _ id: String) -> some View {
        if value.canChange {
            SessionControl(style: style, isOpen: openMenu == kind, action: { open(kind) }) { _ in
                Text(value.text).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: style.chevron, weight: .medium)).opacity(0.6)
            }
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
        } else {
            Text(value.text).foregroundStyle(style.palette.quiet)
                .padding(.horizontal, style.controlPadding).frame(minHeight: style.controlHeight)
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
        }
    }
}

private struct SessionControl<Content: View>: View {
    let style: MessageBoxStyle
    let isOpen: Bool
    let action: () -> Void
    @ViewBuilder let content: (Bool) -> Content
    @State private var isHovered = false

    var body: some View {
        let isLit = isOpen || isHovered && !style.isPhone
        Button(action: action) {
            HStack(spacing: style.controlGap) { content(isHovered) }
                .foregroundStyle(isLit ? style.palette.text : style.palette.quiet)
                .padding(.horizontal, style.controlPadding)
                .frame(minWidth: style.isPhone ? style.target : nil, minHeight: style.controlHeight)
                .background(isLit && !style.isPhone ? style.palette.raised : .clear, in: RoundedRectangle(cornerRadius: style.controlRadius, style: .circular))
                .contentShape(Rectangle())
        }
        .buttonStyle(MessageBoxPressStyle(style: style))
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: ConversationMotion.arrow), value: isLit)
    }
}
