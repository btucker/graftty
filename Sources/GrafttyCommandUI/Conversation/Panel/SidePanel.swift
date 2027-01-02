import GrafttyProtocol
import SwiftUI

/// Shows what the user or the agent opened, beside the conversation or in a sheet over it.
public struct SidePanel: View {
    private let model: ConversationModel
    private let theme: GhosttyThemeColors
    private let agentName: String
    private let openTerminal: @MainActor () -> Void
    @Environment(\.conversationArrangement) private var arrangement
    @Environment(\.conversationPanelHost) private var host
    @State private var open = ConversationOpenRows()
    /// Stays while the panel leaves.
    @State private var last: ConversationPanelItem?
    @State private var cameFromResults = false
    @State private var width: CGFloat = 0
    @State private var loaded: Loaded?
    @State private var attempts = 0
    @FocusState private var isFocused: Bool

    private struct Loaded {
        let item: ConversationPanelItem
        let content: PanelContent
    }

    /// What loads again when it changes.
    private struct Load: Equatable {
        let item: ConversationPanelItem?
        let attempts: Int
        let openings: Int
        let results: [ConversationResult]?
    }

    public init(model: ConversationModel, theme: GhosttyThemeColors, agentName: String, openTerminal: @escaping @MainActor () -> Void = {}) {
        self.model = model
        self.theme = theme
        self.agentName = agentName
        self.openTerminal = openTerminal
    }

    private var isSheet: Bool { arrangement == .stacked }

    public var body: some View {
        let style = PanelStyle(theme: theme), metrics = isSheet ? PanelMetrics.sheet : .mac(width: width)
        ZStack(alignment: .topTrailing) {
            if let item = model.panel ?? last {
                let page = page(item)
                VStack(alignment: .leading, spacing: 0) {
                    PanelHeader(page: page, metrics: metrics, style: style, isSheet: isSheet, goBack: isSheet && cameFromResults ? { model.panel = .results } : nil,
                                close: close)
                        .id(page)
                        .transition(Self.arrival)
                    content(item, metrics, style)
                        .padding(.top, metrics.spaceBeforeBody)
                        .id(item)
                        .transition(Self.arrival)
                }
                .padding(metrics.insets)
                .animation(.easeOut(duration: ConversationMotion.fadeIn), value: page)
                .animation(.easeOut(duration: ConversationMotion.fadeIn), value: item)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(page.title)
                .task(id: Load(item: item, attempts: attempts, openings: model.panelOpenings, results: diffResults(item))) { await load(item) }
            }
            if !isSheet {
                PanelCloseButton(style: style, action: close).padding(PanelMetrics.closeInsets)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: isSheet ? nil : .infinity, alignment: .topLeading)
        .background { GeometryReader { geometry in Color.clear.onChange(of: geometry.size.width, initial: true) { width = $1 } } }
        .background(isSheet ? style.palette.raised : style.palette.sunk)
        .overlay(alignment: .leading) { if !isSheet { style.palette.hairline.frame(width: ConversationMetrics.hairline) } }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        #if os(iOS)
        .onKeyPress(.escape) {
            close()
            return .handled
        }
        #endif
        .onChange(of: model.panel, initial: true) { old, new in
            guard let new else { return }
            last = new
            cameFromResults = old == .results && new != .results
            // An offer must not take the keys from someone who types.
            guard model.offeredPanel != new else { return }
            isFocused = true
            AccessibilityNotification.Announcement(page(new).title).post()
        }
    }

    /// What is new fades in, and what it replaces is gone at once.
    private static var arrival: AnyTransition { .asymmetric(insertion: .opacity, removal: .identity) }

    private func close() { model.panel = nil }

    private func diffResults(_ item: ConversationPanelItem) -> [ConversationResult]? {
        if case .diff(let id) = item { model.results(inRow: id) } else { nil }
    }

    private func load(_ item: ConversationPanelItem) async {
        guard let content = await PanelLoader(model: model, host: host).content(of: item), !Task.isCancelled else { return }
        if case .markdown(let document, _) = content { open.hold(document) }
        loaded = .init(item: item, content: content)
    }

    private func loadedContent(_ item: ConversationPanelItem) -> PanelContent? { loaded.flatMap { $0.item == item ? $0.content : nil } }

    // MARK: Words

    private func page(_ item: ConversationPanelItem) -> PanelPage {
        switch item {
        case .ask(let id):
            guard let state = model.pictureState(of: id) else { return .init(kicker: "Picture", title: "This picture is gone") }
            return .init(kicker: model.ask(id)?.state == .open ? "Now" : "From an earlier question", title: state.title, status: state.status, isPlanned: state.isPlanned)
        case .plan(let id):
            let ask = model.ask(id), plan = PanelPlan(ask?.plan ?? "")
            return .init(kicker: "Plan", title: plan.title ?? "\(agentName)’s plan", status: ask.map(PanelPlan.status), isPlanned: true)
        case .diff(let id):
            let counts: (title: String, counts: String)? = if case .diff(let diff, _)? = loadedContent(item) { (diff.title, diff.counts) } else { nil }
            return .init(kicker: model.ask(id) != nil ? "Proposed change" : pullRequest(beside: id) ?? "Changed files",
                         title: counts?.title ?? "Changes", status: counts?.counts)
        case .file(let path):
            let path = path as NSString, folder = path.deletingLastPathComponent
            return .init(kicker: folder.isEmpty ? "File" : folder, title: path.lastPathComponent)
        case .image(let target):
            let url = URL(string: target), name = url?.lastPathComponent ?? (target as NSString).lastPathComponent
            return .init(kicker: url?.host() ?? "Picture", title: name.isEmpty || name == "/" ? "Picture" : name)
        case .preview(let target): return .init(kicker: "Preview", title: (target as NSString).lastPathComponent)
        case .results: return .init(kicker: "Newest first", title: "Results")
        }
    }

    private func pullRequest(beside rowID: String) -> String? {
        model.results(inRow: rowID)?.last { $0.kind == .pullRequest }.flatMap { URL(string: $0.target)?.lastPathComponent }.flatMap { Int($0) }.map { "PR #\($0)" }
    }

    private static func name(of item: ConversationPanelItem) -> String {
        switch item {
        case .ask, .image: "picture"
        case .plan: "plan"
        case .diff: "diff"
        case .file: "file"
        case .preview: "preview"
        case .results: "list"
        }
    }

    // MARK: Content

    @ViewBuilder private func content(_ item: ConversationPanelItem, _ metrics: PanelMetrics, _ style: PanelStyle) -> some View {
        if case .page(let url)? = loadedContent(item) {
            PanelPageView(url: url, theme: theme)
                .frame(maxWidth: .infinity, minHeight: isSheet ? PanelMetrics.shortestPage : 0, maxHeight: .infinity)
                .padding(.bottom, metrics.bodyBottom)
        } else {
            let isSunk = isSheet && isCode(item)
            ScrollView {
                inside(item, metrics, style).leading().padding(.bottom, metrics.bodyBottom)
                    .padding(isSunk ? EdgeInsets(top: metrics.insets.leading, leading: metrics.insets.leading, bottom: 0, trailing: metrics.insets.trailing) : .init())
            }
            .background(isSunk ? style.palette.sunk : .clear)
            .scrollBounceBehavior(.basedOnSize)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: metrics.fade)
                }
            }
            .padding(.horizontal, isSunk ? -metrics.insets.leading : 0)
        }
    }

    private func isCode(_ item: ConversationPanelItem) -> Bool {
        switch loadedContent(item) {
        case .diff, .code: true
        default: false
        }
    }

    @ViewBuilder private func inside(_ item: ConversationPanelItem, _ metrics: PanelMetrics, _ style: PanelStyle) -> some View {
        switch item {
        case .ask(let id):
            if let state = model.pictureState(of: id) {
                PanelPicture(state: state, limits: model.pictureLimits(of: id), agentName: agentName, metrics: metrics, style: style)
            }
        case .plan(let id): markdown(PanelPlan(model.ask(id)?.plan ?? "").text, item, style)
        case .results: PanelResults(context: context(style))
        case .diff, .file, .image, .preview: loadedView(item, metrics, style)
        }
    }

    @ViewBuilder private func loadedView(_ item: ConversationPanelItem, _ metrics: PanelMetrics, _ style: PanelStyle) -> some View {
        switch loadedContent(item) {
        case nil: note("Loading…", metrics, style)
        case .diff(let diff, let isCut):
            PanelDiffView(diff: diff, metrics: metrics, style: style, keepsNames: isSheet)
            if isCut { note("The rest of this diff is too long to show here.", metrics, style) }
        case .picture(let image):
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .frame(maxWidth: CGFloat(image.width))
                .accessibilityElement().accessibilityLabel(page(item).title).accessibilityAddTraits(.isImage)
                .accessibilityIdentifier("conversation.panel.image")
        case .drawing(let svg): PanelDrawingView(svg: svg)
        case .unsafeDrawing: note(PanelPicture.unsafe, metrics, style)
        case .markdown(_, let parts): PanelDocument(parts: parts, context: context(style, of: item))
        case .code(let pieces, let language): PanelCode(id: "panel-\(item)", pieces: pieces, language: language, metrics: metrics, context: context(style))
        case .page: EmptyView()
        case .unknown: note("Chat can’t show this kind of \(Self.name(of: item)).", metrics, style)
        case .tooLarge: note("This \(Self.name(of: item)) is too large to show here.", metrics, style)
        case .unavailable: note("This \(Self.name(of: item)) can’t be shown here.", metrics, style)
        case .failed:
            VStack(alignment: .leading, spacing: ConversationMetrics.blockSpacing) {
                note("This \(Self.name(of: item)) couldn’t be loaded.", metrics, style)
                Button("Try again") {
                    loaded = nil
                    attempts += 1
                }
                .buttonStyle(ConversationLinkStyle(context: context(style)))
                .accessibilityIdentifier("conversation.panel.retry")
            }
        }
    }

    private func note(_ words: String, _ metrics: PanelMetrics, _ style: PanelStyle) -> some View {
        Text(words).conversationText(metrics.shared.body).foregroundStyle(style.palette.quiet)
    }

    private func context(_ style: PanelStyle, of item: ConversationPanelItem? = nil) -> ConversationRowContext {
        var context = ConversationRowContext(model: model, open: open, agentName: agentName, theme: theme, palette: style.palette, openTerminal: openTerminal)
        switch item {
        case .file(let path), .preview(let path): context.folder = (path as NSString).deletingLastPathComponent
        default: break
        }
        return context
    }

    @ViewBuilder private func markdown(_ text: String, _ item: ConversationPanelItem, _ style: PanelStyle) -> some View {
        let row = ConversationRow(id: "panel-\(item)", content: .automatic(text))
        if let part = ConversationPart.parts(of: row, isOpen: false).first {
            ConversationMarkdownView(text: text, part: part, context: context(style)).frame(maxWidth: PanelMetrics.textWidth, alignment: .leading)
        }
    }
}

extension ConversationModel {
    /// Any device can have answered, and then only the summary says what was picked.
    private func picks(in askID: String, of ask: ConversationAsk) -> [String] {
        if case .answered(let summary) = ask.state {
            let labels = ask.questions.flatMap(\.options).map(\.label)
            return labels.contains(summary) ? [summary] : labels.filter { ", \(summary), ".contains(", \($0), ") }
        }
        guard let choice, choice.askID == askID else { return [] }
        return ask.questions.flatMap { choice.answers[$0.id] ?? [] }
    }

    /// The first picked label that has a picture, or else the first.
    private func pictured(in askID: String, of ask: ConversationAsk) -> String? {
        let picks = picks(in: askID, of: ask)
        return picks.first { ask.picture?.states[$0] != nil } ?? picks.first
    }

    func pictureState(of askID: String) -> ConversationPicture.State? {
        guard let ask = ask(askID), let picture = ask.picture else { return nil }
        return pictured(in: askID, of: ask).flatMap { picture.states[$0] } ?? picture.start
    }

    func pictureLimits(of askID: String) -> [String] {
        guard let ask = ask(askID) else { return [] }
        return pictured(in: askID, of: ask).flatMap { ask.effects[$0]?.limits } ?? []
    }
}

struct PanelPage: Hashable {
    let kicker: String
    let title: String
    var status: String?
    var isPlanned: Bool?
}

/// A plan whose own first heading is the panel's title.
struct PanelPlan: Equatable {
    let title: String?
    let text: String

    init(_ plan: String) {
        let plan = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = plan.prefix { !$0.isNewline }
        guard first.hasPrefix("# ") else {
            (title, text) = (nil, plan)
            return
        }
        let words = AgentChatMarkdown.blocks(String(first)).first.map { String($0.text.characters) } ?? ""
        title = words.isEmpty ? nil : words
        text = plan.dropFirst(first.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func status(_ ask: ConversationAsk) -> String {
        switch ask.state {
        case .open: "Proposed, nothing built yet"
        case .answered(let summary): summary
        case .withdrawn, .interrupted, .unknown: "No longer waiting for an answer"
        }
    }
}

private struct PanelHeader: View {
    let page: PanelPage
    let metrics: PanelMetrics
    let style: PanelStyle
    let isSheet: Bool
    let goBack: (() -> Void)?
    let close: () -> Void

    var body: some View {
        if isSheet { sheet } else { beside }
    }

    private var title: some View {
        Text(page.title).conversationText(metrics.shared.panelTitle, weight: ConversationMetrics.strong).foregroundStyle(style.palette.text)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    private var beside: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(page.kicker).conversationText(metrics.shared.body).foregroundStyle(style.palette.quiet).lineLimit(1).truncationMode(.middle)
                .frame(height: metrics.kickerHeight).padding(.bottom, metrics.spaceAfterKicker)
                .padding(.trailing, metrics.insets.trailing < PanelMetrics.closeTarget ? PanelMetrics.closeTarget : 0)
            title
            if let status = page.status {
                HStack(spacing: PanelMetrics.dashGap) {
                    if let isPlanned = page.isPlanned { dash(isPlanned) }
                    Text(status).fixedSize(horizontal: false, vertical: true)
                }
                .conversationText(metrics.status, weight: ConversationMetrics.strong)
                .foregroundStyle(page.isPlanned == true ? style.palette.yours : style.palette.text)
                .padding(.top, metrics.spaceBeforeStatus)
            }
        }
    }

    private var sheet: some View {
        HStack(spacing: ConversationMetrics.smallRadius) {
            if let goBack {
                Button(action: goBack) {
                    Image(systemName: "chevron.left").fontWeight(ConversationMetrics.strong).frame(width: metrics.shared.mainButtonTarget, height: metrics.shared.mainButtonTarget)
                        .contentShape(Rectangle())
                }
                .padding(.leading, -metrics.insets.leading + 2)
                .accessibilityLabel("Back to all results").accessibilityIdentifier("conversation.panel.back")
            }
            VStack(alignment: .leading, spacing: 0) {
                title
                Text([page.kicker, page.status].compactMap { $0 }.joined(separator: " · ")).conversationText(metrics.shared.small).foregroundStyle(style.palette.quiet)
            }
            .leading()
            Button(action: close) {
                Text("Done").conversationText(metrics.shared.body).fixedSize().frame(minWidth: metrics.shared.mainButtonTarget, minHeight: metrics.shared.mainButtonTarget, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("conversation.panel.close")
        }
        .buttonStyle(AskPressStyle())
        .foregroundStyle(style.palette.link)
    }

    /// Solid works today, and dashed is not built. The words beside it say so too.
    private func dash(_ isPlanned: Bool) -> some View {
        Path { path in
            path.move(to: .init(x: 0, y: PanelMetrics.dash.height / 2))
            path.addLine(to: .init(x: PanelMetrics.dash.width, y: PanelMetrics.dash.height / 2))
        }
        .stroke(isPlanned ? style.palette.yours : style.palette.text, style: .init(lineWidth: isPlanned ? 4 : 2, dash: isPlanned ? [11, 7] : []))
        .frame(width: PanelMetrics.dash.width, height: PanelMetrics.dash.height)
        .accessibilityHidden(true)
    }
}

private struct PanelCloseButton: View {
    let style: PanelStyle
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").fontWeight(.medium).foregroundStyle(isHovered ? style.palette.text : style.palette.quiet)
                .frame(width: PanelMetrics.closeTarget, height: PanelMetrics.closeTarget)
                .background(isHovered ? style.palette.raised : .clear, in: RoundedRectangle(cornerRadius: ConversationMetrics.mac.choiceRadius))
                .contentShape(Rectangle())
        }
        .buttonStyle(AskPressStyle())
        .onHover { isHovered = $0 }
        .help("Close")
        .accessibilityLabel("Close panel")
        .accessibilityIdentifier("conversation.panel.close")
    }
}

private struct PanelDocument: View {
    let parts: [ConversationPart]
    let context: ConversationRowContext

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(parts) { part in
                if case .message(let record) = part.row.content, case .message(let message) = record.body {
                    ConversationMarkdownView(text: message.text, part: part, context: context).padding(.bottom, space(after: part))
                }
            }
        }
        .frame(maxWidth: PanelMetrics.textWidth, alignment: .leading)
    }

    private func space(after part: ConversationPart) -> CGFloat {
        switch part.place.join {
        case .code(_, below: true), .table(_, _, below: true): 0
        default: part.place.isLast ? 0 : ConversationMetrics.blockSpacing
        }
    }
}

private struct PanelCode: View {
    let id: String
    let pieces: [String]
    let language: String?
    let metrics: PanelMetrics
    let context: ConversationRowContext

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(pieces.indices, id: \.self) { index in
                let piece = pieces[index], pieceID = "\(id)-\(index)"
                let isLong = piece.utf16.count > ConversationMetrics.longestLine
                let text = isLong ? AttributedString(piece) : AgentChatSyntaxHighlighter.cachedHighlight(piece, language: language, theme: context.theme)
                ConversationLongText(text, id: pieceID, partID: pieceID, context: context)
                    .conversationText(metrics.shared.stepCode, design: .monospaced)
                    .foregroundStyle(context.palette.text)
                    .leading()
            }
        }
    }
}
