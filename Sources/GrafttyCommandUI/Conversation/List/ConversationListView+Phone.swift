#if os(iOS)
import SwiftUI
import UIKit

typealias PlatformListView = UIView

final class ConversationListView: UIScrollView, ConversationListSurface, UIScrollViewDelegate {
    private(set) var engine: ConversationListEngine!
    private var link: CADisplayLink?

    init(motion: ConversationListMotion) {
        super.init(frame: .zero)
        engine = ConversationListEngine(surface: self, motion: motion)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        engine.viewportResized()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { engine.viewportChanged() }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { engine.readerTouched() }

    /// UIKit would glide to an offset that changes as rows on the way are measured.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        engine.scrollToStart()
        return false
    }

    // MARK: Surface

    var viewport: CGRect { bounds }
    func setContentSize(_ size: CGSize) { if contentSize != size { contentSize = size } }
    /// Setting contentOffset would end a flick.
    func move(to y: CGFloat) { bounds.origin.y = y }
    func add(_ cell: ConversationListCell) { addSubview(cell.view) }

    func startGliding() {
        guard link == nil else { return }
        link = CADisplayLink(target: self, selector: #selector(nextFrame))
        link?.add(to: .main, forMode: .common)
    }
    func stopGliding() { link?.invalidate(); link = nil }
    @objc private func nextFrame() { engine.glide(now: CACurrentMediaTime()) }

    override func willMove(toWindow window: UIWindow?) {
        super.willMove(toWindow: window)
        if window == nil { engine.finishGlide(); stopGliding(); isShownChanged(false) }
    }

    /// Whether the list is in a window.
    var isShownChanged: (Bool) -> Void = { _ in }
    var stepMoment: (Int) -> Void = { _ in }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window else { return }
        ConversationDeviceUse.watch(window)
        isShownChanged(true)
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        let keys: [(String, UIKeyModifierFlags)] = [
            (UIKeyCommand.inputPageUp, []), (UIKeyCommand.inputPageDown, []), (UIKeyCommand.inputHome, []),
            (UIKeyCommand.inputEnd, []), (" ", []), (" ", .shift),
            (UIKeyCommand.inputLeftArrow, []), (UIKeyCommand.inputRightArrow, []),
        ]
        return keys.map { UIKeyCommand(input: $0.0, modifierFlags: $0.1, action: #selector(pressed)) }
    }
    @objc private func pressed(_ command: UIKeyCommand) {
        switch command.input {
        case UIKeyCommand.inputPageUp: engine.press(.pageUp)
        case UIKeyCommand.inputPageDown: engine.press(.pageDown)
        case UIKeyCommand.inputHome: engine.press(.home)
        case UIKeyCommand.inputEnd: engine.press(.end)
        case UIKeyCommand.inputLeftArrow: stepMoment(-1)
        case UIKeyCommand.inputRightArrow: stepMoment(1)
        default: engine.press(command.modifierFlags.contains(.shift) ? .pageUp : .pageDown)
        }
    }

    // MARK: VoiceOver

    override var isAccessibilityElement: Bool { get { false } set {} }
    override func accessibilityElementCount() -> Int { engine.parts.count }
    override func accessibilityElement(at index: Int) -> Any? {
        guard engine.parts.indices.contains(index) else { return nil }
        return engine.shownView(at: index) ?? ConversationUndrawnRow(row: index, engine: engine, list: self)
    }
    override func index(ofAccessibilityElement element: Any) -> Int {
        if let row = element as? ConversationUndrawnRow { return engine.parts.firstIndex { $0.id == row.id } ?? NSNotFound }
        return (element as? UIView).flatMap(engine.row(of:)) ?? NSNotFound
    }
}

private final class ConversationUndrawnRow: UIAccessibilityElement {
    let id: String
    private weak var engine: ConversationListEngine?

    init(row: Int, engine: ConversationListEngine, list: UIView) {
        id = engine.parts[row].id
        self.engine = engine
        super.init(accessibilityContainer: list)
        accessibilityLabel = engine.spokenText(at: row)
        accessibilityTraits = .staticText
        accessibilityFrameInContainerSpace = engine.frame(at: row)
    }

    override func accessibilityElementDidBecomeFocused() {
        engine?.scroll(to: id, animated: false)
        UIAccessibility.post(notification: .layoutChanged, argument: engine.flatMap { engine in
            engine.parts.firstIndex { $0.id == id }.flatMap(engine.shownView(at:))
        })
    }
}

@MainActor final class ConversationListCell {
    var heightChanged: (String, CGFloat) -> Void = { _, _ in }
    let view: UIView & UIContentView

    init() { view = Self.hosting(Self.measured(AnyView(EmptyView()), id: "") { _ in }).makeContentView() }

    func show(_ content: AnyView, id: String) {
        view.configuration = Self.hosting(Self.measured(content, id: id) { [weak self] in self?.heightChanged(id, $0) })
    }

    func height(width: CGFloat) -> CGFloat {
        view.systemLayoutSizeFitting(.init(width: width, height: UIView.layoutFittingCompressedSize.height),
                                     withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
    }

    /// A content view accepts only the configuration type it was made with.
    private static func hosting(_ content: AnyView) -> some UIContentConfiguration {
        UIHostingConfiguration { content }.margins(.all, 0).minSize(height: 0)
    }
}
#endif
