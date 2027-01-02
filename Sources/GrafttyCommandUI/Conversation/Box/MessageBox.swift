import GrafttyProtocol
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Where the user writes, stops the agent and changes its settings.
public struct MessageBox: View {
    @Bindable private var model: ConversationModel
    @Bindable private var sent: SentState
    private let style: MessageBoxStyle
    private let agentName: String
    private let openTerminal: (() -> Void)?
    private let restart: (() -> Void)?

    @State private var isFocused = false
    @State private var menu: MessageBoxMenu.Kind?
    @State private var highlighted: Int?
    /// The slash that the user closed the commands for.
    @State private var dismissedSlash: String?
    @State private var afterSheet: MessageBoxMenu.Action?
    @State private var isChoosingFiles = false
    @State private var isChoosingPhotos = false
    @State private var boxFrame = CGRect.zero
    @State private var clock = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Without `openTerminal` or `restart`, the box does not offer them.
    public init(model: ConversationModel, sent: SentState, theme: GhosttyThemeColors, agentName: String,
                openTerminal: (() -> Void)?, restart: (() -> Void)?) {
        self.init(model: model, sent: sent, style: .init(theme: theme), agentName: agentName,
                  openTerminal: openTerminal, restart: restart)
    }

    init(model: ConversationModel, sent: SentState, style: MessageBoxStyle, agentName: String,
         menu: MessageBoxMenu.Kind? = nil, openTerminal: (() -> Void)? = nil, restart: (() -> Void)? = nil) {
        self.model = model
        self.sent = sent
        self.style = style
        self.agentName = agentName
        self.openTerminal = openTerminal
        self.restart = restart
        _menu = State(initialValue: menu)
    }

    // MARK: What shows

    private var settings: ConversationSettings { model.view.settings }
    private var isWorking: Bool { model.view.isTurnRunning }
    private var stopRequestedAt: Date? { sent.stopRequestedAt(in: model.view) }
    private var limitResetsAt: Date? { if case .usageLimit(let date)? = model.view.requests.last?.failureCause { date } else { nil } }
    private var hasCommands: Bool { CommandMenu.hasCommands(settings, hasTerminal: openTerminal != nil) }

    private func buttons(suggestion: ConversationSettings.Suggestion?) -> MessageBoxButtons {
        .buttons(draft: model.draft, working: isWorking, stopRequestedAt: stopRequestedAt, now: max(clock, Date()), suggestion: suggestion)
    }

    private var notice: MessageBoxNotice? {
        .init(connection: model.connection, buttons: buttons(suggestion: nil), isForcing: sent.isForcing, refusal: sent.refusal, planRefusal: sent.planRefusal(in: model.view),
              newest: model.view.requests.last, isWorking: isWorking, settings: settings, now: max(clock, Date()), agentName: agentName, canOpenTerminal: openTerminal != nil, canRestart: restart != nil)
    }

    private var suggestion: ConversationSettings.Suggestion? {
        notice == nil && sent.missing(from: model.view).isEmpty && !sent.preparation.isLoading ? model.suggestion : nil
    }

    private var typedCommands: MessageBoxMenu? {
        model.draft.text == dismissedSlash ? nil : CommandMenu.menu(draft: model.draft.text, settings: settings, hasTerminal: openTerminal != nil)
    }

    func content(_ kind: MessageBoxMenu.Kind) -> MessageBoxMenu {
        switch kind {
        case .add: .add(hasCommands: hasCommands, isPhone: style.isPhone)
        case .commands: CommandMenu.all(settings, hasTerminal: openTerminal != nil)
        case .mode: .settings(.mode, settings, choices: sent.choices, agentName: agentName)
        case .model: .settings(.model, settings, choices: sent.choices, agentName: agentName)
        case .context: .context(settings, agentName: agentName, isPhone: style.isPhone)
        }
    }

    /// The menu over the conversation. On iPhone only typing opens one, because a sheet would take the keyboard away.
    private var card: (kind: MessageBoxMenu.Kind, menu: MessageBoxMenu)? {
        if let menu, !style.isPhone { return (menu, content(menu)) }
        return menu == nil ? typedCommands.map { (.commands, $0) } : nil
    }

    public var body: some View {
        let notice = notice, suggestion = suggestion, isTyping = style.isPhone && isFocused
        let missing = sent.missing(from: model.view), pending = missing.filter { $0.outcome != .sending(isSlow: false) }
        VStack(alignment: .leading, spacing: 0) {
            if !pending.isEmpty {
                PendingMessages(messages: pending, style: style, takeBack: { sent.takeBack($0, in: model) },
                                sendAgain: { sent.sendAgain($0, in: model) }, dismiss: sent.dismiss)
            }
            if let notice, !isTyping || notice.staysWhileTyping { MessageBoxNoticeView(notice: notice, agentName: agentName, style: style, act: act) }
            box(suggestion)
            if isTyping {
                Color.clear.frame(height: style.typingBottom)
            } else {
                controls
            }
        }
        .padding(style.outerInsets)
        .frame(maxWidth: ConversationMetrics.maximumBoxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.colorScheme, style.theme.isDark ? .dark : .light)
        .onChange(of: isWorking, initial: true) { if !isWorking { sent.workEnded() } }
        .onChange(of: missing.map(\.id), initial: true) { sent.settleShown(in: model.view) }
        // Initially too, because the agent may have reported its settings while the box was away.
        .onChange(of: [settings.model, settings.effort, settings.mode], initial: true) { sent.settingsChanged() }
        .onChange(of: model.draft.text) {
            if model.draft.text != dismissedSlash { dismissedSlash = nil }
            highlighted = nil
            if !style.isPhone { menu = nil }
        }
        .onChange(of: menu) { highlighted = nil }
        .task(id: stopRequestedAt) {
            guard let stopRequestedAt else { return }
            let wait = MessageBoxButtons.forceStopDelay - Date().timeIntervalSince(stopRequestedAt)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            clock = Date()
        }
        .task(id: limitResetsAt) {
            guard let limitResetsAt else { return }
            // In steps, because a sleep until a far date overflows.
            while limitResetsAt > Date(), !Task.isCancelled { try? await Task.sleep(for: .seconds(min(limitResetsAt.timeIntervalSinceNow, 3_600))) }
            clock = Date()
        }
        .sheet(isPresented: Binding(get: { style.isPhone && menu != nil }, set: { if !$0 { menu = nil } }), onDismiss: { afterSheet.take().map(perform) }) {
            if let menu { MessageBoxMenuSheet(menu: content(menu), style: style, pick: pickInSheet) { self.menu = nil } }
        }
    }

    @ViewBuilder private var controls: some View {
        let values = SessionControlValues(settings, choices: sent.choices)
        if values.isEmpty {
            Color.clear.frame(height: style.typingBottom)
        } else {
            SessionControls(values: values, agentName: agentName, style: style, openMenu: menu, open: toggle)
        }
    }

    // MARK: The box

    private func box(_ suggestion: ConversationSettings.Suggestion?) -> some View {
        let shape = RoundedRectangle(cornerRadius: style.radius, style: .circular)
        return WorktreePromptImages(images: $model.draft.images, documents: $model.draft.files, preparation: $sent.preparation, acceptsDocuments: true) {
            HStack(alignment: .bottom, spacing: style.fieldGap) {
                MessageBoxRoundButton(look: .add(isOpen: menu == .add || menu == .commands), label: "Add", style: style) { toggle(.add) }
                    .accessibilityIdentifier("conversation.box.add")
                    .modifier(MessageBoxFiles(isChoosingFiles: $isChoosingFiles, isChoosingPhotos: $isChoosingPhotos, sent: sent))
                MessageBoxEditor(text: $model.draft.text, isFocused: $isFocused, agentName: agentName, hint: hint(suggestion),
                                 isSuggestion: suggestion != nil, style: style) { handle($0, $1, suggestion: suggestion) }
                trailing(buttons(suggestion: suggestion), suggestion)
            }
        }
        .padding(.top, hasAttachmentRow ? style.attachmentsTop : 0)
        .padding(style.fieldInset)
        .background(style.palette.raised, in: shape)
        .overlay { shape.strokeBorder(isFocused ? style.palette.dim : style.palette.hairline, lineWidth: style.border).allowsHitTesting(false) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { boxFrame = $0 }
        .overlay(alignment: .top) { openCard }
        .zIndex(1)
    }

    private var hasAttachmentRow: Bool {
        !model.draft.files.isEmpty || !model.draft.images.isEmpty || sent.preparation.isLoading || sent.preparation.error != nil
    }

    private func hint(_ suggestion: ConversationSettings.Suggestion?) -> String {
        suggestion?.text ?? (style.isPhone || !hasCommands ? "Message \(agentName)" : "Message \(agentName), or type / for commands")
    }

    @ViewBuilder private func trailing(_ buttons: MessageBoxButtons, _ suggestion: ConversationSettings.Suggestion?) -> some View {
        HStack(spacing: style.isPhone ? style.buttonOverlap : style.fieldGap) {
            switch buttons {
            case .take:
                MessageBoxTakeButton(style: style) { take(suggestion) }
                if !style.isPhone { send }
            case .send: send
            case .stop: stop
            case .sendAndStop:
                stop
                send
            case .stopping:
                MessageBoxRoundButton(look: .stopping, label: "Stopping \(agentName)", style: style) {}.disabled(true)
                if model.draft.hasContent { send }
            case .forceStop: send
            }
        }
        .animation(ConversationMotion.animation(ConversationMotion.fadeIn, reduceMotion: reduceMotion), value: model.draft.hasContent)
    }

    private var stop: some View {
        MessageBoxRoundButton(look: .stop, label: "Stop \(agentName)", style: style) { sent.stop(model) }
            .accessibilityIdentifier("conversation.box.stop")
    }

    private var send: some View {
        MessageBoxRoundButton(look: .send, label: "Send", style: style) { submit() }
            .disabled(!sent.canSend(model))
            .accessibilityIdentifier("conversation.box.send")
            .contextMenu { if isWorking { Button("Send When \(agentName) Finishes") { submit(afterThisTurn: true) } } }
            .background { if style.isPhone, isFocused { Button("Send") { submit() }.keyboardShortcut(.return, modifiers: .command).opacity(0).accessibilityHidden(true) } }
            .transition(reduceMotion ? .identity : .scale(scale: 0.6).combined(with: .opacity))
    }

    // MARK: Menus

    private var openCard: some View {
        ZStack(alignment: .bottom) {
            if let card {
                let isTrailing = card.kind == .model || card.kind == .context
                MessageBoxMenuCard(menu: card.menu, highlighted: highlighted, style: style,
                                   maximumHeight: min(style.menuMaximumHeight, max(style.menuMinimumHeight, boxFrame.minY - style.menuHeadroom)), pick: perform)
                    #if os(macOS)
                    .background { MessageBoxOutsideClick(isInside: isInsideCard(isTrailing: isTrailing), close: closeMenu) }
                    #endif
                    .frame(width: min(boxFrame.width, card.kind == .commands ? style.commandsWidth : style.menuWidth))
                    .frame(maxWidth: .infinity, alignment: isTrailing ? .trailing : .leading)
                    .id(card.kind)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: ConversationMotion.fadeIn), value: card?.kind)
        .alignmentGuide(.top) { $0[.bottom] + style.menuSpace }
    }

    /// The buttons that open menus also close them, so a click on one is not outside.
    private func isInsideCard(isTrailing: Bool) -> (CGPoint, CGSize) -> Bool {
        let box = boxFrame.size, style = style
        return { point, card in
            let x = isTrailing ? point.x + box.width - card.width : point.x, y = point.y - card.height - style.menuSpace
            let isOnControls = y > box.height && y < box.height + style.controlsInsets.top + style.controlHeight
            let isOnAdd = (0 ... box.height).contains(y) && (0 ... style.fieldInset + style.target).contains(x)
            return CGRect(origin: .zero, size: card).contains(point) || (isOnControls || isOnAdd) && (0 ... box.width).contains(x)
        }
    }

    private func toggle(_ kind: MessageBoxMenu.Kind) {
        if menu == nil, typedCommands != nil { dismissedSlash = model.draft.text }
        menu = menu == kind || kind == .add && menu == .commands ? nil : kind
        if !style.isPhone { isFocused = true }
    }

    private func closeMenu() {
        menu = nil
        dismissedSlash = model.draft.text
    }

    private func pickInSheet(_ action: MessageBoxMenu.Action) {
        switch action {
        case .set, .commands: perform(action)
        case .command, .send, .terminal, .files, .photos:
            afterSheet = action
            menu = nil
        }
    }

    private func perform(_ action: MessageBoxMenu.Action) {
        switch action {
        case .set(let setting, let value):
            sent.choose(setting, value, in: model)
            if setting == .mode { menu = nil }
        case .command(let command):
            model.draft.text = CommandMenu.draft(choosing: command, over: model.draft.text)
            closeMenu()
            isFocused = true
        case .send(let command):
            menu = nil
            sent.send(command, in: model)
        case .terminal:
            model.draft.text = CommandMenu.withoutTypedCommand(model.draft.text)
            closeMenu()
            openTerminal?()
        case .files:
            menu = nil
            isChoosingFiles = true
        case .photos:
            menu = nil
            isChoosingPhotos = true
        case .commands: menu = .commands
        }
    }

    // MARK: Keys and actions

    private func handle(_ key: KeyEquivalent, _ modifiers: EventModifiers, suggestion: ConversationSettings.Suggestion?) -> Bool {
        let rows = card?.menu.rows ?? []
        if key == .escape, card != nil {
            closeMenu()
            return true
        }
        switch MessageBoxKey(key, modifiers, isPhone: style.isPhone, hasMenu: !rows.isEmpty, hasSuggestion: suggestion != nil) {
        case .send: submit()
        case .take: take(suggestion)
        case .next: highlighted = min((highlighted ?? -1) + 1, rows.count - 1)
        case .previous: highlighted = max((highlighted ?? rows.count) - 1, 0)
        case .pick:
            // Only the commands have a first choice that changes nothing by itself.
            if let row = highlighted ?? (card?.kind == .commands ? 0 : nil) { perform(rows[min(row, rows.count - 1)].action) }
        case .closeMenu: closeMenu()
        case .leave: isFocused = false
        case nil: return false
        }
        return true
    }

    private func submit(afterThisTurn: Bool = false) {
        menu = nil
        sent.send(in: model, afterThisTurn: afterThisTurn)
    }

    private func take(_ suggestion: ConversationSettings.Suggestion?) {
        guard let suggestion else { return }
        model.draft.text = suggestion.text
        isFocused = true
    }

    private func act(_ action: MessageBoxNotice.Action) {
        switch action {
        case .forceStop: sent.forceStop(model)
        case .connect: Task { await model.open() }
        case .openTerminal: openTerminal?()
        case .restart: restart?()
        case .continueAfterLimit: sent.continueAfterLimit(true, in: model)
        case .cancelContinuing: sent.continueAfterLimit(false, in: model)
        }
    }
}

extension ConversationModel {
    /// The agent's guess, while it is still about what comes next.
    var suggestion: ConversationSettings.Suggestion? {
        guard let suggestion = view.settings.suggestion, !suggestion.text.isEmpty, draft.isEmpty, !view.isTurnRunning, openAsk == nil else { return nil }
        switch view.requests.last?.state {
        case .done, .replied: return suggestion
        default: return nil
        }
    }
}

private extension Optional {
    mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}

/// Tab on the Mac and Use on iPhone.
private struct MessageBoxTakeButton: View {
    let style: MessageBoxStyle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if style.isPhone {
                Text("Use").conversationText(style.metrics.body, weight: ConversationMetrics.strong).foregroundStyle(style.palette.link)
                    .padding(.leading, style.pillSpace).padding(.trailing, style.noticeGap).frame(height: style.target).contentShape(Rectangle())
            } else {
                Text("Tab").conversationText(.init(size: 12, line: 18)).foregroundStyle(style.palette.quiet)
                    .padding(.horizontal, style.takePadding)
                    .overlay { RoundedRectangle(cornerRadius: style.takeRadius, style: .circular).strokeBorder(style.palette.dim, lineWidth: style.border) }
                    .padding(.trailing, style.takePadding).frame(height: style.circle).contentShape(Rectangle())
            }
        }
        .buttonStyle(MessageBoxPressStyle(style: style))
        .accessibilityLabel("Use the suggestion")
        .help("Use the suggestion")
        .accessibilityIdentifier("conversation.box.take")
    }
}

/// The text, which grows with what is written and then scrolls.
private struct MessageBoxEditor: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    let agentName: String
    let hint: String
    let isSuggestion: Bool
    let style: MessageBoxStyle
    let handleKey: (KeyEquivalent, EventModifiers) -> Bool

    var body: some View {
        // An editor asked for its own ideal size makes UIKit lay out without end, so a hidden copy sets the height.
        Text(verbatim: measured).conversationText(style.metrics.body)
            .padding(.horizontal, style.lineFragmentPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(maxHeight: style.maximumTextHeight, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(verbatim: hint).conversationText(style.metrics.body).foregroundStyle(style.palette.quiet)
                        .padding(.horizontal, style.lineFragmentPadding)
                        .allowsHitTesting(false)
                        .accessibilityLabel("Suggestion: \(hint)")
                        .accessibilityHidden(!isSuggestion)
                        .accessibilityIdentifier("conversation.box.suggestion")
                }
            }
            .overlay {
                AgentChatPasteTextView(text: $text, focus: $isFocused, foreground: style.palette.text, editorLabel: "Message \(agentName)",
                                       textSize: style.metrics.body, handleKey: handleKey)
                    .padding(.vertical, -style.editorInset)
                    .offset(y: style.editorTop)
            }
            .padding(.leading, style.textInsets.leading - style.lineFragmentPadding).padding(.trailing, style.textInsets.trailing - style.lineFragmentPadding)
            .padding(.top, style.textInsets.top).padding(.bottom, style.textInsets.bottom)
    }

    private var measured: String {
        if text.isEmpty { return hint }
        let beginning = String(text.prefix(style.measuredCharacters))
        // A line break at the end has no height of its own in a label.
        return beginning.hasSuffix("\n") ? beginning + " " : beginning
    }
}

/// Chooses files and pictures, which then go the way of pasted ones.
private struct MessageBoxFiles: ViewModifier {
    @Binding var isChoosingFiles: Bool
    @Binding var isChoosingPhotos: Bool
    let sent: SentState
    @State private var photos: [PhotosPickerItem] = []
    @Environment(\.pasteComposerImages) private var paste

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isChoosingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): paste?(urls.map(MessageBoxAttachment.provider))
                case .failure(let error): sent.attachingFailed(error.localizedDescription)
                }
            }
            .photosPicker(isPresented: $isChoosingPhotos, selection: $photos, maxSelectionCount: WorktreeAgentConfiguration.maximumPromptImageCount, matching: .images)
            .onChange(of: photos) {
                guard !photos.isEmpty else { return }
                paste?(photos.map(MessageBoxAttachment.provider))
                photos = []
            }
    }
}

enum MessageBoxAttachment {
    /// A chosen file is readable only between these calls, and the box reads it later.
    static func provider(_ url: URL) -> NSItemProvider {
        let provider = NSItemProvider(), type = UTType(filenameExtension: url.pathExtension) ?? .data
        provider.suggestedName = url.lastPathComponent
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let isScoped = url.startAccessingSecurityScopedResource()
                defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
                do { done(type.conforms(to: .image) ? try Data(contentsOf: url, options: .mappedIfSafe) : try beginning(of: url), nil) } catch { done(nil, error) }
            }
            return nil
        }
        return provider
    }

    /// One byte over the limit is enough to refuse a file, which can have any size.
    private static func beginning(of url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.read(upToCount: AgentChatDocument.maximumBytes + 1) ?? Data()
    }

    static func provider(_ photo: PhotosPickerItem) -> NSItemProvider {
        let provider = NSItemProvider(), type = photo.supportedContentTypes.first { $0.conforms(to: .image) } ?? .image
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { done in
            Task {
                do { done(try await photo.loadTransferable(type: Data.self), nil) } catch { done(nil, error) }
            }
            return nil
        }
        return provider
    }
}
