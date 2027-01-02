import GrafttyProtocol
import SwiftUI

/// The question over the conversation, on iPhone and in narrow windows. It fills the space under the header.
struct AskSheet: View {
    let actions: AskActions
    let style: AskStyle
    @State private var stop = AskSheetStop.low
    @State private var beforeTyping = AskSheetStop.low
    @State private var drag: CGFloat = 0
    /// SwiftUI ends a cancelled drag without `onEnded`, and resets only this.
    @GestureState private var isDragging = false
    /// Where the reader was when the sheet was raised, or nearer to the latest text since then.
    @State private var readFrom: CGFloat = 0
    @State private var isNoteFocused = false
    @State private var titleHeight: CGFloat = 0
    @State private var askedHeight: CGFloat = 0
    @State private var fieldHeight: CGFloat = 0
    @State private var pickedName: CGPoint?
    @Environment(ConversationReadBack.self) private var readBack: ConversationReadBack?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var content: AskContent { actions.content }
    private var answer: AskAnswer { actions.answer }
    private var metrics: AskMetrics { style.metrics }

    var body: some View {
        GeometryReader { geometry in
            let stops = AskSheetStops(space: geometry.size.height, head: AskMetrics.sheetHead, title: titleHeight, asked: askedHeight,
                                      field: fieldHeight, hasPlan: liftName != nil)
            let shown = stops.shown(at: stop, dragged: drag)
            sheet(stops, shown)
                .offset(y: shown.sunk)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .preference(key: ConversationCoveredHeightKey.self, value: min(stops.height(stop), stops.height(stop == .typing ? .typing : .low)))
        }
        .coordinateSpace(.named(AskPickedNameKey.space))
        .onPreferenceChange(AskPickedNameKey.self) { [$pickedName] in $pickedName.wrappedValue = $0 }
        .animation(moving, value: stop)
        .onAppear { readFrom = readBack?.distance ?? 0 }
        .onChange(of: stop) { if stop == .low { readFrom = readBack?.distance ?? 0 } }
        .onChange(of: readBack?.distance) {
            guard let distance = readBack?.distance else { return }
            readFrom = max(0, min(readFrom, distance))
            stop = stop.readingBack(distance - readFrom)
        }
        .onChange(of: isDragging) { if !isDragging, drag != 0 { withAnimation(moving) { drag = 0 } } }
        .onChange(of: isNoteFocused) {
            if isNoteFocused {
                beforeTyping = stop == .title ? .low : stop
                stop = .typing
            } else if stop == .typing {
                stop = beforeTyping
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.ask")
    }

    private var moving: Animation? { ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion) }

    private func sheet(_ stops: AskSheetStops, _ shown: AskSheetStops.Shown) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: metrics.shared.questionRadius, topTrailingRadius: metrics.shared.questionRadius)
        return VStack(spacing: 0) {
            head.gesture(dragging(stops))
            if liftName != nil {
                ScrollView { unfolded }
                    .background(style.palette.sunk).frame(height: shown.plan).opacity(shown.planOpacity).accessibilityHidden(shown.plan < 1)
            }
            ScrollView { asked(stops, shown) }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDisabled(stop == .title)
                .frame(height: shown.choices)
            field.opacity(shown.choicesOpacity).allowsHitTesting(stop != .title).accessibilityHidden(stop == .title)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
        }
        .background { shape.fill(style.palette.raised).ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) {
            shape.stroke(style.palette.needsYou, lineWidth: metrics.shared.questionOutline)
                .mask(alignment: .top) { Rectangle().frame(height: metrics.shared.questionRadius) }
                .allowsHitTesting(false)
        }
    }

    // MARK: The top edge

    private var head: some View {
        HStack {
            Text("Needs you").askText(metrics.shared.detail).foregroundStyle(style.palette.needsYou)
            Spacer()
            if let lift {
                Button {
                    stop = lift.to
                    isNoteFocused = false
                } label: {
                    HStack(spacing: metrics.textInset) {
                        Text(lift.name).askText(metrics.shared.small)
                        if stop != .title { Image(systemName: stop == .full ? "chevron.down" : "chevron.up").font(.system(size: metrics.shared.detail.size)) }
                    }
                    .foregroundStyle(style.palette.link)
                    .frame(minHeight: metrics.shared.mainButtonTarget).contentShape(Rectangle())
                }
                .buttonStyle(AskPressStyle())
                .accessibilityIdentifier("conversation.ask.lift")
            }
        }
        .padding(.horizontal, AskMetrics.sheetHeadInset)
        .frame(height: AskMetrics.sheetHead)
        .overlay(alignment: .top) {
            Capsule().fill(style.palette.dim).frame(width: AskMetrics.grip.width, height: AskMetrics.grip.height)
                .padding(.top, AskMetrics.gripTop).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    private var lift: (name: String, to: AskSheetStop)? {
        switch stop {
        case .title: ("Answer", .low)
        case .full: liftName == nil ? nil : ("Hide", .low)
        case .low, .typing: liftName.map { ($0, .full) }
        }
    }

    private var liftName: String? { content.plan != nil ? "Plan" : content.hasPicture ? "Picture" : nil }

    @ViewBuilder private var unfolded: some View {
        if let plan = content.plan {
            AskPlan(text: plan, style: style)
        } else if let state = actions.model.pictureState(of: answer.askID) {
            AskPicture(state: state, limits: actions.model.pictureLimits(of: answer.askID), agentName: actions.host.agentName, style: style)
        }
    }

    private func dragging(_ stops: AskSheetStops) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { drag = -$0.translation.height }
            .onEnded { end in
                let height = stops.height(stop) - end.translation.height
                let settled = stops.settle(at: height, velocity: -end.velocity.height)
                if stop == .typing { isNoteFocused = false }
                withAnimation(moving) {
                    drag = 0
                    stop = settled
                }
            }
    }

    // MARK: The question

    private func asked(_ stops: AskSheetStops, _ shown: AskSheetStops.Shown) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            title
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { titleHeight = $0 }
            AskDetail(content: content, answer: answer, style: style) { actions.model.panel = .diff(answer.askID) }
                .padding(.bottom, content.hasDetail ? metrics.gap : 0)
            VStack(alignment: .leading, spacing: metrics.gap) {
                switch content.answer {
                case .choices: AskChoices(content: content, answer: answer, style: style, submit: actions.sendOnReturn)
                case .buttons: approval
                case .terminal: AskTerminalNote(agentName: actions.host.agentName, style: style)
                }
                if actions.offersTerminal, let open = actions.host.openTerminal {
                    AskButton(title: "Open terminal", look: content.answer == .terminal ? .main : .outlined, style: style, isWide: true, action: open)
                        .accessibilityIdentifier("conversation.ask.terminal")
                }
                AskButton(title: "Write a message instead", look: .quiet, style: style, action: actions.writeMessage)
                    .accessibilityIdentifier("conversation.ask.fold")
            }
            .padding(.bottom, metrics.cardInsets.bottom)
            .opacity(shown.choicesOpacity).allowsHitTesting(stop != .title).accessibilityHidden(stop == .title)
        }
        .padding(.horizontal, metrics.cardInsets.leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { askedHeight = $0 }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let asker = content.asker {
                Text("\(asker) asks").askText(metrics.shared.detail).foregroundStyle(style.palette.quiet)
            }
            Text(content.title).askText(metrics.shared.questionTitle, ConversationMetrics.strong).foregroundStyle(style.palette.text)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, metrics.textInset).padding(.top, metrics.textInset).padding(.bottom, metrics.gap)
        .contentShape(Rectangle())
        .onTapGesture { if stop == .title { stop = .low } }
    }

    private var approval: some View {
        VStack(alignment: .leading, spacing: metrics.buttonGap) {
            HStack(spacing: metrics.buttonGap) {
                button("Approve", .accept, .main, "approve")
                button("Decline", .decline, .outlined, "decline")
            }
            if let rule = content.sessionRule {
                button("Allow for this session", .acceptForSession, .outlined, "session")
                AskRule(rule: rule, style: style)
            }
        }
        .disabled(!answer.canEdit)
    }

    private func button(_ name: String, _ decision: AgentChatDecision, _ look: AskButton.Look, _ id: String) -> some View {
        AskButton(title: actions.approvalTitle(decision, name), look: look, style: style, isWide: true) { actions.send(approving: decision) }
            .accessibilityIdentifier("conversation.ask.\(id)")
    }

    // MARK: The note

    private var field: some View {
        VStack(alignment: .leading, spacing: metrics.gap) {
            AskProblem(answer: answer, style: style).padding(.horizontal, metrics.textInset)
            if content.answer != .terminal {
                VStack(alignment: .leading, spacing: 0) {
                    if stop == .typing, let chip { AskChip(name: chip, start: pickedName, style: style) }
                    HStack(alignment: .bottom, spacing: 0) {
                        AskNote(text: Binding(get: { answer.note }, set: { answer.note = $0 }), isFocused: $isNoteFocused,
                                prompt: actions.notePrompt, metrics: metrics, theme: style.theme, palette: style.palette, isFramed: false,
                                submit: actions.sendOnReturn)
                            .disabled(!answer.canEdit)
                        if content.answer == .choices, !actions.offersRestart, !answer.isRestarting { sendButton }
                    }
                }
                .background(style.theme.background, in: RoundedRectangle(cornerRadius: metrics.noteRadius, style: .circular))
                .overlay {
                    RoundedRectangle(cornerRadius: metrics.noteRadius, style: .circular)
                        .strokeBorder(isNoteFocused ? style.palette.text : style.palette.dim, lineWidth: metrics.shared.questionOutline)
                        .allowsHitTesting(false)
                }
            }
            if actions.offersRestart || answer.isRestarting {
                AskButton(title: actions.sendTitle, look: .main, style: style, isWide: true, action: actions.send)
                    .disabled(!actions.canSend)
                    .accessibilityIdentifier("conversation.ask.send")
            }
        }
        .padding(metrics.outerInsets)
    }

    private var chip: String? {
        let names = content.questions.flatMap { answer.picked(in: $0).map(\.name) }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    /// An arrow while nothing has to be explained, and words once something does.
    private var sendButton: some View {
        let shared = metrics.shared, title = actions.sendTitle
        let words: Bool = switch answer.phase.open { case .sending, .sent, .failed: true; default: false }
        return Button(action: actions.send) {
            Group {
                if words {
                    Text(title).askText(shared.small, ConversationMetrics.strong).padding(.horizontal, metrics.buttonGap)
                } else {
                    Image(systemName: "arrow.up").font(.system(size: shared.body.size, weight: ConversationMetrics.strong))
                }
            }
            .foregroundStyle(actions.canSend ? style.palette.sunk : style.palette.text)
            .frame(minWidth: shared.mainButtonHeight, minHeight: shared.mainButtonHeight)
            .background(actions.canSend ? style.palette.yours : style.palette.selected, in: RoundedRectangle(cornerRadius: shared.mainButtonRadius, style: .circular))
            .padding((shared.mainButtonTarget - shared.mainButtonHeight) / 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(AskPressStyle())
        .disabled(!actions.canSend)
        .accessibilityLabel(title)
        .accessibilityIdentifier("conversation.ask.send")
    }
}

/// The pick in the message box. It starts over the choice's name and moves to its place.
private struct AskChip: View {
    let name: String
    let style: AskStyle
    /// Kept from when the chip appears, because typing moves the choice.
    @State private var start: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(name: String, start: CGPoint?, style: AskStyle) {
        self.name = name
        self.style = style
        _start = State(initialValue: start)
    }

    var body: some View {
        let metrics = style.metrics
        Text(name).askText(metrics.shared.small, ConversationMetrics.strong).foregroundStyle(style.palette.sunk).lineLimit(1)
            .padding(AskMetrics.chipInsets)
            .background(style.palette.yours, in: RoundedRectangle(cornerRadius: AskMetrics.chipRadius, style: .circular))
            .accessibilityLabel("Your pick: \(name)")
            .accessibilityIdentifier("conversation.ask.chip")
            .visualEffect { [start = reduceMotion ? nil : start] chip, geometry in chip.offset(Self.offset(from: start, to: geometry.frame(in: .named(AskPickedNameKey.space)).origin)) }
            .padding(.top, metrics.gap).padding(.horizontal, metrics.gap)
            .transition(.identity)
            .onAppear { withAnimation(ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion)) { start = nil } }
    }

    private nonisolated static func offset(from name: CGPoint?, to chip: CGPoint) -> CGSize {
        guard let name else { return .zero }
        return CGSize(width: name.x - chip.x - AskMetrics.chipInsets.leading, height: name.y - chip.y - AskMetrics.chipInsets.top)
    }
}

/// The picture of the picked choice, above the choices.
private struct AskPicture: View {
    let state: ConversationPicture.State
    let limits: [String]
    let agentName: String
    let style: AskStyle

    var body: some View {
        let shared = style.metrics.shared
        VStack(alignment: .leading, spacing: 0) {
            Text(state.title).askText(shared.panelTitle, ConversationMetrics.strong).foregroundStyle(style.palette.text).accessibilityAddTraits(.isHeader)
            if let status = state.status {
                Text(status).askText(shared.small).foregroundStyle(state.isPlanned == true ? style.palette.yours : style.palette.quiet)
            }
            PanelPicture(state: state, limits: limits, agentName: agentName, metrics: .sheet, style: .init(theme: style.theme)).padding(.top, style.metrics.gap)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AskMetrics.sheetHeadInset)
    }
}

/// The whole plan, above its choices.
struct AskPlan: View {
    let blocks: [AgentChatMarkdown.Block]
    let style: AskStyle

    init(text: String, style: AskStyle) {
        blocks = AgentChatMarkdown.blocks(text)
        self.style = style
    }

    var body: some View {
        AgentChatMarkdownView(blocks: blocks, theme: style.theme)
            .font(.system(size: style.metrics.shared.body.size))
            .foregroundStyle(style.palette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AskMetrics.sheetHeadInset).padding(.vertical, AskMetrics.sheetHeadInset)
    }
}
