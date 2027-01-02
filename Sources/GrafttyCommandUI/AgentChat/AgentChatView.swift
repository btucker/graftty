import SwiftUI
import GrafttyProtocol
#if os(iOS)
import UIKit
#endif

/// The Chat view of a running agent tab: the shared conversation, any request
/// the provider is waiting on, and this viewer's draft, in the terminal theme.
public struct AgentChatView: View {
    @Bindable private var model: AgentChatModel
    private let worktreePath: String?
    private let tabID: String
    private let theme: GhosttyThemeColors
    private let agentName: String
    private let connection: AgentChatConnection
    private let isPaneFocused: Bool
    private let railTopInset: CGFloat
    private let attentionContext: SidebarWorktreeContext?
    private let session: String?
    private let showTerminal: ((AgentTerminalVisit.Reason) -> Void)?
    /// Counts the viewer's requests to attach again after a failure.
    @State private var attempt = 0
    @Environment(\.openURL) private var openURL
    @State private var unsupportedLink = false
    @State private var composerFocused = false
    /// Below this, half the pane is less than a question needs.
    private static let shortHeight: CGFloat = 400
    private static let lastLinesHeight: CGFloat = 90
    @State private var isShort = false
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    private var suspended: Bool { scenePhase == .background }
    #else
    private var suspended: Bool { false }
    #endif

    public init(
        model: AgentChatModel, tabID: String, agentName: String, connection: AgentChatConnection,
        theme: GhosttyThemeColors, worktreePath: String? = nil, isPaneFocused: Bool = true,
        railTopInset: CGFloat = 0,
        attentionContext: SidebarWorktreeContext? = nil, session: String? = nil, showTerminal: ((AgentTerminalVisit.Reason) -> Void)?
    ) {
        self.worktreePath = worktreePath
        self.model = model
        self.tabID = tabID
        self.agentName = agentName
        self.theme = theme
        self.connection = connection
        self.isPaneFocused = isPaneFocused
        self.railTopInset = railTopInset
        self.showTerminal = showTerminal
        self.attentionContext = attentionContext
        self.session = session
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let reason = model.unavailable, model.snapshot == nil {
                unavailable(reason)
            } else if let snapshot = model.snapshot, let presentation = model.presentation(worktreePath: worktreePath) {
                let expanded = model.isDraftExpanded && snapshot.endedReason == nil
                let ask = attentionContext?.chatAsk(session: session, snapshot: snapshot)
                let fillsWithQuestion = !expanded && Self.showsOneQuestion(snapshot, ask: ask)
                if expanded {
                    lastReply(presentation)
                } else {
                    transcript(snapshot, presentation)
                        .frame(minHeight: fillsWithQuestion && !isShort ? Self.lastLinesHeight : nil)
                }
                if model.isReconnecting {
                    ProgressView("Reconnecting…").controlSize(.small).font(.caption).padding(6)
                } else if let reason = model.unavailable {
                    HStack {
                        Text(reason).foregroundStyle(.secondary)
                        Button("Try Again") { attempt += 1 }
                        if let showTerminal { showTerminalButton(showTerminal) }
                    }.font(.callout).padding(8)
                }
                // A short pane has no room for both, and the agent waits for the answer (AGENT-6.426).
                let requestPriority: Double = fillsWithQuestion || (isShort && (ask != nil || !snapshot.requests.isEmpty)) ? 1 : 0
                pendingRequests(snapshot, ask: ask, priority: requestPriority)
                    .disabled(model.isReconnecting || model.unavailable != nil)
                if let ended = snapshot.endedReason {
                    Text(ended).font(.callout).foregroundStyle(.secondary).padding(12)
                } else {
                    AgentChatComposerView(
                        model: model,
                        tabID: tabID,
                        agentName: agentName,
                        theme: theme,
                        isPaneFocused: isPaneFocused,
                        snapshot: snapshot,
                        composerFocused: $composerFocused
                    )
                    // The request takes the conversation's space, not the draft's.
                    .layoutPriority(requestPriority)
                }
            } else {
                ProgressView("Loading conversation…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.height < Self.shortHeight } action: { isShort = $0 }
        .foregroundStyle(theme.foreground)
        .tint(theme.chatTint)
        .agentLinks { url in
            if worktreePath == nil { unsupportedLink = true }
            else { openURL(url) }
        }
        .alert("This agent has no browser tunnel", isPresented: $unsupportedLink) {
            Button("OK") {}
        } message: { Text("Open the link from a directly paired worktree where the server is running.") }
        .background(theme.background)
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .task(id: "\(tabID)/\(attempt)/\(suspended)") {
            guard !suspended else { return }
            await model.run(connection)
        }
    }

    private func unavailable(_ reason: String) -> some View {
        VStack(spacing: 12) {
            Text(reason).multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack {
                Button("Try Again") { attempt += 1 }
                if let showTerminal { showTerminalButton(showTerminal) }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func showTerminalButton(_ show: @escaping (AgentTerminalVisit.Reason) -> Void) -> some View {
        Button("Show Terminal") { show(.chosen) }.accessibilityIdentifier("agent.chat.showTerminal")
    }

    private func dismissKeyboard() {
        composerFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    @ViewBuilder private func transcript(_ snapshot: AgentChatSnapshot, _ presentation: AgentChatPresentation.Transcript) -> some View {
        if #available(macOS 15, iOS 18, *) {
            AgentChatModernScrollView(
                snapshot: snapshot,
                presentation: presentation,
                agentName: agentName,
                markdown: model.markdown,
                explanations: model.explanations,
                theme: theme,
                worktreePath: worktreePath,
                railTopInset: railTopInset,
                scrollToBottomTrigger: model.scrollToBottomTrigger,
                onDismissKeyboard: composerFocused ? dismissKeyboard : nil
            )
            .id(tabID)
        } else {
            AgentChatLegacyScrollView(
                snapshot: snapshot,
                presentation: presentation,
                agentName: agentName,
                markdown: model.markdown,
                explanations: model.explanations,
                theme: theme,
                worktreePath: worktreePath,
                railTopInset: railTopInset,
                scrollToBottomTrigger: model.scrollToBottomTrigger,
                onDismissKeyboard: composerFocused ? dismissKeyboard : nil
            )
            .id(tabID)
        }
    }

    private static func showsOneQuestion(_ snapshot: AgentChatSnapshot, ask: SidebarWorktreeContext?) -> Bool {
        snapshot.requests.count + (ask == nil ? 0 : 1) == 1 && (ask != nil || snapshot.requests[0].questions != nil)
    }

    @ViewBuilder private func pendingRequests(
        _ snapshot: AgentChatSnapshot, ask: SidebarWorktreeContext?, priority: Double
    ) -> some View {
        let hasQuestions = ask != nil || snapshot.requests.contains { $0.questions != nil }
        if hasQuestions || (showTerminal == nil && !snapshot.requests.isEmpty) {
            // One question scrolls inside its own form, so its Send stays on screen (AGENT-6.422).
            if Self.showsOneQuestion(snapshot, ask: ask) {
                requestForms(snapshot, ask: ask, pinsSend: true)
                    .layoutPriority(priority)
            } else {
                // This fills any height it is offered, so it shares a short pane with the conversation.
                ScrollView { requestForms(snapshot, ask: ask, pinsSend: false) }
                    .scrollDismissesKeyboard(.interactively)
                    .frame(maxHeight: 440)
            }
        } else {
            ForEach(snapshot.requests) { request in requestCard(request) }
                .layoutPriority(priority)
            if showTerminal != nil, snapshot.requests.isEmpty, snapshot.turnState == .waitingOnRequest, snapshot.endedReason == nil {
                // Asked before Chat attached, so only the terminal has it.
                requestCard(AgentChatPendingRequest(
                    id: "unlisted", kind: .other, summary: Self.title(for: .other), canAnswerInChat: false
                ))
            }
        }
    }

    private func requestForms(_ snapshot: AgentChatSnapshot, ask: SidebarWorktreeContext?, pinsSend: Bool) -> some View {
        VStack(spacing: 12) {
            if let ask {
                WorktreeContextAsk(context: ask, secondary: theme.chatDisclosureForeground,
                                   files: ask.questionFiles, pinsSend: pinsSend)
                    .padding(14)
            }
            ForEach(snapshot.requests) { request in
                if request.questions != nil {
                    AgentChatQuestionsView(model: model, snapshot: snapshot, request: request, pinsSend: pinsSend)
                        .padding(14)
                } else {
                    requestCard(request)
                }
            }
        }
        .frame(maxWidth: 760)
        .background(AgentStatusDot.asking.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, AgentChatComposerView.composerHorizontalPadding).padding(.bottom, 8)
    }

    private func requestCard(_ request: AgentChatPendingRequest) -> some View {
        let heading = Self.title(for: request.kind)
        return VStack(alignment: .leading, spacing: 10) {
            Text(heading).font(.callout.weight(.semibold))
            // A request Chat cannot describe has only its heading to show.
            if Self.showsSummary(request.summary, heading: heading) {
                Text(request.summary)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
            }
            if let detail = request.detail {
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { approvalButtons(request) }
                VStack(alignment: .leading, spacing: 8) { approvalButtons(request) }
            }
        }
        .padding(14)
        .frame(maxWidth: 760, alignment: .leading)
        .background(AgentStatusDot.asking.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(AgentStatusDot.asking.opacity(0.7)))
        .padding(.horizontal, 20).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    /// Suppress generic provider fallback summaries that duplicate the card heading.
    static func showsSummary(_ summary: String, heading: String) -> Bool {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != heading else { return false }
        switch trimmed {
        case "The agent is waiting for an answer", "Apply file changes", "Run a command":
            return false
        default:
            return true
        }
    }

    /// AGENT-6.239: only the answers the request accepts.
    static func approvalDecisions(for request: AgentChatPendingRequest) -> [AgentChatDecision] {
        [.accept, .acceptForSession, .decline].filter(request.allows)
    }

    @ViewBuilder private func approvalButtons(_ request: AgentChatPendingRequest) -> some View {
        if request.canAnswerInChat {
            let decisions = Self.approvalDecisions(for: request)
            if decisions.contains(.accept) { primaryActionButton("Approve") { answer(request, .accept) } }
            if decisions.contains(.acceptForSession) {
                secondaryActionButton("Approve for session") { answer(request, .acceptForSession) }
            }
            if decisions.contains(.decline) { declineButton(request) }
        } else {
            // Switching views leaves the decision pending in the terminal.
            if let showTerminal {
                primaryActionButton("Answer in Terminal") { showTerminal(.prompt) }
                    .accessibilityIdentifier("agent.chat.answerInTerminal")
            }
        }
    }

    private func declineButton(_ request: AgentChatPendingRequest) -> some View {
        Button {
            answer(request, .decline)
        } label: {
            Text("Decline")
                .font(.callout)
                .foregroundStyle(theme.chatDisclosureForeground)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(minHeight: Self.approvalButtonMinHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func primaryActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(theme.background)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(minHeight: Self.approvalButtonMinHeight)
                .background(theme.chatDisclosureForeground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func secondaryActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(theme.chatDisclosureForeground)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(minHeight: Self.approvalButtonMinHeight)
                .background(theme.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.chatDisclosureForeground.opacity(0.28)))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    static func title(for kind: AgentChatPendingRequest.Kind) -> String {
        switch kind {
        case .commandApproval: "Run command?"
        case .fileChangeApproval: "Apply file changes?"
        case .other: "Agent needs an answer"
        }
    }

    private func answer(_ request: AgentChatPendingRequest, _ decision: AgentChatDecision) {
        Task { await model.answer(request, decision) }
    }

    /// The agent's latest reply, kept in view above an expanded draft.
    @ViewBuilder private func lastReply(_ presentation: AgentChatPresentation.Transcript) -> some View {
        if let reply = presentation.rows.last(where: { !$0.isWhy && $0.items.last?.kind == .agent })?.items.last {
            Button { model.isDraftExpanded = false } label: {
                HStack(spacing: 6) {
                    Text(agentName).font(.caption.weight(.semibold))
                    Text(reply.text.replacingOccurrences(of: "\n", with: " ")).font(.caption).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.caption2)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show conversation")
        }
    }

    #if os(macOS)
    private static let approvalButtonMinHeight: CGFloat = 30
    #else
    private static let approvalButtonMinHeight: CGFloat = 44
    #endif
}

private struct AgentChatComposerView: View {
    @Bindable var model: AgentChatModel
    let tabID: String
    let agentName: String
    let theme: GhosttyThemeColors
    let isPaneFocused: Bool
    let snapshot: AgentChatSnapshot
    @Binding var composerFocused: Bool
    @State private var highlighted = 0
    /// The draft for which the user dismissed the menu with Escape.
    @State private var dismissedDraft: String?
    private struct FocusTrigger: Equatable {
        let tabID: String
        let isPaneFocused: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.isReconnecting && model.unavailable == nil, !model.queuedMessages.isEmpty {
                queueTray
                    .frame(maxWidth: 748)
                    .padding(.horizontal, Self.composerHorizontalPadding + 6)
            }
            if snapshot.supportsImages == true || snapshot.supportsDocuments == true || model.hasAttachments {
                WorktreePromptImages(images: $model.draftImages, documents: $model.draftDocuments,
                                     preparation: $model.attachmentPreparation, acceptsDocuments: snapshot.supportsDocuments == true) {
                    draftEditor
                }
            } else {
                draftEditor
            }
        }
        #if os(macOS)
        .onChange(
            of: FocusTrigger(tabID: tabID, isPaneFocused: isPaneFocused),
            initial: true
        ) { _, trigger in
            guard trigger.isPaneFocused,
                  !model.isBrowsingCommands, model.snapshot?.endedReason == nil else { return }
            // Defer until the native editor is mounted before moving focus.
            Task { composerFocused = true }
        }
        #else
        .onChange(of: model.wantsKeyboard, initial: true) { _, wanted in
            guard wanted else { return }
            model.wantsKeyboard = false
            guard isPaneFocused, !model.isBrowsingCommands, snapshot.endedReason == nil else { return }
            Task { composerFocused = true }
        }
        #endif
        .onChange(of: model.isDraftExpanded) { _, _ in
            // Expanding swaps in another editor. Focus it once it is on
            // screen, so the keyboard stays up.
            Task { composerFocused = true }
        }
    }

    @ViewBuilder private var draftEditor: some View {
        if model.isDraftExpanded { draftCard } else { composer }
    }

    /// The command the typed slash would choose, and how many others match.
    private var matches: [AgentChatCommand] {
        dismissedDraft == model.draft ? [] : model.slashMatches
    }

    /// AGENT-6.233: the user's text no longer matches what the terminal holds.
    private var terminalDraftHint: some View {
        Label("Terminal draft changed", systemImage: "apple.terminal")
            .font(.caption).foregroundStyle(.secondary)
            .help(model.snapshot?.terminalDraft ?? "")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.isBrowsingCommands { matchRow }
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            } else if model.terminalDraftDiverged {
                terminalDraftHint.padding(.horizontal, 4)
            }
            HStack(alignment: .bottom, spacing: 4) {
                #if os(iOS)
                if composerFocused {
                    Button {
                        composerFocused = false
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.controlSize, height: Self.controlSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Hide keyboard")
                    .accessibilityIdentifier("agent.chat.keyboard.hide")
                }
                #endif
                if model.snapshot?.commands.isEmpty == false {
                    Button {
                        model.isBrowsingCommands.toggle()
                        composerFocused = !model.isBrowsingCommands
                    } label: {
                        Group {
                            if model.isBrowsingCommands {
                                Image(systemName: "keyboard").font(.system(size: 13, weight: .medium))
                            } else {
                                Text("/").font(.system(size: 15, weight: .semibold, design: .monospaced))
                            }
                        }
                        .foregroundStyle(model.isBrowsingCommands ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(model.isBrowsingCommands ? "Hide Commands" : "Commands")
                }
                compactEditor
                if !model.draft.isEmpty {
                    Button {
                        model.isBrowsingCommands = false
                        model.isDraftExpanded = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(width: Self.controlSize, height: Self.controlSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Expand Draft")
                }
                if matches.isEmpty { sendActions }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Self.composerCornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Self.composerCornerRadius, style: .continuous).strokeBorder(.primary.opacity(0.14)))
            .buttonStyle(.plain)
            if model.isBrowsingCommands { commandList }
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, Self.composerHorizontalPadding)
        .padding(.top, 6).padding(.bottom, Self.composerBottomPadding)
        .frame(maxWidth: .infinity)
        .background(theme.background)
        .onChange(of: matches.map(\.id)) { _, _ in highlighted = 0 }
        .onChange(of: composerFocused) { _, focused in
            // Typing again brings the keyboard back in the list's place. An
            // unchanged value is not written: every write redraws the view.
            if focused, model.isBrowsingCommands { model.isBrowsingCommands = false }
        }
    }

    @ViewBuilder private var sendActions: some View {
        if model.supportsSteering, model.isTurnActive {
            HStack(spacing: 4) {
                stopButton
                if model.canSend {
                    Button(action: send) {
                        Label("Send now", systemImage: "arrow.up")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(theme.chatUserBubbleForeground)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 32)
                            .background(theme.chatUserBubbleBackground, in: Capsule())
                            .frame(minHeight: Self.controlSize)
                            .contentShape(Rectangle())
                    }
                    .font(.caption.weight(.semibold))
                    .help("Send now (↵)")
                }
            }
        } else if !model.supportsSteering || model.snapshot?.turnState == .idle {
            sendButton
        }
    }

    private var stopButton: some View {
        Button {
            Task { await model.interrupt() }
        } label: {
            ZStack {
                Circle().fill(.primary.opacity(0.16))
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.primary)
            }
            .frame(width: 30, height: 30)
            .frame(width: Self.controlSize, height: Self.controlSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isInterrupting)
        .opacity(model.isInterrupting ? 0.45 : 1)
        .accessibilityLabel("Stop turn")
        .help("Stop turn")
    }

    /// The editor at one to five lines. A hidden copy of the draft sets the
    /// height: an editor asked for its own ideal size makes UIKit lay out
    /// without end when the view opens with the keyboard.
    private var compactEditor: some View {
        // A trailing line break has no height of its own in a label.
        Text(model.draft.isEmpty || model.draft.hasSuffix("\n") ? model.draft + " " : model.draft)
            .font(.body)
            .lineLimit(1...5)
            .padding(Self.editorInsets)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .overlay { editor }
            .padding(.vertical, Self.editorMargin)
    }

    #if os(macOS)
    private static let controlSize: CGFloat = 32
    private static let composerCornerRadius: CGFloat = 16
    fileprivate static let composerHorizontalPadding: CGFloat = 20
    private static let composerBottomPadding: CGFloat = 14
    private static let editorInsets = EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
    private static let editorMargin: CGFloat = 7
    #else
    private static let controlSize: CGFloat = 44
    private static let composerCornerRadius: CGFloat = 22
    fileprivate static let composerHorizontalPadding: CGFloat = 12
    private static let composerBottomPadding: CGFloat = 10
    /// The space UIKit's text view keeps around its text.
    private static let editorInsets = EdgeInsets(top: 10, leading: 4, bottom: 10, trailing: 4)
    private static let editorMargin: CGFloat = 0
    #endif

    private var editor: some View {
        AgentChatPasteTextView(text: $model.draft, focus: $composerFocused, foreground: theme.foreground) { key, modifiers in
            handle(key, modifiers: modifiers, matches: matches)
        }
        .overlay(alignment: .topLeading) {
            if model.draft.isEmpty {
                Text("Message \(agentName)").foregroundStyle(.secondary)
                    .padding(Self.editorInsets)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private var sendButton: some View {
        Button(action: send) {
            ZStack {
                Circle().fill(theme.chatUserBubbleBackground)
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.chatUserBubbleForeground)
            }
            .frame(width: 30, height: 30)
            .frame(width: Self.controlSize, height: Self.controlSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Send")
        .disabled(!model.canSend)
        .opacity(model.canSend ? 1 : 0.35)
    }

    private var queueTray: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Queued").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(model.queuedMessages) { message in
                        HStack(spacing: 8) {
                            Text(message.text).lineLimit(1)
                            Spacer(minLength: 0)
                            Button("Send now") { Task { await model.promoteQueued(message.id) } }
                            Button {
                                recall(message.id)
                            } label: {
                                Image(systemName: "arrow.up")
                                    .frame(minWidth: Self.controlSize, minHeight: Self.controlSize)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Edit queued message")
                            .disabled(!model.canEditQueued)
                            Button {
                                Task { await model.cancelQueued(message.id) }
                            } label: {
                                Image(systemName: "xmark")
                                    .frame(minWidth: Self.controlSize, minHeight: Self.controlSize)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Cancel queued message")
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .frame(minHeight: Self.controlSize)
                        .padding(.leading, 8)
                    }
                }
            }
            .frame(height: Self.controlSize * CGFloat(min(3, model.queuedMessages.count)))
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// One line for what the typed slash matches. Up and Down move through
    /// the other matches.
    @ViewBuilder private var matchRow: some View {
        let matches = matches
        if !matches.isEmpty {
            let command = matches[min(highlighted, matches.count - 1)]
            Button { choose(command) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(command.invocation).font(.system(.callout, design: .monospaced).weight(.medium))
                    Text(command.description).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    if matches.count > 1 {
                        Text("+\(matches.count - 1)").font(.caption).foregroundStyle(.tertiary)
                            .accessibilityLabel("\(matches.count - 1) more")
                    }
                }
                .padding(.horizontal, 14).frame(height: 36)
                .background(.primary.opacity(0.1), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    /// Every command the agent offers, shown where the keyboard was.
    private var commandList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(agentName) commands").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 2)
                ForEach(model.snapshot?.commands ?? []) { command in
                    Button { choose(command) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(command.invocation).font(.system(.callout, design: .monospaced).weight(.medium))
                                if let hint = command.argumentHint {
                                    Text(hint).font(.system(.caption, design: .monospaced)).foregroundStyle(.tertiary)
                                }
                            }
                            Text(command.description).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6).padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().opacity(0.4)
                }
            }
        }
        .frame(height: 300)
        .accessibilityLabel("Commands")
    }

    /// The draft at full height, for a message of many lines.
    private var draftCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button("Collapse Draft", systemImage: "chevron.down") { model.isDraftExpanded = false }
                    .labelStyle(.iconOnly).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                Text("Draft to \(agentName)").font(.subheadline.weight(.semibold))
                Spacer()
                sendActions
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8).padding(.vertical, 6)
            Divider().opacity(0.5)
            editor.padding(.horizontal, 8).padding(.top, 4).frame(maxHeight: .infinity)
            matchRow.padding(.horizontal, 8).padding(.bottom, 6)
            if let notice = model.notice {
                Divider().opacity(0.5)
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 8)
            } else if model.terminalDraftDiverged {
                Divider().opacity(0.5)
                terminalDraftHint
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.14)))
        .padding(.horizontal, 12).padding(.bottom, 10)
        .onChange(of: matches.map(\.id)) { _, _ in highlighted = 0 }
    }

    /// Hardware keys only. On the software keyboard Return adds a line and
    /// the Send button submits.
    private func handle(_ key: KeyEquivalent, modifiers: EventModifiers, matches: [AgentChatCommand]) -> Bool {
        if key == .return, modifiers.contains(.option), !modifiers.contains(.shift) {
            guard model.supportsSteering else { return false }
            Task { await model.queue() }
            return true
        }
        if !matches.isEmpty {
            switch key {
            case .downArrow:
                highlighted = min(highlighted + 1, matches.count - 1)
                return true
            case .upArrow:
                highlighted = max(highlighted - 1, 0)
                return true
            case .return where !modifiers.contains(.shift):
                choose(matches[min(highlighted, matches.count - 1)])
                return true
            case .escape:
                dismissedDraft = model.draft
                return true
            default:
                return false
            }
        }
        switch key {
        case .return where !modifiers.contains(.shift):
            send()
            return true
        case .upArrow where !model.isBrowsingCommands && model.canRecallQueued:
            guard let last = model.queuedMessages.last else { return false }
            recall(last.id)
            return true
        case .escape where !model.isBrowsingCommands && model.draft.isEmpty && !model.hasAttachments && model.isTurnActive && model.supportsSteering:
            Task { await model.interrupt() }
            return true
        default:
            return false
        }
    }

    private func choose(_ command: AgentChatCommand) {
        model.choose(command)
        composerFocused = true
    }

    private func recall(_ id: String) {
        Task {
            await model.editQueued(id)
            if !model.draft.isEmpty { composerFocused = true }
        }
    }

    private func send() {
        Task { await model.send() }
    }
}

@available(macOS 15, iOS 18, *)
private struct AgentChatModernScrollView: View {
    let snapshot: AgentChatSnapshot
    let presentation: AgentChatPresentation.Transcript
    let agentName: String
    let markdown: AgentChatMarkdown.Cache
    let explanations: FiveWhysHistory
    let theme: GhosttyThemeColors
    let worktreePath: String?
    let railTopInset: CGFloat
    let scrollToBottomTrigger: Int
    let onDismissKeyboard: (() -> Void)?
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var scrollState = AgentChatScrollState()
    @State private var scrollMetrics = AgentChatScrollRail.ScrollMetrics.zero
    @State private var rowTops: [String: Int] = [:]
    @State private var staticProjection: AgentChatScrollRail.StaticProjection?

    private struct RailProjectionKey: Equatable {
        let sequence: Int
        let agentName: String
        let rowTops: [String: Int]
        let totalUnits: Int
    }

    private struct ContentSignature: Equatable {
        let rowCount: Int
        let lastRowID: String?
        let lastItemTextCount: Int
        let lastItemStepCount: Int
        let isTurnActive: Bool
        let requestCount: Int
    }

    private var contentSignature: ContentSignature {
        let lastRow = presentation.rows.last
        return ContentSignature(
            rowCount: presentation.rows.count,
            lastRowID: lastRow?.id,
            lastItemTextCount: lastRow?.items.last?.text.utf8.count ?? 0,
            lastItemStepCount: lastRow?.items.count ?? 0,
            isTurnActive: snapshot.turnState == .active && snapshot.endedReason == nil,
            requestCount: snapshot.requests.count
        )
    }

    private var railProjectionKey: RailProjectionKey {
        RailProjectionKey(
            sequence: presentation.sequence,
            agentName: agentName,
            rowTops: rowTops,
            totalUnits: scrollMetrics.totalHeight > 0 ? max(1, Int(scrollMetrics.totalHeight.rounded())) : 0
        )
    }

    #if os(macOS)
    private static let jumpHitSize: CGFloat = 38
    #else
    private static let jumpHitSize: CGFloat = 44
    #endif
    private static let jumpBottomPadding: CGFloat = 6

    var body: some View {
        let railMessages = presentation.railMessages
        let viewport = AgentChatScrollRail.viewport(for: scrollMetrics)
        ScrollView {
            AgentChatTranscriptView(
                snapshot: snapshot,
                presentation: presentation,
                markdown: markdown,
                explanations: explanations,
                theme: theme,
                worktreePath: worktreePath,
                onDismissKeyboard: onDismissKeyboard
            )
        }
        .onPreferenceChange(AgentChatRailRowTopsKey.self) { tops in
            if rowTops != tops { rowTops = tops }
        }
        .onChange(of: railProjectionKey, initial: true) { _, key in
            staticProjection = AgentChatScrollRail.staticProjection(
                messages: presentation.railMessages,
                agentName: key.agentName,
                rowTops: key.rowTops,
                totalHeight: CGFloat(key.totalUnits)
            )
        }
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .clipped()
        .onScrollPhaseChange { _, newPhase in
            let interacting = newPhase == .interacting || newPhase == .decelerating
            scrollState.scrollPhaseChanged(interacting: interacting)
        }
        .onScrollGeometryChange(for: AgentChatScrollRail.ScrollMetrics.self) { geometry in
            AgentChatScrollRail.ScrollMetrics(
                contentHeight: geometry.contentSize.height,
                topInset: geometry.contentInsets.top,
                bottomInset: geometry.contentInsets.bottom,
                visibleMinY: geometry.visibleRect.minY,
                visibleMaxY: geometry.visibleRect.maxY,
                visibleHeight: geometry.visibleRect.height,
                containerHeight: geometry.containerSize.height
            )
        } action: { old, new in
            scrollMetrics = new
            scrollState.updateGeometry(
                contentHeight: new.contentHeight,
                topInset: new.topInset,
                bottomInset: new.bottomInset,
                visibleMaxY: new.visibleMaxY,
                containerHeight: new.containerHeight
            )
            // Keep the latest message visible when the keyboard resizes the container
            // or when streaming text grows while pinned to the bottom.
            let containerResized = abs(new.containerHeight - old.containerHeight) > 1
            let contentGrew = new.contentHeight > old.contentHeight + 1
            if scrollState.isPinnedToBottom, !scrollState.isUserInteracting,
               containerResized || contentGrew || (scrollState.isSettling && scrollState.lastDistanceFromBottom > 1) {
                scrollToBottom(animated: false, messagesArrived: contentGrew && !containerResized)
            }
        }
        .task(id: scrollState.containerChanges) {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            if scrollState.layoutSettled() { scrollToBottom(animated: false) }
        }
        .onChange(of: contentSignature) { _, _ in
            guard scrollState.isPinnedToBottom, !scrollState.isUserInteracting else { return }
            scrollToBottom(animated: false, messagesArrived: true)
        }
        .onChange(of: scrollToBottomTrigger) { _, _ in
            scrollState.pinToBottom()
            scrollToBottom(animated: true)
        }
        .overlay(alignment: .bottom) {
            // Without room for the button, it would cover what is above the conversation.
            if scrollState.isScrolledUp, scrollMetrics.containerHeight >= Self.jumpHitSize + Self.jumpBottomPadding {
                Button {
                    scrollState.pinToBottom()
                    scrollToBottom(animated: true)
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(theme.chatAgentBubbleBackground, in: Circle())
                        .overlay(Circle().strokeBorder(theme.chatAgentBubbleBorder, lineWidth: 1))
                        .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                        .frame(width: Self.jumpHitSize, height: Self.jumpHitSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to latest")
                .padding(.bottom, Self.jumpBottomPadding)
            }
        }
        .agentChatScrollRail(
            hasRail: !railMessages.isEmpty,
            projection: staticProjection,
            viewport: viewport,
            background: theme.background,
            topInset: railTopInset,
            onScroll: handleRailScroll(toRow:)
        )
    }

    private func handleRailScroll(toRow row: Int) {
        let command = AgentChatScrollRail.scrollCommand(forRow: row, metrics: scrollMetrics)
        scrollState.didRequestRailScroll(distanceFromBottom: command.distanceFromBottom, scrollable: command.scrollable)
        guard command.scrollable else { return }
        if command.distanceFromBottom <= 1 {
            scrollToBottom(animated: false)
        } else {
            scrollPosition.scrollTo(y: command.targetY)
        }
    }

    private func scrollToBottom(animated: Bool, messagesArrived: Bool = false) {
        withAnimation(animated ? .easeOut(duration: 0.2) : nil) {
            // SwiftUI finds the edge when it lays out, so more messages can't make the request
            // out of date. A fixed offset can be applied late and pull the view back up. But
            // SwiftUI ignores the edge while it is still the last request, so moving there
            // again for any other reason needs an offset (AGENT-6.425).
            if messagesArrived || scrollPosition.edge != .bottom {
                scrollPosition.scrollTo(edge: .bottom)
            } else {
                scrollPosition.scrollTo(y: scrollState.nextBottomOffset(maxScrollOffset: scrollMetrics.maxScrollOffset))
            }
        }
    }
}

private struct AgentChatLegacyScrollView: View {
    private static let scrollCoordinateSpace = "agent.chat.legacy.scroll"

    let snapshot: AgentChatSnapshot
    let presentation: AgentChatPresentation.Transcript
    let agentName: String
    let markdown: AgentChatMarkdown.Cache
    let explanations: FiveWhysHistory
    let theme: GhosttyThemeColors
    let worktreePath: String?
    let railTopInset: CGFloat
    let scrollToBottomTrigger: Int
    let onDismissKeyboard: (() -> Void)?
    @State private var rowTops: [String: Int] = [:]
    @State private var contentHeight: CGFloat = 0
    @State private var containerHeight: CGFloat = 0
    @State private var scrollOffsetY: CGFloat = 0

    var body: some View {
        let railMessages = presentation.railMessages
        let visibleMinY = max(0, min(max(0, contentHeight - containerHeight), scrollOffsetY))
        let metrics = AgentChatScrollRail.ScrollMetrics(
            contentHeight: contentHeight,
            topInset: 0,
            bottomInset: 0,
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMinY + containerHeight,
            visibleHeight: containerHeight,
            containerHeight: containerHeight
        )
        let projection = AgentChatScrollRail.staticProjection(
            messages: railMessages,
            agentName: agentName,
            rowTops: rowTops,
            totalHeight: metrics.totalHeight
        )
        ScrollViewReader { proxy in
            ScrollView {
                AgentChatTranscriptView(
                    snapshot: snapshot,
                    presentation: presentation,
                    markdown: markdown,
                    explanations: explanations,
                    theme: theme,
                    worktreePath: worktreePath,
                    onDismissKeyboard: onDismissKeyboard
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named(Self.scrollCoordinateSpace)).minY } action: {
                    scrollOffsetY = $0
                }
            }
            .coordinateSpace(name: Self.scrollCoordinateSpace)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { containerHeight = $0 }
            .onPreferenceChange(AgentChatRailRowTopsKey.self) { tops in
                if rowTops != tops { rowTops = tops }
            }
            .defaultScrollAnchor(.bottom)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .clipped()
            .onChange(of: scrollToBottomTrigger) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(AgentChatTranscriptView.bottomAnchorID, anchor: .bottom)
                }
            }
            .agentChatScrollRail(
                hasRail: !railMessages.isEmpty,
                projection: projection,
                viewport: AgentChatScrollRail.viewport(for: metrics),
                background: theme.background,
                topInset: railTopInset
            ) { row in
                let command = AgentChatScrollRail.scrollCommand(forRow: row, metrics: metrics)
                guard command.scrollable else { return }
                if command.distanceFromBottom <= 1 {
                    proxy.scrollTo(AgentChatTranscriptView.bottomAnchorID, anchor: .bottom)
                } else if let map = projection?.map, let mark = map.nearestMark(toRow: row) {
                    proxy.scrollTo(mark.eventID, anchor: .top)
                }
            }
        }
    }
}
