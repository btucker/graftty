import GrafttyProtocol
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// What opens from the message box: choices to pick from, over the conversation on the Mac and in a sheet on iPhone.
struct MessageBoxMenu: Equatable {
    enum Kind: Hashable { case add, commands, mode, model, context }

    enum Action: Equatable {
        case set(SentState.Setting, String)
        case command(AgentChatCommand)
        /// Sends it without the draft.
        case send(AgentChatCommand)
        case terminal, files, photos, commands
    }

    struct Row: Equatable {
        let title: String
        var about: String?
        /// Nil for a row that acts and is not one of several choices.
        var isPicked: Bool?
        var trailing: String?
        let action: Action
    }

    struct Section: Equatable {
        var title: String?
        let rows: [Row]
    }

    let title: String
    var sections: [Section]
    var meter: Double?
    var text: String?
    var note: String?
    var button: Row?

    var rows: [Row] { sections.flatMap(\.rows) + (button.map { [$0] } ?? []) }

    static func add(hasCommands: Bool, isPhone: Bool) -> Self {
        let files: [Row] = isPhone ? [.init(title: "Photos", action: .photos), .init(title: "Files", action: .files)]
            : [.init(title: "Files and images", about: "You can also paste or drop them here", action: .files)]
        return .init(title: "Add", sections: [.init(rows: files + (hasCommands ? [.init(title: "Commands and skills", trailing: "/", action: .commands)] : []))])
    }
}

struct MessageBoxMenuContent: View {
    let menu: MessageBoxMenu
    /// The row that Return picks.
    let highlighted: Int?
    let style: MessageBoxStyle
    /// A sheet shows the menu's title itself.
    var isInSheet = false
    let pick: (MessageBoxMenu.Action) -> Void

    private var title: ConversationMetrics.TextSize { style.isPhone ? style.metrics.panelTitle : style.metrics.small }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(menu.sections.indices, id: \.self) { index in
                let section = menu.sections[index], before = menu.sections[..<index].reduce(0) { $0 + $1.rows.count }
                if let words = section.title, !isInSheet || index > 0 {
                    Text(words).conversationText(title, weight: ConversationMetrics.strong).foregroundStyle(style.palette.text)
                        .padding(.horizontal, style.titleInset).padding(.bottom, style.titleSpace).padding(.top, style.sectionSpace)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(section.rows.indices, id: \.self) { row in
                    MessageBoxMenuRow(row: section.rows[row], isHighlighted: highlighted == before + row, style: style) { pick(section.rows[row].action) }
                        .id(before + row)
                }
            }
            if let used = menu.meter { meter(used) }
            if let text = menu.text { small(text).foregroundStyle(style.palette.text) }
            if let note = menu.note { small(note).foregroundStyle(style.palette.quiet) }
            if let button = menu.button {
                MessageBoxOutlinedButton(title: button.title, style: style, isQuiet: true) { pick(button.action) }
                    .frame(maxWidth: .infinity, alignment: style.isPhone ? .leading : .trailing).padding(.top, style.choiceGap)
                    .accessibilityIdentifier("conversation.box.menu.button")
            }
        }
        .padding(style.menuInsets)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func small(_ text: String) -> some View {
        Text(text).conversationText(style.metrics.small).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, style.titleInset).padding(.top, style.titleSpace)
    }

    private func meter(_ used: Double) -> some View {
        GeometryReader { geometry in
            Capsule().fill(style.isPhone ? style.palette.selected : style.theme.background)
                .overlay(alignment: .leading) { Capsule().fill(style.palette.quiet).frame(width: geometry.size.width * min(max(used, 0), 1)) }
        }
        .frame(height: style.meter)
        .padding(.horizontal, style.titleInset).padding(.top, style.menuSpace)
        .accessibilityHidden(true)
    }
}

private struct MessageBoxMenuRow: View {
    let row: MessageBoxMenu.Row
    let isHighlighted: Bool
    let style: MessageBoxStyle
    let action: () -> Void
    @State private var isHovered = false

    private var isPlainPhone: Bool { style.isPhone && row.isPicked == nil }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: style.metrics.choiceRadius, style: .circular)
        Button(action: action) {
            HStack(alignment: .top, spacing: style.choiceGap) {
                if let isPicked = row.isPicked { mark(isPicked).padding(.top, 2) }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: style.choiceGap) {
                        Text(row.title).conversationText(style.metrics.body, weight: ConversationMetrics.strong).foregroundStyle(style.palette.text)
                        if let trailing = row.trailing {
                            Spacer(minLength: 0)
                            Text(trailing).conversationText(style.metrics.small).foregroundStyle(style.palette.yours).fixedSize()
                        }
                    }
                    if let about = row.about, !about.isEmpty { Text(about).conversationText(style.metrics.small).foregroundStyle(style.palette.quiet).lineLimit(3) }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: isPlainPhone ? style.target - style.plainInsets.top * 2 : max(0, style.choiceMinimumHeight - style.choiceInsets.top * 2), alignment: .leading)
            .padding(isPlainPhone ? style.plainInsets : style.choiceInsets)
            .background(row.isPicked == true ? style.theme.background : isHovered ? style.palette.selected.opacity(0.4) : .clear, in: shape)
            .overlay { if row.isPicked == true { shape.strokeBorder(style.palette.yours, lineWidth: style.border) } }
            .overlay { if isHighlighted { shape.inset(by: -1).stroke(style.palette.text, lineWidth: 2) } }
            .overlay(alignment: .bottom) { if isPlainPhone { Rectangle().fill(style.palette.hairline).frame(height: ConversationMetrics.hairline) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(MessageBoxPressStyle(style: style))
        .onHover { isHovered = $0 && !style.isPhone }
        .accessibilityAddTraits(row.isPicked == true ? .isSelected : [])
        .accessibilityIdentifier("conversation.box.menu.\(row.title)")
    }

    private func mark(_ isPicked: Bool) -> some View {
        Circle().fill(isPicked ? style.palette.sunk : .clear)
            .overlay { Circle().strokeBorder(isPicked ? style.palette.yours : style.palette.quiet, lineWidth: isPicked ? style.pickedMarkLine : style.markLine) }
            .frame(width: style.mark, height: style.mark)
            .accessibilityHidden(true)
    }
}

/// The menu over the conversation. It scrolls when it is taller than the space above the box.
struct MessageBoxMenuCard: View {
    let menu: MessageBoxMenu
    let highlighted: Int?
    let style: MessageBoxStyle
    let maximumHeight: CGFloat
    let pick: (MessageBoxMenu.Action) -> Void
    @State private var height: CGFloat = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: style.menuRadius, style: .circular)
        ScrollViewReader { scroll in
            ScrollView {
                MessageBoxMenuContent(menu: menu, highlighted: highlighted, style: style, pick: pick)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: highlighted) { if let highlighted { scroll.scrollTo(highlighted) } }
        }
        .frame(height: min(height, maximumHeight))
        .background(style.palette.raised, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(style.palette.text.opacity(0.25), lineWidth: style.border).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(menu.title)
        .accessibilityIdentifier("conversation.box.menu")
    }
}

/// The same menu in a sheet, with its title and Done.
struct MessageBoxMenuSheet: View {
    let menu: MessageBoxMenu
    let style: MessageBoxStyle
    let pick: (MessageBoxMenu.Action) -> Void
    let close: () -> Void
    @State private var height: CGFloat?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack {
                    Text(menu.title).conversationText(style.metrics.panelTitle, weight: ConversationMetrics.strong).foregroundStyle(style.palette.text).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Done", action: close).conversationText(style.metrics.body).foregroundStyle(style.palette.yours)
                        .frame(minHeight: style.target).contentShape(Rectangle()).buttonStyle(MessageBoxPressStyle(style: style))
                }
                .padding(.horizontal, style.menuInsets.leading).padding(.top, style.pillPadding).padding(.bottom, style.menuSpace)
                MessageBoxMenuContent(menu: menu, highlighted: nil, style: style, isInSheet: true, pick: pick)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(height ?? style.sheetStartHeight)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(style.metrics.questionRadius)
        .presentationBackground(style.palette.raised)
    }
}

#if os(macOS)
/// Closes the menu on a click outside it, and lets the click do what it would.
struct MessageBoxOutsideClick: NSViewRepresentable {
    /// From the top left of the menu, whose size comes with it.
    let isInside: (CGPoint, CGSize) -> Bool
    let close: () -> Void

    final class Watcher: NSView {
        var isInside: (CGPoint, CGSize) -> Bool = { _, _ in true }
        var close: () -> Void = {}
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if let self, event.window !== self.window || !self.isInside(self.convert(event.locationInWindow, from: nil), self.bounds.size) { self.close() }
                return event
            }
        }

        func stop() {
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> Watcher { Watcher() }

    func updateNSView(_ view: Watcher, context: Context) {
        view.isInside = isInside
        view.close = close
    }

    static func dismantleNSView(_ view: Watcher, coordinator: ()) { view.stop() }
}
#endif
