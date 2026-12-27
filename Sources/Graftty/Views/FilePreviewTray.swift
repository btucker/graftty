import AppKit
import Combine
import QuickLookUI
import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyKit

struct FilePreviewTray: NSViewRepresentable {
    let preview: ImagePreviewStore.Preview
    let onDismiss: () -> Void
    let onInteraction: (ImagePreviewInteraction) -> Void
    var isWindowed = false
    var onPopOut: (() -> Void)? = nil
    var theme: GhosttyTheme = .fallback
    var navigation: FilePreviewNavigation? = nil
    var documentInsets = NativeFilePreviewTray.DocumentInsets()
    func makeNSView(context: Context) -> NativeFilePreviewTray {
        let view = NativeFilePreviewTray(preview: preview, onDismiss: onDismiss, onInteraction: onInteraction,
                                         isWindowed: isWindowed, onPopOut: onPopOut, theme: theme, navigation: navigation)
        view.documentInsets = documentInsets
        return view
    }
    static func dismantleNSView(_ view: NativeFilePreviewTray, coordinator: ()) {
        view.tearDown()
    }
    func updateNSView(_ view: NativeFilePreviewTray, context: Context) {
        view.onDismiss = onDismiss
        view.onInteraction = onInteraction
        view.onPopOut = onPopOut
        view.documentInsets = documentInsets
        view.configure(theme: theme, navigation: navigation, preview: preview)
    }
}

/// The tray owns collection navigation and placement for both document views.
@MainActor
final class NativeFilePreviewTray: NSView {
    static let windowHeaderHeight: CGFloat = 40
    /// Room beside or below the document for a question. The header keeps the full width.
    struct DocumentInsets: Equatable {
        var trailing: CGFloat = 0
        var bottom: CGFloat = 0
    }
    var documentInsets = DocumentInsets() {
        didSet { if documentInsets != oldValue { needsLayout = true } }
    }
    let quickLook: QLPreviewView
    private var textPreview: SelectableFilePreview?
    /// Tests replace this because a covered test window draws no frames.
    var drawsFrame: @MainActor (SelectableFilePreview) async -> Bool? = { await $0.drawsFrame() }
    private enum DrawCheck {
        /// The document is loading, has no room, is in a covered window, or failed in every replacement.
        case waiting
        case checking(Task<Void, Never>)
        case settled
    }
    private var drawCheck = DrawCheck.settled {
        didSet { if case let .checking(task) = oldValue { task.cancel() } }
    }
    private var replacements = 0
    private var loadedURL: URL?
    private var visibilityObservation: AnyCancellable?
    let picker = NSPopUpButton()
    let worktreePicker = NSPopUpButton()
    let filenameLabel = PreviewDragLabel(labelWithString: "")
    let worktreeLabel = PreviewDragLabel(labelWithString: "")
    let separatorLabel = PreviewDragLabel(labelWithString: "/")
    let countLabel = PreviewDragLabel(labelWithString: "")
    let showInTerminal = FilePreviewButton(title: "Show in Terminal", target: nil, action: nil)
    let goToWorktree = FilePreviewButton(title: "", target: nil, action: nil)
    private var navigation: FilePreviewNavigation?
    private var theme: GhosttyTheme
    private var appearanceObservation: NSKeyValueObservation?
    let previous = FilePreviewButton(title: "", target: nil, action: nil)
    let next = FilePreviewButton(title: "", target: nil, action: nil)
    let browser = FilePreviewButton(title: "Open in Browser", target: nil, action: nil)
    let open = FilePreviewButton(title: "Open…", target: nil, action: nil)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let openFile: (URL) async throws -> Void
    private var isOpening = false
    private var isTornDown = false
    private var preferredPickerWidth: CGFloat = 0
    private(set) var openErrorMessage: String?
    let close = FilePreviewButton(title: "", target: nil, action: nil)
    let popOut = FilePreviewButton(title: "", target: nil, action: nil)
    var onPopOut: (() -> Void)? {
        didSet {
            let hidden = onPopOut == nil || isWindowed
            guard popOut.isHidden != hidden else { return }
            popOut.isHidden = hidden
            needsLayout = true
        }
    }
    private let isWindowed: Bool
    let header = ImagePreviewGestureHandle(kind: .move)
    let grip = ImagePreviewGestureHandle(kind: .resize)
    let bottom = ImagePreviewGestureHandle(kind: .resizeHeight)
    var onDismiss: () -> Void
    var onInteraction: (ImagePreviewInteraction) -> Void
    private var preview: ImagePreviewStore.Preview
    private(set) var selectedIndex = 0
    var previewURL: URL { preview.files[selectedIndex].url }
    private weak var priorResponder: NSResponder?

    init(preview: ImagePreviewStore.Preview, onDismiss: @escaping () -> Void,
         onInteraction: @escaping (ImagePreviewInteraction) -> Void,
         openFile: @escaping (URL) async throws -> Void = FilePreviewExternalOpen.open,
         isWindowed: Bool = false, onPopOut: (() -> Void)? = nil,
         theme: GhosttyTheme = .fallback, navigation: FilePreviewNavigation? = nil) {
        self.preview = preview
        selectedIndex = Self.initialIndex(of: preview)
        self.theme = theme
        self.navigation = navigation
        self.openFile = openFile
        self.onDismiss = onDismiss
        self.onInteraction = onInteraction
        self.isWindowed = isWindowed
        self.onPopOut = onPopOut
        quickLook = QLPreviewView(frame: .zero, style: .normal)
        // SwiftUI owns teardown. A window close must not independently close
        // Quick Look before dismantleNSView, since closing it twice aborts.
        quickLook.shouldCloseWithWindow = false
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = isWindowed ? 0 : 10
        layer?.masksToBounds = true
        quickLook.autostarts = false
        // Quick Look and standalone HTML follow the system appearance.
        // Rendered Markdown gets the Ghostty palette in its document CSS.
        quickLook.appearance = NSApp.effectiveAppearance
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.quickLook.appearance = NSApp.effectiveAppearance
                self.textPreview?.appearance = NSApp.effectiveAppearance
            }
        }
        visibilityObservation = NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification))
            .sink { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window else { return }
                    if let changed = notification.object as? NSWindow, changed !== window { return }
                    self.checkDrawing()
                }
            }
        picker.target = self
        picker.action = #selector(selectFile(_:))
        picker.setAccessibilityLabel("Preview files and history")
        for popup in [picker, worktreePicker] {
            popup.isBordered = false
            popup.font = .systemFont(ofSize: 12)
            (popup.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        }
        worktreePicker.target = self
        worktreePicker.action = #selector(selectWorktree)
        worktreePicker.setAccessibilityLabel("Preview worktree")
        for label in [filenameLabel, worktreeLabel, separatorLabel, countLabel] {
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingMiddle
        }
        countLabel.alignment = .center
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        showInTerminal.target = self
        showInTerminal.action = #selector(returnToTerminal)
        showInTerminal.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Show in Terminal")
        showInTerminal.imagePosition = .imageLeading
        showInTerminal.setAccessibilityLabel("Show in Terminal")
        showInTerminal.toolTip = "Show this preview in its terminal"
        showInTerminal.previewTray = self
        showInTerminal.isBordered = false
        for (button, symbol, label, action) in [
            (browser, "safari", "Open in Browser", #selector(openRenderedMarkdown)),
            (previous, "chevron.left", "Previous file", #selector(previousFile)),
            (next, "chevron.right", "Next file", #selector(nextFile)),
            (close, "xmark", "Close preview", #selector(closePreview)),
            (popOut, "arrow.up.right.square", "Open preview in window", #selector(popOutPreview)),
            (goToWorktree, "arrow.turn.up.left", "Go to worktree", #selector(goToPreviewWorktree))
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.setAccessibilityLabel(label)
            button.toolTip = label
            button.isBordered = false
            button.target = self
            button.action = action
            button.previewTray = self
        }
        open.target = self
        open.action = #selector(openSelectedFile)
        open.isBordered = false
        open.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
        open.imagePosition = .imageLeading
        open.previewTray = self
        open.setAccessibilityLabel("Open original file")
        open.toolTip = "Open the selected original file in its default app"
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.drawsBackground = true
        errorLabel.backgroundColor = .windowBackgroundColor
        errorLabel.isHidden = true
        for view in [quickLook, header, bottom, grip, errorLabel] { addSubview(view) }
        for view in [previous, next, picker, open, browser, close, popOut, goToWorktree, worktreePicker, filenameLabel, worktreeLabel, separatorLabel, countLabel, showInTerminal] { header.addSubview(view) }
        popOut.isHidden = onPopOut == nil || isWindowed
        close.isHidden = isWindowed
        bottom.isHidden = isWindowed
        grip.isHidden = isWindowed
        header.movesWindow = isWindowed
        for handle in [header, bottom, grip] {
            handle.onInteraction = { [weak self] interaction in
                guard let self else { return }
                if case .began = interaction { self.claimFocus() }
                self.onInteraction(interaction)
            }
        }
        grip.setAccessibilityLabel("Resize preview")
        bottom.setAccessibilityLabel("Resize preview height")
        applyTheme()
        loadSelection()
        rebuildMenus()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        appearanceObservation = nil
        visibilityObservation = nil
        drawCheck = .settled
        textPreview?.removeFromSuperview()
        textPreview = nil
        // Keep the snapshot owners alive until Quick Look releases its item.
        withExtendedLifetime(preview) { quickLook.close() }
    }

    func update(_ preview: ImagePreviewStore.Preview) {
        configure(theme: theme, navigation: navigation, preview: preview)
    }

    private static func initialIndex(of preview: ImagePreviewStore.Preview) -> Int {
        preview.files.indices.contains(preview.initialIndex) ? preview.initialIndex : 0
    }

    private func replacePreview(_ preview: ImagePreviewStore.Preview) -> Bool {
        let isRevision = preview.id == self.preview.id
        guard !isRevision || !preview.files.elementsEqual(self.preview.files, by: { $0 === $1 }) else { return false }
        // Quick Look may still be reading the old snapshot until it gets the new item.
        withExtendedLifetime(self.preview) {
            self.preview = preview
            let keepsSelection = isRevision && preview.files.indices.contains(selectedIndex)
            if !keepsSelection {
                selectedIndex = Self.initialIndex(of: preview)
                showOpenError(nil)
            }
            loadSelection(isRevision: keepsSelection)
        }
        return true
    }

    func configure(theme: GhosttyTheme, navigation: FilePreviewNavigation?, preview: ImagePreviewStore.Preview? = nil) {
        guard !isTornDown else { return }
        let needsMenus = !Self.sameMenuInputs(self.navigation, navigation)
        if self.navigation?.canShowInTerminal != navigation?.canShowInTerminal {
            showInTerminal.isEnabled = navigation?.canShowInTerminal == true
        }
        if self.navigation?.canGoToWorktree != navigation?.canGoToWorktree {
            goToWorktree.isEnabled = navigation?.canGoToWorktree == true
        }
        self.navigation = navigation // Callbacks may have changed even when all items match.
        let themeChanged = self.theme != theme
        if themeChanged {
            self.theme = theme
            applyTheme()
        }
        let selectionChanged = preview.map(replacePreview) ?? false
        if needsMenus || selectionChanged { rebuildMenus() }
        else if themeChanged { tintMenuTitles() }
        if themeChanged && !selectionChanged && SelectableFilePreview.rendersMarkdown(previewURL) {
            loadDocument()
        }
    }

    private static func sameMenuInputs(_ lhs: FilePreviewNavigation?, _ rhs: FilePreviewNavigation?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.worktreePath == rhs.worktreePath && lhs.worktreePaths == rhs.worktreePaths
            && lhs.catalog == rhs.catalog
            && lhs.entries.elementsEqual(rhs.entries) { a, b in
                a.id == b.id && a.pane == b.pane && a.worktreePath == b.worktreePath && a.createdAt == b.createdAt
                    && a.preview.contentRevision == b.preview.contentRevision
                    && a.preview.files.elementsEqual(b.preview.files, by: { $0 === $1 })
            }
    }

    private func applyTheme() {
        appearance = theme.nsAppearance
        layer?.backgroundColor = theme.backgroundNSColor.cgColor
        let foreground = NSColor(theme.foreground)
        let secondary = foreground.withAlphaComponent(theme.isDark ? 0.65 : 0.9)
        for handle in [header, bottom, grip] {
            handle.backgroundColor = NSColor(theme.core.contextBackground)
            handle.foregroundColor = secondary
            handle.separatorColor = NSColor(theme.core.contextSeparator)
            handle.needsDisplay = true
        }
        for label in [filenameLabel, worktreeLabel, separatorLabel, countLabel] {
            label.textColor = label === filenameLabel ? foreground : secondary
        }
        for button in [previous, next, open, browser, close, popOut, showInTerminal, goToWorktree] {
            button.contentTintColor = foreground
            button.font = .systemFont(ofSize: 12)
        }
        for popup in [picker, worktreePicker] { popup.contentTintColor = foreground }
        errorLabel.backgroundColor = NSColor(theme.core.contextBackground)
        errorLabel.textColor = foreground
    }

    private func loadSelection(isRevision: Bool = false) {
        previous.isEnabled = selectedIndex > 0
        next.isEnabled = selectedIndex + 1 < preview.files.count
        if isRevision, case .checking = drawCheck {
            // A file can change faster than a check answers. The check loads the latest revision when it ends.
        } else {
            replacements = 0
            loadDocument()
        }
        let file = preview.files[selectedIndex]
        browser.isHidden = !SelectableFilePreview.rendersMarkdown(file.url)
        if let app = NSWorkspace.shared.urlForApplication(toOpen: file.url) {
            let name = FileManager.default.displayName(atPath: app.path)
            open.title = "Open in " + (name as NSString).deletingPathExtension
        } else { open.title = "Open" }
    }

    private func loadDocument() {
        let url = previewURL
        loadedURL = url
        if openErrorMessage == nil { errorLabel.isHidden = true }
        drawCheck = .settled
        if let view = SelectableFilePreview.displaying(url, markdownTheme: theme.core, reusing: textPreview) {
            view.openLink = { [path = navigation?.worktreePath] target in
                if AgentLink.handles(target) {
                    FilePreviewWindows.shared.openAgentLink(target, path: path)
                } else { try await PreviewBrowserHandoff.openBrowser(target) }
            }
            view.onLinkOpened = { [weak self] success in
                guard let self, self.previewURL == url else { return }
                self.showOpenError(success ? nil : "Could not open link.")
            }
            drawCheck = .waiting
            view.onLoaded = { [weak self] in self?.checkDrawing() }
            if textPreview == nil {
                textPreview = view
                quickLook.previewItem = nil
                quickLook.isHidden = true
                view.appearance = NSApp.effectiveAppearance
                addSubview(view, positioned: .above, relativeTo: quickLook)
                needsLayout = true
            }
        } else {
            textPreview?.removeFromSuperview()
            textPreview = nil
            let richTextFailed = SelectableFilePreview.rendersRichText(url)
            quickLook.isHidden = richTextFailed
            quickLook.previewItem = richTextFailed ? nil : url as NSURL
            if richTextFailed { showPreviewError() }
        }
    }

    private func showPreviewError() {
        errorLabel.stringValue = "This document could not be previewed."
        errorLabel.isHidden = false
    }

    private func checkDrawing() {
        guard case .waiting = drawCheck, let view = textPreview, !view.isLoading else { return }
        drawCheck = .checking(Task { [weak self, drawsFrame] in
            let drew = await drawsFrame(view)
            guard let self, !Task.isCancelled else { return }
            switch drew {
            case nil: self.drawCheck = .waiting
            case true?:
                self.drawCheck = .settled
                self.showOpenError(self.openErrorMessage)
            case false?: self.replaceUndrawnPreview(view)
            }
            if self.loadedURL != self.previewURL { self.loadDocument() }
        })
    }

    /// Only a new web view gets a new web process. Loading again in the same view would stay hidden.
    private func replaceUndrawnPreview(_ view: SelectableFilePreview) {
        guard replacements < 2 else {
            // The document may still draw later, so check again when its visibility changes.
            drawCheck = .waiting
            showPreviewError()
            return
        }
        replacements += 1
        let hadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: view) == true
        view.removeFromSuperview()
        textPreview = nil
        loadDocument()
        textPreview?.pageZoom = view.pageZoom
        if hadFocus { window?.makeFirstResponder(textPreview) }
    }

    private func rebuildMenus() {
        picker.removeAllItems()
        let history = navigation?.choices ?? []
        let older = history.first.map { $0.id != preview.id } ?? false
        let name = preview.files[selectedIndex].url.lastPathComponent
        let title = older ? WorktreePreviewCollection.menuTitle(name, createdAt: preview.createdAt) : name
        filenameLabel.stringValue = title
        filenameLabel.toolTip = title
        for (index, file) in preview.files.enumerated() {
            // addItem(withTitle:) coalesces identical titles. A collection can
            // contain distinct files with the same basename.
            let item = NSMenuItem(title: index == selectedIndex ? title : file.url.lastPathComponent,
                                  action: #selector(selectFile(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            picker.menu?.addItem(item)
        }
        picker.selectItem(at: selectedIndex)
        let choices = history.filter { $0.id != preview.id }
        if !choices.isEmpty {
            picker.menu?.addItem(.separator())
            let heading = NSMenuItem(title: "Preview history", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            picker.menu?.addItem(heading)
            for choice in choices {
                let item = NSMenuItem(title: choice.title, action: #selector(selectHistory(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = choice
                picker.menu?.addItem(item)
            }
        }
        picker.isHidden = preview.files.count == 1 && choices.isEmpty
        filenameLabel.isHidden = !picker.isHidden
        previous.isHidden = preview.files.count == 1
        next.isHidden = previous.isHidden
        countLabel.isHidden = previous.isHidden
        countLabel.stringValue = "\(selectedIndex + 1) of \(preview.files.count)"
        worktreePicker.removeAllItems()
        if let navigation {
            worktreeLabel.stringValue = (navigation.worktreePath as NSString).lastPathComponent
            worktreeLabel.toolTip = navigation.worktreePath
            let names = navigation.worktreePaths.map { ($0 as NSString).lastPathComponent }
            var counts: [String: Int] = [:]
            for name in names { counts[name, default: 0] += 1 }
            for (path, name) in zip(navigation.worktreePaths, names) {
                worktreePicker.addItem(withTitle: counts[name] == 1 ? name : path)
                worktreePicker.lastItem?.representedObject = path
                worktreePicker.lastItem?.toolTip = path
            }
            if let index = navigation.worktreePaths.firstIndex(of: navigation.worktreePath) { worktreePicker.selectItem(at: index) }
        }
        tintMenuTitles()
        // AppKit sizes the attributed title from the selected item only. Keep
        // its native arrow/padding, but allow every menu title to contribute.
        let textAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        let widestTitle = picker.itemArray.map { ($0.title as NSString).size(withAttributes: textAttributes).width }.max() ?? 0
        let chromeWidth = max(0, picker.intrinsicContentSize.width - picker.attributedTitle.size().width)
        preferredPickerWidth = ceil(widestTitle + chromeWidth)
        showInTerminal.isHidden = !isWindowed || navigation == nil
        showInTerminal.isEnabled = navigation?.canShowInTerminal == true
        goToWorktree.isHidden = showInTerminal.isHidden
        goToWorktree.isEnabled = navigation?.canGoToWorktree == true
        needsLayout = true
    }

    private func tintMenuTitles() {
        picker.attributedTitle = NSAttributedString(string: filenameLabel.stringValue, attributes: [
            .foregroundColor: NSColor(theme.foreground), .font: NSFont.systemFont(ofSize: 12)
        ])
        if let title = worktreePicker.titleOfSelectedItem {
            worktreePicker.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor(theme.foreground).withAlphaComponent(theme.isDark ? 0.65 : 0.9),
                .font: NSFont.systemFont(ofSize: 12)
            ])
        }
    }

    @objc private func selectHistory(_ item: NSMenuItem) {
        guard !isTornDown, let choice = item.representedObject as? FilePreviewNavigation.Choice else { return }
        claimFocus()
        switch choice {
        case .session(let entry): navigation?.onSelectEntry(entry)
        case .stored(let collection): navigation?.onOpenCollection(collection)
        }
    }
    @objc private func selectWorktree() {
        guard let path = worktreePicker.selectedItem?.representedObject as? String else { return }
        // This menu raises another window; it does not retarget this window.
        if let navigation, let current = navigation.worktreePaths.firstIndex(of: navigation.worktreePath) {
            worktreePicker.selectItem(at: current)
        }
        navigation?.onSelectWorktree(path)
    }
    @objc private func goToPreviewWorktree() { navigation?.onGoToWorktree() }
    @objc private func returnToTerminal() { navigation?.onShowInTerminal() }
    @objc private func openSelectedFile() { Task { await openInDefaultApp() } }
    @objc private func openRenderedMarkdown() { Task { await openInDefaultApp(renderMarkdown: true) } }
    func openInDefaultApp(renderMarkdown: Bool = false) async {
        guard !isTornDown, !isOpening else { return }
        isOpening = true
        open.isEnabled = false
        browser.isEnabled = false
        let id = preview.id
        let file = preview.files[selectedIndex]
        showOpenError(nil)
        defer {
            isOpening = false
            open.isEnabled = true
            browser.isEnabled = true
        }
        do {
            let target = file.url
            if renderMarkdown {
                guard SelectableFilePreview.rendersMarkdown(target) else { return }
                try await PreviewBrowserHandoff.open(target, theme: theme.core)
                return
            }
            guard !file.executableSource, !EditorOpenRouter.requiresReveal(target, downloaded: file.sourceURL == nil) else {
                throw FilePreviewExternalOpen.Failure.restricted
            }
            try await openFile(target)
        }
        catch {
            guard !isTornDown, id == preview.id, preview.files[selectedIndex].url == file.url else { return }
            showOpenError("Could not open file: " + error.localizedDescription)
        }
    }

    private func showOpenError(_ message: String?) {
        openErrorMessage = message
        errorLabel.stringValue = message ?? ""
        errorLabel.setAccessibilityLabel(errorLabel.stringValue)
        errorLabel.isHidden = message == nil
    }
    @objc func previousFile() { select(selectedIndex - 1) }
    @objc func nextFile() { select(selectedIndex + 1) }
    @objc private func popOutPreview() { if !isTornDown { onPopOut?() } }
    @objc private func selectFile(_ sender: Any?) {
        guard let item = (sender as? NSMenuItem) ?? picker.selectedItem else { return }
        if item.representedObject is FilePreviewNavigation.Choice { selectHistory(item) }
        else { select(item.tag) }
    }
    private func select(_ index: Int) {
        guard !isTornDown, preview.files.indices.contains(index) else { return }
        claimFocus()
        selectedIndex = index
        showOpenError(nil)
        loadSelection()
        rebuildMenus()
    }
    override func layout() {
        super.layout()
        let width = bounds.width
        let narrow = width < 300
        let twoRows = narrow && preview.files.count > 1
        let headerHeight = min(twoRows ? 64.0 : (isWindowed ? Self.windowHeaderHeight : 36.0), bounds.height)
        header.frame = NSRect(x: 0, y: bounds.height - headerHeight, width: width, height: headerHeight)
        let y = max(0, headerHeight - 30)
        var right = width - 6
        func place(_ control: NSView, width: CGFloat, y: CGFloat) {
            control.frame = NSRect(x: max(0, right - width), y: y, width: width, height: 24)
            right = max(0, right - width - 4)
        }
        for button in [close, popOut] where !button.isHidden { place(button, width: 24, y: y) }
        if !browser.isHidden {
            browser.imagePosition = width < 900 ? .imageOnly : .imageLeading
            place(browser, width: width < 900 ? 24 : ceil(browser.intrinsicContentSize.width) + 4, y: y)
        }
        let iconsOnly = width < 720
        for button in [open, showInTerminal] {
            button.imagePosition = iconsOnly ? .imageOnly : .imageLeading
            if !button.isHidden { place(button, width: iconsOnly ? 24 : ceil(button.intrinsicContentSize.width) + 4, y: y) }
        }
        var left: CGFloat = isWindowed ? 80 : 8
        let showWorktree = navigation != nil && (isWindowed || width >= 600)
        worktreePicker.isHidden = !showWorktree || (navigation?.worktreePaths.count ?? 0) < 2
        worktreeLabel.isHidden = !showWorktree || !worktreePicker.isHidden
        separatorLabel.isHidden = !showWorktree
        if !goToWorktree.isHidden {
            goToWorktree.frame = NSRect(x: left, y: y, width: 24, height: 24)
            left += 28
        }
        if showWorktree {
            let control: NSView = worktreePicker.isHidden ? worktreeLabel : worktreePicker
            let desired = worktreePicker.isHidden ? worktreeLabel.intrinsicContentSize.width : worktreePicker.intrinsicContentSize.width
            let worktreeWidth = min(150, min(width * 0.2, desired + 4))
            control.frame = NSRect(x: left, y: y, width: worktreeWidth, height: 24)
            left += worktreeWidth + 4
            separatorLabel.frame = NSRect(x: left, y: y, width: 10, height: 24)
            left += 14
        }
        let fileRight = right
        if !previous.isHidden {
            if twoRows { right = width - 6 }
            place(next, width: 20, y: twoRows ? 4 : y)
            place(countLabel, width: ceil(countLabel.intrinsicContentSize.width) + 8, y: twoRows ? 4 : y)
            place(previous, width: 20, y: twoRows ? 4 : y)
        }
        let fileWidth = max(0, (twoRows ? fileRight : right) - left)
        // Leave unused header width with the drag handle instead of the menu.
        let pickerWidth = min(fileWidth, min(360, preferredPickerWidth))
        picker.frame = NSRect(x: left, y: y, width: pickerWidth, height: 24)
        filenameLabel.frame = NSRect(x: left, y: y, width: fileWidth, height: 24)
        for label in [filenameLabel, worktreeLabel, separatorLabel, countLabel] where !label.isHidden {
            label.frame.origin.y += 3
            label.frame.size.height = 18
        }
        let bottomInset = (isWindowed ? 0.0 : 10.0) + documentInsets.bottom
        let documentWidth = max(0, width - documentInsets.trailing)
        quickLook.frame = NSRect(x: 0, y: bottomInset, width: documentWidth, height: max(0, bounds.height - headerHeight - bottomInset))
        if let textPreview {
            // A document can load before its first layout, when it has no room to draw.
            let hadNoRoom = textPreview.frame.isEmpty
            textPreview.frame = quickLook.frame
            if hadNoRoom { checkDrawing() }
        }
        errorLabel.frame = NSRect(x: 8, y: documentInsets.bottom + 12, width: max(0, documentWidth - 40), height: 36)
        bottom.frame = NSRect(x: 0, y: 0, width: max(0, width - 24), height: 10)
        grip.frame = NSRect(x: max(0, width - 24), y: 0, width: 24, height: 24)
    }
    var ownsFocus: Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder === self || (responder as? NSView)?.isDescendant(of: self) == true
    }
    override var acceptsFirstResponder: Bool { true }
    func claimFocus() {
        if !ownsFocus { priorResponder = window?.firstResponder }
        window?.makeFirstResponder(self)
    }
    @objc func closePreview() {
        guard !isTornDown else { return }
        if ownsFocus { window?.makeFirstResponder(priorResponder) }
        onDismiss()
    }
    override func cancelOperation(_ sender: Any?) { if ownsFocus { closePreview() } }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit != nil, NSApp.currentEvent?.type == .leftMouseDown, !ownsFocus {
            priorResponder = window?.firstResponder
        }
        return hit
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let textPreview, isWindowed || ownsFocus, event.type == .keyDown {
            let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
            let key = event.charactersIgnoringModifiers
            if (flags == .command || flags == [.command, .shift]), key == "+" || key == "=" {
                textPreview.adjustZoom(increase: true)
                return true
            }
            if flags == .command, key == "-" {
                textPreview.adjustZoom(increase: false)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(self) } else { super.keyDown(with: event) }
    }
    // Neither change posts an occlusion notification when the window is already visible.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        checkDrawing()
    }
    override func viewDidUnhide() {
        super.viewDidUnhide()
        checkDrawing()
    }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil, ownsFocus { window?.makeFirstResponder(priorResponder) }
        super.viewWillMove(toSuperview: newSuperview)
    }
}

@MainActor
final class FilePreviewButton: NSButton {
    weak var previewTray: NativeFilePreviewTray?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        previewTray?.claimFocus()
        super.mouseDown(with: event)
    }
}

/// Plain single-choice labels leave the header available for dragging.
final class PreviewDragLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
