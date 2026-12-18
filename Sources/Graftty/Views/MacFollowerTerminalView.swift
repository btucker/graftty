import AppKit
import QuartzCore
import GhosttyKit
import GrafttyCommandUI
import GrafttyProtocol

private final class FollowerDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// AppKit derives bounds from the view transform, so at fractional zoom the
/// value read back after a bounds assignment can differ from the request.
final class FollowerScaledView: NSView {
    private var lastBounds: (requested: CGRect, actual: CGRect)?

    fileprivate func fit(frame: CGRect, nativeSize: CGSize) {
        setFrameIfChanged(frame)
        let requested = CGRect(origin: .zero, size: nativeSize)
        let current = bounds
        guard current != requested,
              requested != lastBounds?.requested || current != lastBounds?.actual else { return }
        bounds = requested
        lastBounds = (requested, bounds)
    }
}

/// Fits the authoritative native grid independently from the Mac pane's size.
final class MacFollowerTerminalView: NSView {
    let terminalView: SurfaceNSView
    var onExplainSelection: ((String) -> Void)?
    var onFocusTerminal: (() -> Void)?
    let scrollView: NSScrollView
    let scaledView = FollowerScaledView()
    private let canvasFrameView = NSView()
    private let canvasShadowLayer = CALayer()
    private struct FrameStyle: Equatable {
        let raised: Bool
        let pixelScale: CGFloat
        let theme: GhosttyTheme
    }
    private var appliedStyle: FrameStyle?
    private var shadowFrame: CGRect?
    var theme: GhosttyTheme = .fallback { didSet { if theme != oldValue { needsLayout = true } } }
    private let document = FollowerDocumentView()
    private let metrics: () -> ghostty_surface_size_s
    private var scrollbar = ghostty_action_scrollbar_s()
    private var parkedScrollbar: ghostty_action_scrollbar_s?
    private var rowHeight: CGFloat = 0
    private var nativeRow: UInt64 = 0
    private var presentation: FollowerTerminalLayout.Presentation?
    private(set) var followerZoomScale: CGFloat = 1
    private var pinchStartScale: CGFloat = 1
    private var consumedMagnification: CGFloat = 0
    private lazy var magnificationGesture = NSMagnificationGestureRecognizer(
        target: self, action: #selector(magnifyTerminal(_:))
    )
    private var adjusting = false
    private var forwardingScrollWheel = false
    private var boundsObserver: NSObjectProtocol?
    private var scrollStartObserver: NSObjectProtocol?
    private let makeHistorySurface: ((NSView, CGFloat) -> ghostty_surface_t?)?
    private let historyScaledView = FollowerScaledView()
    private var historyView: NSView?
    private var historyWriter: FollowerHistoryWriter?
    private var retiringHistory = false
    private var historySurface: ghostty_surface_t? { historyWriter?.surface }
    var historySurfaceForTesting: ghostty_surface_t? {
        historyWriter?.isWriting == false ? historySurface : nil
    }
    var historyFrameForTesting: CGRect? { historyView == nil ? nil : historyScaledView.frame }
    private var lastHistory: Data?
    private var historyCellSize: CGSize?
    private var lastHistoryGrid: CGSize?
    private var historyTimer: Timer?
    /// Enables follower scrollers, raised canvas framing, and the secondary
    /// history mirror surface. False during transient local checkpoint attach.
    var showsFollowerChrome = true {
        didSet {
            guard showsFollowerChrome != oldValue else { return }
            if !showsFollowerChrome { followerZoomScale = 1 }
            needsLayout = true
            updateHistoryTimer()
        }
    }
    var followerGrid: DisplayGrid? {
        didSet {
            guard followerGrid != oldValue else { return }
            if (followerGrid == nil) != (oldValue == nil) {
                magnificationGesture.isEnabled = false
                magnificationGesture.isEnabled = true
            }
            if followerGrid == nil { followerZoomScale = 1 }
            needsLayout = true
            updateHistoryTimer()
        }
    }
    /// True when the pane is presenting a remote-owned display with follower
    /// scrollers, zoom, and history chrome (as opposed to a transient local
    /// checkpoint attach).
    private var isInteractiveFollower: Bool { showsFollowerChrome && followerGrid != nil }

    init(terminalView: SurfaceNSView, metrics: @escaping () -> ghostty_surface_size_s,
         scrollView: NSScrollView = NSScrollView(),
         makeHistorySurface: ((NSView, CGFloat) -> ghostty_surface_t?)? = nil) {
        self.terminalView = terminalView
        self.scrollView = scrollView
        self.metrics = metrics
        self.makeHistorySurface = makeHistorySurface
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
        canvasFrameView.wantsLayer = true
        canvasFrameView.clipsToBounds = true
        scrollView.wantsLayer = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        layer?.addSublayer(canvasShadowLayer)
        addSubview(canvasFrameView)
        canvasFrameView.addSubview(scrollView)
        scrollView.documentView = document
        document.addSubview(historyScaledView)
        document.addSubview(scaledView)
        scaledView.addSubview(terminalView)
        terminalView.userInteractionNotifier = { [weak self] in
            self?.onFocusTerminal?()
        }
        addGestureRecognizer(magnificationGesture)
        terminalView.followerScrollHandler = { [weak self] event in
            guard let self, self.isInteractiveFollower else { return false }
            self.scrollWheel(with: event)
            return true
        }
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didScroll() }
        }
        scrollStartObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminalView.historyScrollNotifier?() }
        }
    }

    deinit {
        historyTimer?.invalidate()
        historyView?.removeFromSuperview()
        historyWriter?.close()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let scrollStartObserver { NotificationCenter.default.removeObserver(scrollStartObserver) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var historyRows: UInt64 { scrollbar.total - min(scrollbar.total, scrollbar.len) }
    private var atBottom: Bool { scrollView.contentView.bounds.maxY >= document.bounds.height - 1 }

    @objc private func magnifyTerminal(_ gesture: NSMagnificationGestureRecognizer) {
        if gesture.state == .began { beginMagnification() }
        guard gesture.state == .began || gesture.state == .changed else { return }
        let point = scrollView.contentView.convert(gesture.location(in: self), from: self)
        magnify(by: gesture.magnification,
                around: CGPoint(x: point.x - scrollView.contentView.bounds.minX,
                                y: point.y - scrollView.contentView.bounds.minY))
    }

    func beginMagnification() {
        pinchStartScale = followerZoomScale
        consumedMagnification = 0
    }

    func magnify(by amount: CGFloat, around point: CGPoint) {
        guard amount.isFinite else { return }
        if isInteractiveFollower {
            setFollowerZoomScale(pinchStartScale * (1 + amount), around: point)
        } else {
            let steps = Int((amount - consumedMagnification) / 0.1)
            guard steps != 0 else { return }
            consumedMagnification += CGFloat(steps) * 0.1
            performNativeFontAction("\(steps > 0 ? "increase" : "decrease")_font_size:\(abs(steps))")
        }
    }

    func performZoomAction(_ action: GhosttyAction) {
        guard [.increaseFontSize, .decreaseFontSize, .resetFontSize].contains(action) else { return }
        guard isInteractiveFollower else { performNativeFontAction(action.rawValue); return }
        let next: CGFloat
        switch action {
        case .increaseFontSize: next = followerZoomScale * 1.1
        case .decreaseFontSize: next = followerZoomScale / 1.1
        default: next = 1
        }
        setFollowerZoomScale(next, around: CGPoint(x: scrollView.contentSize.width / 2,
                                                   y: scrollView.contentSize.height / 2))
    }

    private func performNativeFontAction(_ action: String) {
        guard let surface = terminalView.surface else { return }
        _ = terminalView.surfaceOperations.bindingAction(surface, action)
    }

    func setFollowerZoomScale(_ scale: CGFloat, around point: CGPoint) {
        guard isInteractiveFollower, presentation != nil, scale.isFinite else { return }
        let next = min(4, max(1, scale))
        guard next != followerZoomScale else { return }
        let offset = scrollView.contentView.bounds.origin
        let oldFrame = scaledView.frame
        let anchorInPane = scrollView.contentView.convert(
            CGPoint(x: offset.x + point.x, y: offset.y + point.y), to: self
        )
        followerZoomScale = next
        layout()
        guard let presentation else { return }
        let newPoint = scrollView.contentView.convert(anchorInPane, from: self)
        let newAnchor = CGPoint(x: newPoint.x - scrollView.contentView.bounds.minX,
                                y: newPoint.y - scrollView.contentView.bounds.minY)
        let adjustedOffset = CGPoint(x: offset.x + point.x - newAnchor.x,
                                     y: offset.y + point.y - newAnchor.y)
        scrollView.contentView.scroll(to: presentation.anchoredOffset(
            from: oldFrame, oldOffset: adjustedOffset, to: scaledView.frame, anchor: newAnchor
        ))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    @discardableResult
    func updateScrollbar(_ reported: ghostty_action_scrollbar_s) -> Bool {
        guard followerGrid != nil, showsFollowerChrome else {
            parkedScrollbar = nil
            scrollbar = reported
            nativeRow = min(reported.offset, historyRows)
            return false
        }
        if let window, !window.occlusionState.contains(.visible) {
            parkedScrollbar = reported
            return false
        }
        parkedScrollbar = nil
        // Native state includes imported pages and output that may precede its
        // callback. A delayed callback must not hide that history again.
        let value = terminalView.surface.flatMap(terminalView.surfaceOperations.readScrollbar) ?? reported
        guard value.total != scrollbar.total || value.offset != scrollbar.offset || value.len != scrollbar.len else { return false }
        let bottom = atBottom
        let within = scrollView.contentView.bounds.minY - CGFloat(nativeRow) * rowHeight
        scrollbar = value
        nativeRow = min(value.offset, historyRows)
        reconcile(wasAtBottom: bottom, withinCanvas: within)
        return true
    }

    override func layout() {
        super.layout()
        let bottom = atBottom
        let within = scrollView.contentView.bounds.minY - CGFloat(nativeRow) * rowHeight
        reconcile(wasAtBottom: bottom, withinCanvas: within)
    }

    private func reconcile(wasAtBottom: Bool, withinCanvas: CGFloat) {
        guard !adjusting else { return }
        adjusting = true
        defer { adjusting = false }
        let size = followerGrid == nil ? nil : metrics()
        let pixelScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        guard let grid = followerGrid, let size,
              let canvas = FollowerTerminalLayout.layout(
                grid: CGSize(width: Int(grid.cols), height: Int(grid.rows)),
                measuredGrid: CGSize(width: Int(size.columns), height: Int(size.rows)),
                measuredPixels: CGSize(width: Int(size.width_px), height: Int(size.height_px)),
                cellPixels: CGSize(width: Int(size.cell_width_px), height: Int(size.cell_height_px)),
                displayScale: pixelScale, container: bounds.size
              ) else {
            // Attachment grids temporarily enable scrolling even for a leader.
            // Remove those scrollers before measuring the restored viewport;
            // legacy scrollers otherwise subtract their gutters for one resize.
            setScrollers(enabled: false)
            positionFrame(canvasWidth: nil, pixelScale: pixelScale)
            let viewport = scrollView.contentSize
            removeHistory()
            presentation = nil
            let viewportRect = CGRect(origin: .zero, size: viewport)
            document.setFrameIfChanged(viewportRect)
            scaledView.fit(frame: document.bounds, nativeSize: viewport)
            if terminalView.followerPixelSize != nil || terminalView.frame.size != viewport {
                terminalView.followerPixelSize = nil
                if terminalView.frame.origin != .zero { terminalView.setFrameOrigin(.zero) }
                terminalView.setFrameSize(viewport)
            }
            if scrollView.contentView.bounds.origin != .zero { scrollView.contentView.scroll(to: .zero) }
            return
        }
        let chrome = showsFollowerChrome
        let activeZoom = chrome ? followerZoomScale : 1
        let activeRow: UInt64 = chrome ? nativeRow : 0
        positionFrame(canvasWidth: chrome ? canvas.size.width * min(canvas.scale, 1) * activeZoom : nil,
                      pixelScale: pixelScale)
        let viewport = scrollView.contentSize
        setScrollers(enabled: chrome)
        let presentation = canvas.presentation(
            viewport: viewport, nativeRowHeight: CGFloat(size.cell_height_px) / pixelScale,
            historyRows: chrome ? historyRows : 0, zoomScale: activeZoom, maximumBaseScale: 1
        )
        self.presentation = presentation
        rowHeight = presentation.rowHeight
        document.setFrameIfChanged(CGRect(origin: .zero, size: presentation.contentSize))
        positionCanvas(canvas, row: activeRow)
        let pixels = CGSize(
            width: (canvas.size.width * pixelScale).rounded(),
            height: (canvas.size.height * pixelScale).rounded()
        )
        if terminalView.followerPixelSize != pixels || terminalView.frame.size != canvas.size {
            terminalView.followerPixelSize = pixels
            if terminalView.frame.origin != .zero { terminalView.setFrameOrigin(.zero) }
            terminalView.setFrameSize(canvas.size)
        }
        let origin: CGPoint
        if chrome {
            let offset = wasAtBottom && nativeRow == historyRows
                ? document.bounds.height - viewport.height
                : CGFloat(nativeRow) * rowHeight + max(0, withinCanvas)
            origin = CGPoint(
                x: min(scrollView.contentView.bounds.minX, max(0, document.bounds.width - viewport.width)),
                y: min(max(0, offset), max(0, document.bounds.height - viewport.height))
            )
        } else {
            origin = .zero
        }
        if scrollView.contentView.bounds.origin != origin {
            scrollView.contentView.scroll(to: origin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        if chrome {
            refreshHistory()
        } else {
            removeHistory()
        }
    }

    private func setScrollers(enabled: Bool) {
        if scrollView.hasVerticalScroller != enabled { scrollView.hasVerticalScroller = enabled }
        if scrollView.hasHorizontalScroller != enabled { scrollView.hasHorizontalScroller = enabled }
    }

    /// Frame the scroll viewport, rather than its live screen, so scrollback
    /// and terminal output share one stationary edge and shadow.
    private func positionFrame(canvasWidth: CGFloat?, pixelScale: CGFloat) {
        let border: CGFloat = 1 / max(1, pixelScale)
        let radius: CGFloat = 8
        // Keep all native cells inside the rounded edge even when the user
        // configured zero terminal padding. This inset never changes its grid.
        let inset = radius
        let raised = canvasWidth.map { $0 + inset * 2 + 48 <= bounds.width && bounds.height >= 120 } ?? false
        let frame: CGRect
        if raised, let canvasWidth {
            frame = CGRect(x: bounds.midX - canvasWidth / 2 - inset, y: bounds.minY + 20,
                           width: canvasWidth + inset * 2, height: bounds.height - 40)
        } else {
            frame = bounds
        }
        let padding = raised ? inset : 0
        let style = FrameStyle(raised: raised, pixelScale: pixelScale, theme: theme)
        let shadowFrameChanged = shadowFrame != frame
        let styleChanged = appliedStyle != style
        guard styleChanged || shadowFrameChanged || canvasFrameView.frame != frame
                || scrollView.frame != canvasFrameView.bounds.insetBy(dx: padding, dy: padding) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        canvasFrameView.setFrameIfChanged(frame)
        scrollView.setFrameIfChanged(canvasFrameView.bounds.insetBy(dx: padding, dy: padding))
        if shadowFrameChanged {
            canvasShadowLayer.frame = frame
            shadowFrame = frame
        }
        // Keep the shadow outside the AppKit-managed, clipped content layer.
        if shadowFrameChanged || appliedStyle?.raised != raised {
            canvasShadowLayer.shadowPath = raised
                ? CGPath(roundedRect: canvasShadowLayer.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
                : nil
        }
        guard styleChanged else { return }
        appliedStyle = style
        let cornerRadius = raised ? radius : 0
        let background = raised ? theme.backgroundNSColor.cgColor : nil
        let frameLayer = canvasFrameView.layer
        frameLayer?.masksToBounds = raised
        frameLayer?.backgroundColor = background
        frameLayer?.cornerRadius = cornerRadius
        frameLayer?.borderWidth = raised ? border : 0
        frameLayer?.borderColor = NSColor(theme.foreground).withAlphaComponent(0.22).cgColor
        canvasShadowLayer.contentsScale = pixelScale
        canvasShadowLayer.isHidden = !raised
        canvasShadowLayer.backgroundColor = background
        canvasShadowLayer.cornerRadius = cornerRadius
        canvasShadowLayer.shadowColor = NSColor.black.cgColor
        canvasShadowLayer.shadowOpacity = raised ? (theme.isDark ? 0.42 : 0.18) : 0
        canvasShadowLayer.shadowRadius = 18
        canvasShadowLayer.shadowOffset = CGSize(width: 0, height: -5)
        layer?.backgroundColor = raised ? NSColor(theme.core.sidebarBackground).cgColor : nil
        scrollView.layer?.cornerRadius = 0
        scrollView.clipsToBounds = raised
        scrollView.layer?.masksToBounds = raised
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractiveFollower else { super.mouseDown(with: event); return }
        onFocusTerminal?()
        window?.makeFirstResponder(terminalView)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isInteractiveFollower, !forwardingScrollWheel else { super.scrollWheel(with: event); return }
        defer { terminalView.historyScrollNotifier?() }
        forwardingScrollWheel = true
        defer { forwardingScrollWheel = false }
        scrollView.scrollWheel(with: event)
    }

    private func positionCanvas(_ canvas: FollowerTerminalLayout.Layout, row: UInt64) {
        guard let presentation else { return }
        scaledView.fit(frame: presentation.screenFrame(at: row), nativeSize: canvas.size)
    }

    private func didScroll() {
        guard !adjusting, isInteractiveFollower, rowHeight > 0 else { return }
        let row = atBottom ? historyRows : UInt64(min(CGFloat(historyRows), max(0, floor(scrollView.contentView.bounds.minY / rowHeight))))
        if row != nativeRow, let surface = terminalView.surface {
            nativeRow = row
            let action = "scroll_to_row:\(row)"
            action.withCString { _ = ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
            terminalView.historyScrollNotifier?()
        }
        if let origin = presentation?.screenFrame(at: nativeRow).origin, scaledView.frame.origin != origin {
            scaledView.setFrameOrigin(origin)
        }
        refreshHistory()
    }

    /// Scrolls the follower canvas so absolute row `row` is at its top; false when
    /// this view is not following, so the caller scrolls the native viewport instead.
    func reveal(row: UInt64) -> Bool {
        guard isInteractiveFollower, rowHeight > 0 else { return false }
        defer { terminalView.historyScrollNotifier?() }
        let maxY = max(0, document.bounds.height - scrollView.contentView.bounds.height)
        let y = min(maxY, CGFloat(min(row, historyRows)) * rowHeight)
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowExposureChanged(_:)),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        updateHistoryTimer()
    }

    @objc private func windowExposureChanged(_ notification: Notification) {
        updateHistoryTimer()
        if historyTimer != nil, !updateScrollbar(parkedScrollbar ?? scrollbar) { refreshHistory() }
    }

    private func updateHistoryTimer() {
        historyTimer?.invalidate()
        historyTimer = nil
        guard showsFollowerChrome, window?.occlusionState.contains(.visible) == true, followerGrid != nil else {
            removeHistory()
            return
        }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.window?.occlusionState.contains(.visible) == true else { self.updateHistoryTimer(); return }
            if !self.updateScrollbar(self.parkedScrollbar ?? self.scrollbar) { self.refreshHistory() }
        }
        RunLoop.main.add(timer, forMode: .common)
        historyTimer = timer
    }

    private func removeHistory() {
        guard !retiringHistory, historyCellSize != nil || historyView != nil else { return }
        retiringHistory = true
        defer { retiringHistory = false }
        let writer = historyWriter
        historyWriter = nil
        // Keep the NSView alive through the writer's native lifetime barrier.
        // Clear ownership first because mailbox processing can reenter layout.
        writer?.close()
        historyView?.removeFromSuperview()
        historyView = nil
        lastHistory = nil
        historyCellSize = nil
        lastHistoryGrid = nil
    }

    private func refreshHistory() {
        #if GRAFTTY_PAGED_HISTORY
        // Native size and grid calls can wait on the parser's mutex. Do not
        // call them on main while that parser may be waiting for main to tick.
        guard !retiringHistory, historyWriter?.isWriting != true else { return }
        guard showsFollowerChrome, let grid = followerGrid, rowHeight > 0,
              window?.occlusionState.contains(.visible) == true, let source = terminalView.surface,
              let makeHistorySurface else { return }
        let size = metrics()
        guard size.columns == grid.cols, size.rows == grid.rows else { needsLayout = true; return }
        let cells = CGSize(width: Int(size.cell_width_px), height: Int(size.cell_height_px))
        if historyCellSize != cells { removeHistory(); historyCellSize = cells }
        let pixelScale = window?.backingScaleFactor ?? 2
        let scale = scaledView.frame.width / max(1, scaledView.bounds.width)
        let padding = max(0, CGFloat(size.height_px) - CGFloat(size.rows) * CGFloat(size.cell_height_px))
        let rows = FollowerTerminalLayout.additionalHistoryRows(
            containerHeight: scrollView.contentSize.height - padding / pixelScale * scale,
            screenHeight: scaledView.frame.height, rowHeight: rowHeight,
            columns: grid.cols, precedingRows: nativeRow
        )
        var text = ghostty_text_s()
        guard rows > 0, ghostty_surface_read_history(source, nativeRow, rows, &text) else {
            removeHistory()
            return
        }
        defer { ghostty_surface_free_text(source, &text) }
        guard let bytes = text.text else { return }
        let data = Data(bytes: bytes, count: Int(text.text_len))
        let pixelHeight = CGFloat(text.offset_len) * CGFloat(size.cell_height_px) + padding
        let nativeSize = CGSize(width: scaledView.bounds.width, height: (pixelHeight + 0.5) / pixelScale)
        let height = nativeSize.height * scale
        let frame = CGRect(x: scaledView.frame.minX, y: scaledView.frame.minY - height,
                           width: scaledView.frame.width, height: height)
        historyScaledView.fit(frame: frame, nativeSize: nativeSize)
        if historyView == nil {
            let view = FollowerHistoryContentView(frame: CGRect(origin: .zero, size: nativeSize))
            view.wantsLayer = true
            historyScaledView.addSubview(view)
            guard let surface = makeHistorySurface(view, pixelScale) else { view.removeFromSuperview(); return }
            historyView = view
            historyWriter = FollowerHistoryWriter(surface: surface)
        }
        guard let historySurface else { return }
        historyView?.setFrameIfChanged(CGRect(origin: .zero, size: nativeSize))
        ghostty_surface_set_size(historySurface, size.width_px, UInt32(pixelHeight.rounded()))
        guard ghostty_surface_grid_matches(historySurface, grid.cols, UInt16(text.offset_len)) else { return }
        let historyGrid = CGSize(width: Int(grid.cols), height: Int(text.offset_len))
        guard data != lastHistory || lastHistoryGrid != historyGrid else { return }
        var repaint = Data("\u{18}\u{1b}[0m\u{1b}[2J\u{1b}[H\u{1b}[?25l".utf8)
        repaint.append(data)
        lastHistory = data
        lastHistoryGrid = historyGrid
        historyWriter?.repaint(repaint) { [weak self] in
            self?.refreshHistory()
        }
        #endif
    }
}

private final class FollowerHistoryContentView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension NSView {
    func setFrameIfChanged(_ rect: CGRect) {
        if frame != rect { frame = rect }
    }
}
