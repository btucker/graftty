#if os(macOS)
import AppKit
import SwiftUI

typealias PlatformListView = NSView

final class ConversationListView: NSScrollView, ConversationListSurface {
    private(set) var engine: ConversationListEngine!
    private var link: CADisplayLink?

    init(motion: ConversationListMotion) {
        super.init(frame: .zero)
        engine = ConversationListEngine(surface: self, motion: motion)
        let document = ConversationListDocument()
        document.engine = engine
        documentView = document
        hasVerticalScroller = true
        drawsBackground = false
        automaticallyAdjustsContentInsets = false
        contentView.postsBoundsChangedNotifications = true
        contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(viewportMoved), name: name, object: contentView)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func viewportMoved() { engine.viewportChanged() }

    // MARK: Surface

    var viewport: CGRect { contentView.bounds }
    func setContentSize(_ size: CGSize) { if documentView!.frame.size != size { documentView!.setFrameSize(size) } }
    func move(to y: CGFloat) {
        contentView.scroll(to: .init(x: 0, y: y))
        reflectScrolledClipView(contentView)
    }
    func add(_ cell: ConversationListCell) { documentView!.addSubview(cell.view) }

    func startGliding() {
        guard link == nil else { return }
        link = displayLink(target: self, selector: #selector(nextFrame))
        link?.add(to: .main, forMode: .common)
    }
    func stopGliding() { link?.invalidate(); link = nil }
    @objc private func nextFrame() { engine.glide(now: CACurrentMediaTime()) }

    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if window == nil { engine.finishGlide(); stopGliding(); isShownChanged(false) }
    }

    /// Whether the list is in a window.
    var isShownChanged: (Bool) -> Void = { _ in }
    var stepMoment: (Int) -> Void = { _ in }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { isShownChanged(true) }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .pageUp: engine.press(.pageUp)
        case .pageDown: engine.press(.pageDown)
        case .home: engine.press(.home)
        case .end: engine.press(.end)
        case .leftArrow where isPlain(event): stepMoment(-1)
        case .rightArrow where isPlain(event): stepMoment(1)
        default:
            guard event.charactersIgnoringModifiers == " ", isPlain(event) else { return super.keyDown(with: event) }
            engine.press(event.modifierFlags.contains(.shift) ? .pageUp : .pageDown)
        }
    }
}

private func isPlain(_ event: NSEvent) -> Bool { event.modifierFlags.isDisjoint(with: [.command, .control, .option]) }

private final class ConversationListDocument: NSView {
    weak var engine: ConversationListEngine?
    override var isFlipped: Bool { true }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "Conversation" }

    /// A row that is not drawn still has an element, which draws it once VoiceOver gets there.
    override func accessibilityChildren() -> [Any]? {
        guard let engine else { return nil }
        return engine.parts.indices.map { row in
            engine.shownView(at: row) ?? ConversationUndrawnRow(row: row, engine: engine, list: self)
        }
    }
}

private final class ConversationUndrawnRow: NSAccessibilityElement {
    private let id: String
    private weak var engine: ConversationListEngine?

    @MainActor init(row: Int, engine: ConversationListEngine, list: NSView) {
        id = engine.parts[row].id
        self.engine = engine
        super.init()
        setAccessibilityParent(list)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(engine.spokenText(at: row))
        setAccessibilityFrameInParentSpace(engine.frame(at: row))
    }

    override func setAccessibilityFocused(_ isFocused: Bool) {
        guard isFocused else { return }
        MainActor.assumeIsolated { engine?.scroll(to: id, animated: false) }
    }
}

@MainActor final class ConversationListCell {
    var heightChanged: (String, CGFloat) -> Void = { _, _ in }
    private let controller = NSHostingController(rootView: AnyView(EmptyView()))
    var view: NSView { controller.view }

    init() { controller.sizingOptions = [] }

    func show(_ content: AnyView, id: String) {
        controller.rootView = ConversationListCell.measured(content, id: id) { [weak self] in self?.heightChanged(id, $0) }
    }

    func height(width: CGFloat) -> CGFloat { controller.sizeThatFits(in: .init(width: width, height: 0)).height }
}
#endif
