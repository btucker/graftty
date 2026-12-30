import AppKit
import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// A waiting question shown with its document. Its actions and drafts come from the
/// Graftty window that opened it, so an answer still reaches the right host after the
/// person selects another worktree there.
@MainActor
struct PreviewQuestion {
    var context: SidebarWorktreeContext
    let actions: WorktreeContextActions?
    let store: WorktreeDecisionStore
    /// Files the question names that its document lacks.
    var missingFiles: [String] = []
    /// The entry that the question's own document replaces: a stand-in, or a file matched by
    /// name before the host linked one.
    var placeholderID: UUID?
    /// Called when the person closes the window with the question still showing.
    let onClose: () -> Void
}

enum PreviewQuestionLayout {
    static let sideWidth: CGFloat = 300
    static func isSideBySide(width: CGFloat) -> Bool { width >= 640 }

    static func insets(in size: CGSize, contentHeight: CGFloat) -> NativeFilePreviewTray.DocumentInsets {
        isSideBySide(width: size.width) ? .init(trailing: sideWidth)
            : .init(bottom: min(contentHeight, size.height * 0.6))
    }
}

/// Each worktree reuses a standard document window. Agent delivery never makes it key.
@MainActor
final class FilePreviewWindows: ObservableObject {
    static let shared = FilePreviewWindows(history: .shared, inline: .shared)
    weak var remoteHosts: RemoteMacsModel?

    func openAgentLink(_ url: URL, path: String?, session: String? = nil) {
        if let path, path.hasPrefix("/") {
            NSWorkspace.shared.open(url)
            return
        }
        if let path, let remoteHosts {
            for remote in remoteHosts.savedRemoteMacs {
                let identity = RemoteMacIdentity(remote)
                if let source = identity.previewedPath(path) {
                    remoteHosts.openAgentLink(url, from: identity, worktreePath: source, session: session)
                    return
                }
            }
        }
        AgentLinkAlert.show(AgentLink.Failure.unavailable)
    }

    /// One listing poll per worktree for the toolbar button and the window.
    let offerPolls = ResourceOfferPolls()
    private let history: FilePreviewHistory
    private let inline: ImagePreviewStore
    fileprivate let windowAnimationBehavior: NSWindow.AnimationBehavior
    @Published private(set) var theme: GhosttyTheme = .fallback
    private var catalogRequests: [String: (RemoteOpenRequest) async throws -> RemoteOpenResponse] = [:]
    private var controllers: [String: FilePreviewWindowController] = [:]
    private struct HiddenPreview {
        let entry: FilePreviewHistory.Entry
        let pane: PaneSlotID?
        /// Shown again with `entry` if it is still waiting.
        var question: PreviewQuestion?
    }
    private var hiddenPreviews: [HiddenPreview] = []
    private var syncing: Set<UUID> = []

    // Capture window order before AppKit raises the toolbar's window on mouse-down.
    // An agent can order a preview in front without making it key.
    private var clickMonitor: Any?
    private weak var clickSource: NSWindow?
    private weak var frontAtMouseDown: NSWindow?

    private var frontWindow: NSWindow? {
        NSApp.orderedWindows.first { $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace }
    }

    func recordMouseDown(in source: NSWindow?, appIsActive: Bool) {
        clickSource = source
        frontAtMouseDown = appIsActive ? frontWindow : nil
    }

    func isInFront(_ path: String, event: NSEvent?) -> Bool {
        guard let window = window(for: path), window.isVisible, !window.isMiniaturized, window.isOnActiveSpace else { return false }
        if let event, event.type == .leftMouseDown || event.type == .leftMouseUp,
           let clickSource, event.window === clickSource {
            return frontAtMouseDown === window
        }
        return frontWindow === window
    }

    func hiddenEntry(for path: String) -> FilePreviewHistory.Entry? {
        hiddenPreviews.first { $0.entry.worktreePath == path }?.entry
    }

    func hide(_ entry: FilePreviewHistory.Entry, inlinePane: PaneSlotID?) {
        objectWillChange.send()
        hiddenPreviews.removeAll { $0.entry.worktreePath == entry.worktreePath }
        hiddenPreviews.insert(HiddenPreview(entry: entry, pane: inlinePane, question: questions[entry.worktreePath]), at: 0)
        hiddenPreviews = Array(hiddenPreviews.prefix(FilePreviewHistory.maximumEntries))
        if let inlinePane { inline.dismiss(inlinePane) }
        else { controllers[entry.worktreePath]?.close() }
    }

    func restoreHidden(for path: String, inlinePane: PaneSlotID?, resolveWorktree: ((PaneSlotID) -> String?)?) -> Bool {
        guard let hidden = hiddenPreviews.first(where: { $0.entry.worktreePath == path }) else { return false }
        if let previousPane = hidden.pane {
            let target = inlinePane ?? previousPane
            if resolveWorktree == nil || resolveWorktree?(target) == path {
                showInline(hidden.entry, pane: target, worktreePath: path)
                return true
            }
        }
        show(hidden.entry, inlinePane: inlinePane, resolveInlineWorktree: resolveWorktree)
        return true
    }

    struct InlineTarget: Equatable {
        let id = UUID()
        let worktreePath: String
        let pane: PaneSlotID
    }
    @Published private(set) var inlineTarget: InlineTarget?

    /// Observed by the active Graftty window, which selects the worktree. The preview stays open.
    struct WorktreeTarget: Equatable {
        let id = UUID()
        let previewPath: String
    }
    @Published private(set) var worktreeTarget: WorktreeTarget?
    func goToWorktree(_ previewPath: String) { worktreeTarget = WorktreeTarget(previewPath: previewPath) }

    /// The previewed worktrees that Graftty can still select.
    @Published private(set) var reachableWorktrees: Set<String> = []
    func updateReachableWorktrees(_ paths: Set<String>) {
        if paths != reachableWorktrees { reachableWorktrees = paths }
    }

    /// Waiting questions by the worktree key of the window that shows each one.
    @Published private var questions: [String: PreviewQuestion] = [:]
    func question(for path: String) -> PreviewQuestion? { questions[path] }
    /// Clearing a question keeps its document open.
    func setQuestion(_ question: PreviewQuestion?, for path: String) { questions[path] = question }
    private var hiddenQuestions: [String: PreviewQuestion] {
        Dictionary(hiddenPreviews.compactMap { hidden in hidden.question.map { (hidden.entry.worktreePath, $0) } }) { first, _ in first }
    }
    /// The questions to follow, including those hidden with their document.
    var followedQuestions: [String: SidebarWorktreeContext] {
        questions.merging(hiddenQuestions) { open, _ in open }.mapValues(\.context)
    }

    /// Follows every question, whichever worktree is selected. One that was answered,
    /// superseded or dismissed closes its window, unless the person is still using it.
    /// Its document stays in the history.
    func refreshQuestions(_ current: (String) -> SidebarWorktreeContext?) {
        func refreshed(_ question: PreviewQuestion, for path: String) -> PreviewQuestion? {
            guard let context = current(path), context.questionIsStoppedTurn,
                  context.questionOccurrence == question.context.questionOccurrence else { return nil }
            var question = question
            question.context = context
            return question
        }
        for (path, question) in questions {
            let refreshed = refreshed(question, for: path)
            if refreshed?.context != question.context { questions[path] = refreshed }
            // Cleared first, so this does not count as the person closing the question.
            if refreshed == nil, !isInUse(path, after: question) { controllers[path]?.close() }
        }
        for index in hiddenPreviews.indices {
            guard let question = hiddenPreviews[index].question else { continue }
            hiddenPreviews[index].question = refreshed(question, for: hiddenPreviews[index].entry.worktreePath)
        }
    }

    /// Closing hands the keyboard to the terminal, so a reply being typed keeps the window
    /// open. So does a document other than the question's own.
    private func isInUse(_ path: String, after question: PreviewQuestion) -> Bool {
        if question.store.hasUnsentReply(to: question.context) { return true }
        let shown = selectedEntry(for: path)?.id
        return shown != question.placeholderID && shown != question.context.questionPreviewID
    }

    /// A collection as a history entry, downloaded unless the history already has this revision.
    func entry(for collection: WorktreePreviewCollection, worktreePath: String, pane: PaneSlotID, initialIndex: Int,
               request: (RemoteOpenRequest) async throws -> RemoteOpenResponse) async throws -> FilePreviewHistory.Entry {
        let held = history.entries.first {
            $0.id == collection.id && $0.worktreePath == worktreePath && $0.preview.contentRevision >= collection.contentRevision
        }
        let entry: FilePreviewHistory.Entry
        if let held { entry = held } else {
            let files = try await FilePreviewCollectionLoader.load(collection, request: request)
            try Task.checkCancellation()
            entry = history.record(files: files, pane: pane, worktreePath: worktreePath, id: collection.id,
                                   createdAt: collection.createdAt, contentRevision: collection.contentRevision)
        }
        var preview = entry.preview
        preview.initialIndex = initialIndex
        return .init(preview: preview, pane: entry.pane, worktreePath: worktreePath)
    }

    /// Changes an open window's document without moving the window.
    func select(_ entry: FilePreviewHistory.Entry) {
        inline.dismiss(previewID: entry.id)
        controllers[entry.worktreePath]?.model.entry = entry
    }

    init(history: FilePreviewHistory, inline: ImagePreviewStore,
         windowAnimationBehavior: NSWindow.AnimationBehavior = .default) {
        self.history = history
        self.inline = inline
        self.windowAnimationBehavior = windowAnimationBehavior
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, !self.controllers.isEmpty {
                self.recordMouseDown(in: event.window, appIsActive: NSApp.isActive)
            }
            return event
        }
    }

    isolated deinit {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    }

    func updateTheme(_ theme: GhosttyTheme) {
        guard theme != self.theme else { return }
        self.theme = theme
        for controller in controllers.values { controller.applyTheme(theme) }
    }

    var worktreePaths: [String] {
        Set(history.entries.map(\.worktreePath) + Array(controllers.keys) + hiddenPreviews.map { $0.entry.worktreePath }).sorted()
    }

    func raise(worktreePath: String) {
        if let window = window(for: worktreePath) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let entry = hiddenEntry(for: worktreePath) ?? history.entries(for: worktreePath).first {
            show(entry)
        }
    }

    func window(for worktreePath: String) -> NSWindow? { controllers[worktreePath]?.window }
    func selectedEntry(for worktreePath: String) -> FilePreviewHistory.Entry? {
        controllers[worktreePath]?.model.entry
    }
    /// Test seam for the history picker and return-to-terminal action.
    func model(for worktreePath: String) -> FilePreviewWindowModel? { controllers[worktreePath]?.model }

    func show(_ entry: FilePreviewHistory.Entry, activate: Bool = true,
              inlinePane: PaneSlotID? = nil, resolveInlineWorktree: ((PaneSlotID) -> String?)? = nil,
              catalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? = nil) {
        objectWillChange.send()
        // Reopening a hidden or closed window must keep its remote backend.
        // Do not retain callbacks after their worktree has lost all history.
        let retainedPaths = Set(worktreePaths + [entry.worktreePath])
        catalogRequests = catalogRequests.filter { retainedPaths.contains($0.key) }
        if let catalogRequest { catalogRequests[entry.worktreePath] = catalogRequest }
        if questions[entry.worktreePath] == nil,
           let hidden = hiddenPreviews.first(where: { $0.entry.worktreePath == entry.worktreePath && $0.entry.id == entry.id }) {
            questions[entry.worktreePath] = hidden.question
        }
        hiddenPreviews.removeAll { $0.entry.worktreePath == entry.worktreePath }
        inline.dismiss(previewID: entry.id)
        let controller: FilePreviewWindowController
        if let existing = controllers[entry.worktreePath] {
            controller = existing
            controller.model.entry = entry
        } else {
            controller = FilePreviewWindowController(entry: entry, history: history, windows: self)
            controllers[entry.worktreePath] = controller
            let path = entry.worktreePath
            controller.model.selectionWillChange = { [weak self] in self?.objectWillChange.send() }
            controller.onClose = { [weak self] in
                self?.objectWillChange.send()
                self?.controllers.removeValue(forKey: path)
                self?.questions.removeValue(forKey: path)?.onClose()
            }
        }
        controller.model.catalogRequest = catalogRequests[entry.worktreePath]
        controller.model.configureInline(pane: inlinePane, resolveWorktree: resolveInlineWorktree) { [weak self] selected, target, path in
            self?.showInline(selected, pane: target, worktreePath: path)
        }
        if activate { controller.window?.makeKeyAndOrderFront(nil) }
        else { controller.window?.orderFront(nil) }
    }

    func showInline(_ entry: FilePreviewHistory.Entry, pane: PaneSlotID? = nil, worktreePath: String? = nil) {
        objectWillChange.send()
        hiddenPreviews.removeAll { $0.entry.worktreePath == entry.worktreePath }
        controllers[entry.worktreePath]?.close()
        let target = pane ?? entry.pane
        let path = worktreePath ?? entry.worktreePath
        inline.dismiss(previewID: entry.id)
        inline.present(entry.preview, for: target, worktreePath: path)
        inlineTarget = InlineTarget(worktreePath: path, pane: target)
    }

    /// Updates every place holding this preview without changing what is selected
    /// or where it is shown.
    func applyRevision(previewID: UUID, worktreePath: String, files: [FilePreviewFile], contentRevision: Int) {
        objectWillChange.send()
        history.applyRevision(of: previewID, worktreePath: worktreePath, files: files, contentRevision: contentRevision)
        inline.applyRevision(of: previewID, files: files, contentRevision: contentRevision)
        hiddenPreviews = hiddenPreviews.map { hidden in
            guard hidden.entry.id == previewID, hidden.entry.worktreePath == worktreePath else { return hidden }
            return HiddenPreview(entry: hidden.entry.revised(files: files, contentRevision: contentRevision), pane: hidden.pane,
                                 question: hidden.question)
        }
        if let model = controllers[worktreePath]?.model, model.entry.id == previewID {
            model.applyRevision(files: files, contentRevision: contentRevision)
        }
    }

    /// Catches up displayed previews with revisions made by another host. Polling
    /// callers can repeat this freely: one download runs per preview at a time.
    func syncCatalog(_ catalog: [WorktreePreviewCollection], worktreePath: String,
                     request: @escaping (RemoteOpenRequest) async throws -> RemoteOpenResponse) {
        for collection in catalog where !syncing.contains(collection.id) {
            // Only forward: a local revision can overtake a listing or a download.
            guard let displayed = displayedPreview(of: collection.id, worktreePath: worktreePath),
                  displayed.contentRevision < collection.contentRevision else { continue }
            syncing.insert(collection.id)
            let sources = displayed.files.map(\.sourceURL)
            Task { [weak self] in
                defer { self?.syncing.remove(collection.id) }
                // A failed download keeps the current content; the next poll retries.
                guard let files = try? await FilePreviewCollectionLoader.load(collection, sourceURLs: sources, request: request),
                      let self, let current = self.displayedPreview(of: collection.id, worktreePath: worktreePath),
                      current.contentRevision < collection.contentRevision else { return }
                self.applyRevision(previewID: collection.id, worktreePath: worktreePath, files: files,
                                   contentRevision: collection.contentRevision)
            }
        }
    }

    private func displayedPreview(of id: UUID, worktreePath: String) -> ImagePreviewStore.Preview? {
        let open = controllers[worktreePath]?.model.entry
        if open?.id == id { return open?.preview }
        if let hidden = hiddenPreviews.first(where: { $0.entry.id == id && $0.entry.worktreePath == worktreePath }) {
            return hidden.entry.preview
        }
        return inline.previews.values.first { $0.id == id }
    }

    func closeAll() {
        for controller in Array(controllers.values) { controller.close() }
    }
}

@MainActor
final class FilePreviewWindowModel: ObservableObject {
    @Published var entry: FilePreviewHistory.Entry {
        willSet { selectionRevision &+= 1; selectionWillChange() }
    }
    private var selectionRevision: UInt64 = 0
    var catalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?
    var selectionWillChange: () -> Void = {}
    private var inlinePane: PaneSlotID?
    private var resolveInlineWorktree: ((PaneSlotID) -> String?)?
    private var onShowInline: (FilePreviewHistory.Entry, PaneSlotID, String) -> Void = { _, _, _ in }
    private var targetPane: PaneSlotID { inlinePane ?? entry.pane }
    private var targetWorktreePath: String? {
        if let resolveInlineWorktree { return resolveInlineWorktree(targetPane) }
        return entry.worktreePath
    }
    var canShowInline: Bool { targetWorktreePath != nil }
    init(entry: FilePreviewHistory.Entry) { self.entry = entry }

    /// New content for the selected preview is not a new selection, so it must not
    /// invalidate a library download the user has in flight.
    func applyRevision(files: [FilePreviewFile], contentRevision: Int) {
        let revision = selectionRevision
        entry = entry.revised(files: files, contentRevision: contentRevision)
        selectionRevision = revision
    }

    func configureInline(pane: PaneSlotID?, resolveWorktree: ((PaneSlotID) -> String?)?,
                         onShow: @escaping (FilePreviewHistory.Entry, PaneSlotID, String) -> Void) {
        objectWillChange.send()
        inlinePane = pane
        resolveInlineWorktree = resolveWorktree
        onShowInline = onShow
    }

    func open(_ collection: WorktreePreviewCollection, history: FilePreviewHistory,
              isCurrent: () -> Bool = { true }, request: (RemoteOpenRequest) async throws -> RemoteOpenResponse) async throws {
        let revision = selectionRevision
        let files = try await FilePreviewCollectionLoader.load(collection, request: request)
        try Task.checkCancellation()
        // A newer agent delivery or user selection wins over this download.
        guard selectionRevision == revision, isCurrent() else { return }
        entry = history.record(files: files, pane: entry.pane, worktreePath: entry.worktreePath,
            id: collection.id, createdAt: collection.createdAt, contentRevision: collection.contentRevision)
    }

    func showInline() {
        guard let path = targetWorktreePath else { return }
        onShowInline(entry, targetPane, path)
    }
}

@MainActor
private final class FilePreviewWindowController: NSWindowController, NSWindowDelegate {
    let model: FilePreviewWindowModel
    var onClose: () -> Void = {}

    init(entry: FilePreviewHistory.Entry, history: FilePreviewHistory, windows: FilePreviewWindows) {
        model = FilePreviewWindowModel(entry: entry)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.animationBehavior = windows.windowAnimationBehavior
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        WindowRestorationPolicy.disableRestoration(on: window)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.title = "\(URL(fileURLWithPath: entry.worktreePath).lastPathComponent) Previews"
        window.minSize = NSSize(width: 480, height: 320)
        window.center()
        window.setFrameAutosaveName("FilePreview-" + entry.worktreePath)
        super.init(window: window)
        window.delegate = self
        let host = NSHostingView(rootView: FilePreviewWindowContent(model: model, history: history, windows: windows,
            onClose: { [weak self] in self?.close() }).ignoresSafeArea())
        // Keep AppKit's titlebar safe area in the host's sizing calculations.
        // The root ignores it for drawing; disabling it here makes animated
        // window sizing repeatedly add the titlebar height on macOS 27.
        window.contentView = host
        applyTheme(windows.theme)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ theme: GhosttyTheme) {
        window?.backgroundColor = theme.backgroundNSColor
        window?.appearance = theme.nsAppearance
    }

    func windowWillClose(_ notification: Notification) {
        // Removing the hosted view invokes the representable's idempotent Quick Look teardown.
        window?.contentView = nil
        onClose()
    }
}

private struct FilePreviewWindowContent: View {
    @ObservedObject var model: FilePreviewWindowModel
    @ObservedObject var history: FilePreviewHistory
    @ObservedObject var windows: FilePreviewWindows
    let onClose: () -> Void
    @State private var catalog: [WorktreePreviewCollection] = []
    private struct Download: Identifiable {
        let id = UUID()
        let collection: WorktreePreviewCollection
    }
    @State private var pendingDownload: Download?
    @State private var error: String?

    private var navigation: FilePreviewNavigation {
        FilePreviewNavigation(worktreePath: model.entry.worktreePath, worktreePaths: windows.worktreePaths,
            entries: history.entries(for: model.entry.worktreePath, including: [model.entry]), catalog: catalog,
            canShowInTerminal: model.canShowInline,
            canGoToWorktree: windows.reachableWorktrees.contains(model.entry.worktreePath),
            onSelectEntry: { pendingDownload = nil; model.entry = $0 }, onOpenCollection: { pendingDownload = Download(collection: $0) },
            onSelectWorktree: { windows.raise(worktreePath: $0) }, onShowInTerminal: { model.showInline() },
            onGoToWorktree: { windows.goToWorktree(model.entry.worktreePath) })
    }

    @State private var questionHeight: CGFloat = 0

    /// The tray keeps one place in this tree, because rebuilding it reloads the document.
    private var document: some View {
        GeometryReader { proxy in
            let question = windows.question(for: model.entry.worktreePath)
            let insets = question == nil ? .init() : PreviewQuestionLayout.insets(in: proxy.size, contentHeight: questionHeight)
            FilePreviewTray(preview: model.entry.preview, onDismiss: onClose, onInteraction: { _ in }, isWindowed: true,
                            theme: windows.theme, navigation: navigation, documentInsets: insets)
                .overlay(alignment: .bottomTrailing) {
                    if let question { questionPanel(question, insets: insets, in: proxy.size) }
                }
        }
    }

    private func questionPanel(_ question: PreviewQuestion, insets: NativeFilePreviewTray.DocumentInsets, in size: CGSize) -> some View {
        let beside = insets.trailing > 0
        return WorktreeQuestionPanel(context: question.context, missingFiles: question.missingFiles) { questionHeight = $0 }
            .agentLinks { [path = model.entry.worktreePath] url in windows.openAgentLink(url, path: path, session: question.context.questionPaneID) }
            .id(question.context.questionOccurrence)
            .environment(\.worktreeContextActions, question.actions)
            .environment(question.store)
            .frame(width: beside ? insets.trailing : size.width,
                   height: beside ? max(0, size.height - NativeFilePreviewTray.windowHeaderHeight) : insets.bottom)
            .foregroundStyle(windows.theme.foreground)
            .background(windows.theme.core.contextBackground)
            .overlay(alignment: beside ? .leading : .top) {
                windows.theme.core.contextSeparator.frame(width: beside ? 1 : nil, height: beside ? nil : 1)
            }
    }

    var body: some View {
        document
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { CloseWindowShortcut() }
            .task(id: model.entry.worktreePath) {
                // The toolbar's preview button for this worktree shares this poll.
                await windows.offerPolls.watch(model.entry.worktreePath) { try ResourceOfferPolls.offers(in: await request(.list)) }
            }
            .onChange(of: windows.offerPolls.snapshot(for: model.entry.worktreePath), initial: true) { _, snapshot in
                guard let snapshot else { return }
                catalog = RemoteOpenOffer.previewCollections(in: snapshot.offers)
                windows.syncCatalog(catalog, worktreePath: model.entry.worktreePath) { try await self.request($0) }
            }
            .task(id: pendingDownload?.id) { [download = pendingDownload] in
                guard let download else { return }
                defer {
                    if !Task.isCancelled, pendingDownload?.id == download.id { pendingDownload = nil }
                }
                do {
                    try await model.open(download.collection, history: history,
                        isCurrent: { pendingDownload?.id == download.id }, request: request)
                } catch is CancellationError {} catch {
                    if !Task.isCancelled, pendingDownload?.id == download.id { self.error = error.localizedDescription }
                }
            }
            .onChange(of: model.entry.id) { _, _ in pendingDownload = nil }
            .alert("Could not open preview", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
    }

    private func request(_ request: RemoteOpenRequest) async throws -> RemoteOpenResponse {
        try await (model.catalogRequest ?? RemoteOpenStore.previewRequest(worktree: model.entry.worktreePath))(request)
    }
}
