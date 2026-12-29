#if canImport(UIKit)
import GhosttyTerminal
import os
import UIKit

/// Scrolls a width-fitted checkpoint without resizing its native terminal grid.
/// The content includes loaded history followed by the full authoritative screen.
/// The live screen keeps its native grid; a separate display fills spare height with history.
@MainActor
final class TerminalSnapshotScrollView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onHistoryScroll: (() -> Void)?
    var onVisibleScrollbarChange: ((TerminalScrollbar) -> Void)?
    let terminalView: UITerminalView
    private var canvas: TerminalSnapshotCanvas.Layout?
    private(set) var followerZoomScale: CGFloat = 1
    private var nativeRowHeight: CGFloat = 0
    private var pinchStartScale: CGFloat = 1
    private var presentationScale: CGFloat { presentation?.scale ?? 1 }
    var topContentInset: CGFloat = 0
    private var protectsFirstLine: Bool { topContentInset > 0 && historyRows == 0 }
    private var usableViewport: CGSize {
        CGSize(width: bounds.width, height: max(0, bounds.height - topContentInset))
    }
    private var presentation: TerminalSnapshotCanvas.Presentation? {
        canvas?.presentation(
            viewport: usableViewport, nativeRowHeight: nativeRowHeight,
            historyRows: historyRows, zoomScale: followerZoomScale,
            fillsSpareHeightWithHistory: includesAdditionalHistory
        )
    }
    lazy var followerPinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(pinchFollower(_:)))
    /// UIScrollView need not move when the current screen fits. Observe intent
    /// independently so an empty scroll range can fetch its first older page.
    lazy var historyIntentPan = UIPanGestureRecognizer(target: self, action: #selector(historyPanDidChange(_:)))

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        ((gestureRecognizer === followerPinchGesture || gestureRecognizer === historyIntentPan)
            && otherGestureRecognizer === panGestureRecognizer)
            || (gestureRecognizer === panGestureRecognizer && otherGestureRecognizer === historyIntentPan)
    }

    @objc private func historyPanDidChange(_ gesture: UIPanGestureRecognizer) {
        guard canvas != nil, gesture.state == .began || gesture.state == .changed else { return }
        let delta = gesture.translation(in: self)
        guard abs(delta.y) > abs(delta.x) else { return }
        onHistoryScroll?()
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if canvas != nil, direction == .up || direction == .down { onHistoryScroll?() }
        return super.accessibilityScroll(direction)
    }

    @objc private func pinchFollower(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartScale = followerZoomScale
        case .changed:
            let location = gesture.location(in: self)
            setFollowerZoomScale(pinchStartScale * gesture.scale,
                                 around: CGPoint(x: location.x - bounds.minX, y: location.y - bounds.minY))
        default:
            break
        }
    }

    // Pinch can change which row starts the native display. Measure both
    // frames from row zero so the anchor stays on the same text.
    private var frameAtRowZero: CGRect {
        terminalView.frame.offsetBy(dx: 0, dy: -CGFloat(nativeRow) * rowHeight)
    }

    /// Zoom the presentation around a point in the visible viewport. The
    /// terminal bounds and its native font and grid are unchanged.
    func setFollowerZoomScale(_ scale: CGFloat, around point: CGPoint) {
        guard let canvas, scale.isFinite else { return }
        let next = min(4, max(1, scale))
        guard next != followerZoomScale else { return }
        let oldOffset = contentOffset
        let oldFrame = frameAtRowZero
        followerZoomScale = next
        superview?.setNeedsLayout()
        configure(canvas: canvas, nativeRowHeight: nativeRowHeight, columns: columns)
        adjusting = true
        if let presentation {
            var offset = presentation.anchoredOffset(
                from: oldFrame, oldOffset: oldOffset, to: frameAtRowZero, anchor: point
            )
            offset.y = min(offset.y, max(0, contentSize.height - bounds.height))
            if protectsFirstLine { offset.y = 0 }
            contentOffset = offset
        }
        adjusting = false
        scrollViewDidScroll(self)
    }

    /// A canvas row's height on screen, or zero without a canvas.
    private(set) var rowHeight: CGFloat = 0
    private(set) var scrollbar: TerminalScrollbar?
    private var nativeRow: UInt64 = 0
    private var adjusting = false
    private var viewportHeight: CGFloat = 0
    private var visibleHistoryHeight: CGFloat = 0
    var showsAdditionalHistory = false {
        didSet {
            guard showsAdditionalHistory != oldValue else { return }
            superview?.setNeedsLayout()
            updateContentTimer()
        }
    }
    /// Polled on the content timer for content that changes without a
    /// notification. Without paged history, the timer runs only while this
    /// view is in a window and has no scrollback.
    var onContentUpdate: (() -> Void)? {
        didSet { updateContentTimer() }
    }
    private var contentTimer: Timer?
    private var includesAdditionalHistory: Bool {
        #if GRAFTTY_PAGED_HISTORY
        showsAdditionalHistory
        #else
        false
        #endif
    }
    private var columns: UInt16 = 0
    #if GRAFTTY_PAGED_HISTORY
    private var historyView: UITerminalView?
    private var historyController: TerminalController?
    private var historyConfig: String?
    private let historySession = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
    private var lastHistory: TerminalHistorySlice?
    private var lastHistoryFittedPixels: CGSize?
    #endif

    init(terminalView: UITerminalView) {
        self.terminalView = terminalView
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        bounces = false
        scrollsToTop = false
        delaysContentTouches = false
        showsHorizontalScrollIndicator = true
        followerPinchGesture.isEnabled = false
        followerPinchGesture.delegate = self
        addGestureRecognizer(followerPinchGesture)
        historyIntentPan.name = "terminal-history-intent"
        historyIntentPan.maximumNumberOfTouches = 1
        historyIntentPan.cancelsTouchesInView = false
        historyIntentPan.allowedScrollTypesMask = [.continuous, .discrete]
        historyIntentPan.delegate = self
        historyIntentPan.isEnabled = false
        addGestureRecognizer(historyIntentPan)
        panGestureRecognizer.allowedScrollTypesMask = [.continuous, .discrete]
        isScrollEnabled = false
        addSubview(terminalView)
        // Activation, not willEnterForeground: the scene still reports
        // background until it activates.
        for name in [UIScene.didEnterBackgroundNotification, UIScene.didActivateNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(sceneActivityDidChange(_:)), name: name, object: nil
            )
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { contentTimer?.invalidate() }

    private var historyRows: UInt64 {
        guard let scrollbar else { return 0 }
        return scrollbar.total - min(scrollbar.total, scrollbar.len)
    }

    var hasScrollback: Bool { historyRows > 0 }

    private var firstVisibleRow: UInt64 {
        guard rowHeight > 0 else { return 0 }
        return UInt64(min(CGFloat(historyRows), max(0, floor(contentOffset.y / rowHeight))))
    }

    // The map describes the entire pane. The native scrollbar describes
    // only the lower display, which can stay put as the last rows scroll.
    private func reportVisibleScrollbar() {
        guard let scrollbar else { return }
        guard visibleHistoryHeight > 0, rowHeight > 0 else {
            onVisibleScrollbarChange?(scrollbar)
            return
        }
        let extra = min(historyRows, UInt64(ceil(visibleHistoryHeight / rowHeight)))
        let first = min(historyRows - extra, firstVisibleRow)
        onVisibleScrollbarChange?(.init(total: scrollbar.total, offset: first, len: scrollbar.len + extra))
    }

    var pollsContentForTesting: Bool { contentTimer != nil }
    private(set) var contentPollCountForTesting = 0
    var sceneActivationStateForTesting: UIScene.ActivationState? {
        didSet { updateContentTimer() }
    }

    /// Paging measures the distance to the first visible row. Near the
    /// bottom the history display can include a fully clipped buffer row.
    var additionalHistoryRowCapacity: UInt32 {
        guard window != nil else { return 0 }
        let first = firstVisibleRow
        guard first > 0 else { return historyDisplayCapacity }
        return min(historyDisplayCapacity, UInt32(clamping: nativeRow - min(nativeRow, first)))
    }

    // A retained pane keeps its layout while detached from its window.
    private var historyDisplayCapacity: UInt32 {
        guard includesAdditionalHistory, let canvas else { return 0 }
        let screenHeight = canvas.size.height * presentationScale
        guard usableViewport.height > screenHeight else { return 0 }
        // At a fractional scroll offset both ends of the history display
        // can cut through a row. Keep its grid stable across row crossings.
        return TerminalSnapshotCanvas.additionalHistoryRows(
            containerHeight: usableViewport.height + rowHeight, screenHeight: screenHeight,
            rowHeight: rowHeight, columns: columns, precedingRows: .max
        )
    }

    func configure(canvas: TerminalSnapshotCanvas.Layout?, nativeRowHeight: CGFloat, columns: UInt16 = 0) {
        if canvas == nil { followerZoomScale = 1 }
        self.nativeRowHeight = nativeRowHeight
        self.canvas = canvas
        let rowHeight = presentation?.rowHeight ?? 0
        let wasAtBottom = contentOffset.y >= contentSize.height - viewportHeight - 1
        let withinCanvas = self.rowHeight > 0
            ? (contentOffset.y / self.rowHeight - CGFloat(nativeRow)) * rowHeight : 0
        viewportHeight = bounds.height
        self.rowHeight = rowHeight
        self.columns = columns
        isScrollEnabled = canvas != nil
        historyIntentPan.isEnabled = canvas != nil
        reconcile(wasAtBottom: wasAtBottom, withinCanvas: withinCanvas)
    }

    func updateScrollbar(_ reported: TerminalScrollbar) {
        #if GRAFTTY_PAGED_HISTORY
        // Callbacks can lag behind scrolling and live output. Sample current
        // native state once so old callbacks cannot reposition the canvas.
        let value = terminalView.surface?.currentScrollbar ?? reported
        #else
        let value = reported
        #endif
        let geometryChanged = value.total != scrollbar?.total || value.len != scrollbar?.len
        guard value != scrollbar || value.offset != nativeRow else { return }
        if !geometryChanged, value.offset == nativeRow {
            // Acknowledging our current row needs no contentOffset assignment.
            scrollbar = value
            reportVisibleScrollbar()
            return
        }
        let wasAtBottom = contentOffset.y >= contentSize.height - bounds.height - 1
        let withinCanvas = contentOffset.y - CGFloat(nativeRow) * rowHeight
        let replacedHistory = value.total < (scrollbar?.total ?? 0)
        let hadScrollback = hasScrollback
        scrollbar = value
        if hasScrollback != hadScrollback { updateContentTimer() }
        nativeRow = min(value.offset, historyRows)
        guard canvas != nil else { return reportVisibleScrollbar() }
        // A native jump to the end supersedes the previous fractional
        // offset. Local acknowledgements have already returned above.
        let jumpedToEnd = !geometryChanged && nativeRow == historyRows && visibleHistoryHeight > 0
        reconcile(wasAtBottom: wasAtBottom || replacedHistory || jumpedToEnd, withinCanvas: withinCanvas)
    }

    private func reconcile(wasAtBottom: Bool, withinCanvas: CGFloat) {
        adjusting = true
        defer {
            adjusting = false
            reportVisibleScrollbar()
        }
        guard let canvas, let presentation, rowHeight > 0 else {
            visibleHistoryHeight = 0
            contentSize = bounds.size
            contentOffset = .zero
            terminalView.transform = .identity
            terminalView.frame = CGRect(x: 0, y: topContentInset,
                                        width: usableViewport.width, height: usableViewport.height)
            #if GRAFTTY_PAGED_HISTORY
            removeHistoryView()
            #endif
            return
        }
        let screenHeight = canvas.size.height * presentationScale
        let overflow = max(0, screenHeight - usableViewport.height)
        // Rows above the native screen already occupy the spare viewport
        // height. Counting that height twice lets the oldest row scroll
        // down past the top of the pane.
        let hadVisibleHistory = visibleHistoryHeight > 0
        // Respect the history cell budget on wide grids. Reserve one row
        // for fractional scrolling, keeping the remaining rows reachable.
        let drawableRows = max(0, CGFloat(historyDisplayCapacity) - 1)
        visibleHistoryHeight = min(CGFloat(historyRows) * rowHeight, drawableRows * rowHeight,
                                   max(0, usableViewport.height - screenHeight))
        contentSize = CGSize(width: presentation.contentSize.width,
                             height: presentation.contentSize.height + topContentInset - visibleHistoryHeight)
        let offset = protectsFirstLine ? 0 : CGFloat(nativeRow) * rowHeight
            + (wasAtBottom && nativeRow == historyRows ? overflow : withinCanvas)
        contentOffset = CGPoint(x: min(contentOffset.x, max(0, contentSize.width - bounds.width)),
                                y: max(0, min(offset, contentSize.height - bounds.height)))
        // When the viewport shrinks, the native screen must take over
        // the rows previously drawn by the history display.
        if hadVisibleHistory || visibleHistoryHeight > 0 { synchronizeNativeRow() }
        positionCanvas(canvas)
    }

    private func positionCanvas(_ canvas: TerminalSnapshotCanvas.Layout) {
        guard let presentation else { return }
        let frame = presentation.screenFrame(at: nativeRow).offsetBy(dx: 0, dy: topContentInset - visibleHistoryHeight)
        terminalView.bounds = CGRect(origin: .zero, size: canvas.size)
        terminalView.center = CGPoint(x: frame.midX, y: frame.midY)
        terminalView.transform = CGAffineTransform(scaleX: presentationScale, y: presentationScale)
        #if GRAFTTY_PAGED_HISTORY
        refreshAdditionalHistory()
        #endif
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateContentTimer()
    }

    private var isSceneInBackground: Bool {
        (sceneActivationStateForTesting ?? window?.windowScene?.activationState) == .background
    }

    @objc private func sceneActivityDidChange(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        updateContentTimer()
    }

    private func updateContentTimer() {
        contentTimer?.invalidate()
        contentTimer = nil
        // With scrollback, clearance is off and only a scrollbar callback
        // can change that, so the content update needs no polling then.
        // A backgrounded scene keeps its window but shows nothing (IOS-6.45).
        if window != nil, !isSceneInBackground,
           includesAdditionalHistory || (onContentUpdate != nil && !hasScrollback) {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.contentPollCountForTesting += 1
                    self.refreshAdditionalHistory()
                    self.onContentUpdate?()
                }
            }
            // Lets each pane's poll coalesce with other wakeups.
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            contentTimer = timer
        }
    }

    #if GRAFTTY_PAGED_HISTORY
    private func removeHistoryView() {
        historyView?.removeFromSuperview()
        historyView = nil
        historyController = nil
        historyConfig = nil
        lastHistory = nil
        lastHistoryFittedPixels = nil
    }

    func refreshAdditionalHistory() {
        guard showsAdditionalHistory, let canvas, rowHeight > 0,
              let sourceController = terminalView.controller else {
            removeHistoryView()
            return
        }
        let rows = min(historyDisplayCapacity, UInt32(clamping: nativeRow))
        guard rows > 0, let source = terminalView.surface,
              let history = source.readHistory(beforeRow: nativeRow, rows: rows) else {
            removeHistoryView()
            return
        }
        guard let fontSize = source.currentFontSize else { return }
        let config = sourceController.renderedConfig
            + "\nwindow-padding-y = 0\nfont-size = \(fontSize)\n"
        if historyConfig != config {
            historyController = MobileTerminalControllerFactory.make(configText: config)
            historyConfig = config
            lastHistory = nil
            lastHistoryFittedPixels = nil
        }
        let view: UITerminalView
        if let historyView { view = historyView } else {
            view = UITerminalView(frame: .zero)
            view.isUserInteractionEnabled = false
            view.configuration = .init(backend: .inMemory(historySession))
            historyView = view
            insertSubview(view, belowSubview: terminalView)
        }
        view.controller = historyController
        view.overrideUserInterfaceStyle = terminalView.overrideUserInterfaceStyle
        // Native sizing floors pixels. Leave half a pixel below the final row
        // so floating-point roundoff cannot remove a row from this display.
        let pixelScale = terminalView.contentScaleFactor
        let pixels = (CGFloat(history.rows) * rowHeight / presentationScale * pixelScale).rounded()
        let nativeHeight = (pixels + 0.5) / pixelScale
        let height = nativeHeight * presentationScale
        view.bounds = CGRect(x: 0, y: 0, width: canvas.size.width, height: nativeHeight)
        view.center = CGPoint(x: contentSize.width / 2, y: terminalView.frame.minY - height / 2)
        view.transform = CGAffineTransform(scaleX: presentationScale, y: presentationScale)
        let fittedPixels = CGSize(
            width: floor(view.bounds.width * view.contentScaleFactor),
            height: floor(view.bounds.height * view.contentScaleFactor)
        )
        // Fitting requests a native redraw. Poll grid readiness below without
        // waking the renderer again when the display dimensions are unchanged.
        if fittedPixels != lastHistoryFittedPixels {
            view.fitToSize()
            lastHistoryFittedPixels = fittedPixels
        }
        guard historySession.gridMatches(columns: columns, rows: UInt16(history.rows)), history != lastHistory else { return }
        // Repaint only this detached history display. Its VT parser never
        // receives live host commands, and its replies never reach the host.
        var repaint = Data("\u{18}\u{1b}[0m\u{1b}[2J\u{1b}[H\u{1b}[?25l".utf8)
        repaint.append(history.bytes)
        historySession.receive(repaint)
        lastHistory = history
        // This display moved with the canvas in this transaction. Parse the
        // repaint and present it in the same transaction, as the live screen
        // does when its row changes.
        guard repaint.count <= Self.synchronousHistoryRepaintLimit else { return }
        let signpost = Self.signposter.beginInterval("Terminal history repaint")
        defer { Self.signposter.endInterval("Terminal history repaint", signpost) }
        guard historySession.waitForPendingOutput() else { return }
        view.presentLatestFrame()
    }

    private static let signposter = OSSignposter(subsystem: "com.quotably.graftty", category: .pointsOfInterest)
    /// Larger repaints (only when a very short live screen leaves room for
    /// hundreds of wide rows) parse too long to wait for while scrolling.
    /// They present asynchronously instead, as every repaint once did.
    private static let synchronousHistoryRepaintLimit = 64 * 1024

    var additionalHistoryTextForTesting: String? { historySession.readViewportText() }
    var additionalHistoryRowsForTesting: String? { historySession.readViewportRowsText() }
    var additionalHistoryFrameForTesting: CGRect? { historyView?.frame }
    #else
    func refreshAdditionalHistory() {}
    var additionalHistoryTextForTesting: String? { nil }
    var additionalHistoryRowsForTesting: String? { nil }
    var additionalHistoryFrameForTesting: CGRect? { nil }
    #endif

    /// Shows absolute row `row` at the top: through the canvas offset while following
    /// another client's grid, otherwise in the native viewport.
    func reveal(row: UInt64) {
        defer { onHistoryScroll?() }
        guard let surface = terminalView.surface else { return }
        guard canvas != nil, rowHeight > 0 else {
            surface.scrollToRow(UInt(row))
            return
        }
        let maxY = max(0, contentSize.height - bounds.height)
        contentOffset.y = min(maxY, CGFloat(min(row, historyRows)) * rowHeight)
        // Reading scrollback pages the native viewport, so resync it even when the
        // canvas row is unchanged.
        surface.scrollToRow(UInt(nativeRow))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !adjusting, let canvas, rowHeight > 0 else { return }
        defer { if isDragging || isDecelerating { onHistoryScroll?() } }
        synchronizeNativeRow()
        positionCanvas(canvas)
        if visibleHistoryHeight > 0 { reportVisibleScrollbar() }
    }

    private func synchronizeNativeRow() {
        // UIScrollView quantizes offsets to display pixels. Treat its rounded
        // bottom as the final row instead of occasionally stopping one row up.
        // Allow one point for a near-bottom offset plus display-pixel rounding.
        let atBottom = contentOffset.y >= contentSize.height - bounds.height - 1
        let first = firstVisibleRow
        let row = atBottom ? historyRows : first + min(historyRows - first, UInt64(historyDisplayCapacity))
        if row != nativeRow {
            nativeRow = row
            // positionCanvas moves the canvas by whole rows in this
            // transaction; present the scrolled rows in it too, or one
            // display frame shows the text a row off and then snaps back.
            if terminalView.surface?.scrollToRow(UInt(row)) == true {
                terminalView.presentLatestFrame()
            }
        }
    }
}
#endif
