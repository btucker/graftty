import AppKit
import GrafttyProtocol
import SwiftUI

/// Shared layout constants for the macOS Settings window so every tab keeps a
/// stable, Apple HIG-proportioned width while sizing vertically to fit its
/// content without scrolling whenever vertical screen space allows.
enum SettingsLayout {
    static let paneWidth: CGFloat = 580
    /// Minimum vertical margin kept between the Settings window and the
    /// screen's visible frame (menu bar / Dock) before enabling scrolling.
    static let screenVerticalMargin: CGFloat = 48
    /// Floor so an empty or unmeasured pane never collapses awkwardly.
    static let minimumHeight: CGFloat = 200
    /// Fallback chrome height (titlebar + toolbar tabs) before the window is measured.
    static let defaultChromeHeight: CGFloat = 84
    /// Fallback screen height when `NSScreen.main` is unavailable.
    static let defaultScreenHeight: CGFloat = 900

    /// Computes the target content height for a Settings pane: fits the full
    /// content height (rounded up to avoid sub-pixel micro-scrolling) when it
    /// fits within the screen's visible frame, or caps to available vertical
    /// real estate so the Form scrolls only when needed.
    static func fittedHeight(
        contentHeight: CGFloat,
        screenVisibleHeight: CGFloat,
        windowChromeHeight: CGFloat
    ) -> CGFloat {
        let available = max(
            minimumHeight,
            floor(screenVisibleHeight - windowChromeHeight - screenVerticalMargin)
        )
        let needed = max(minimumHeight, ceil(contentHeight) + 1)
        return min(needed, available)
    }

    /// Computes a new `NSWindow` frame that adopts `contentHeight` while
    /// pinning the window's top edge in place and clamping vertically within
    /// `visibleFrame` so the window never extends behind the Dock or menu bar.
    static func windowFrame(
        currentFrame: CGRect,
        contentHeight: CGFloat,
        chromeHeight: CGFloat,
        visibleFrame: CGRect
    ) -> CGRect {
        let fittedContent = fittedHeight(
            contentHeight: contentHeight,
            screenVisibleHeight: visibleFrame.height,
            windowChromeHeight: chromeHeight
        )
        let newHeight = fittedContent + chromeHeight
        var newY = currentFrame.maxY - newHeight
        let minY = visibleFrame.minY + screenVerticalMargin / 2
        if newY < minY {
            newY = minY
        }
        if newY + newHeight > visibleFrame.maxY {
            newY = max(visibleFrame.minY, visibleFrame.maxY - newHeight)
        }
        return CGRect(
            x: currentFrame.origin.x,
            y: newY,
            width: currentFrame.width,
            height: newHeight
        )
    }
}

extension View {
    /// Sizes a macOS grouped-Form Settings pane to a consistent width, keeps
    /// its content aligned to the top, disables scroll bounce when everything
    /// fits, and resizes the hosting Settings `NSWindow` vertically to fit the
    /// active tab's content without scrolling unless screen height runs out.
    func settingsPaneSizing() -> some View {
        modifier(SettingsPaneSizingModifier())
    }
}

private struct SettingsPaneSizingModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .background(SettingsScrollHeightObserver())
            .frame(width: SettingsLayout.paneWidth)
            .frame(minHeight: SettingsLayout.minimumHeight, maxHeight: .infinity, alignment: .top)
    }
}

/// Observes the enclosing grouped `Form`'s `NSScrollView` document height and
/// resizes the hosting Settings `NSWindow` (keeping its top edge pinned) so
/// each tab fits its content without scrolling unless vertical screen space
/// runs out.
private struct SettingsScrollHeightObserver: NSViewRepresentable {
    func makeNSView(context: Context) -> ObserverView {
        ObserverView()
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.scheduleMeasure()
    }

    final class ObserverView: NSView {
        private weak var observedDocumentView: NSView?
        private weak var observedWindow: NSWindow?
        private var documentObserver: NSObjectProtocol?
        private var screenObserver: NSObjectProtocol?
        private var measurePending = false
        private var hasSizedWindow = false

        deinit {
            removeObservers()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachWindowObserver()
            scheduleMeasure()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleMeasure()
        }

        func scheduleMeasure() {
            guard !measurePending else { return }
            measurePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.measurePending = false
                self.measureNow()
            }
        }

        private func removeObservers() {
            if let documentObserver {
                NotificationCenter.default.removeObserver(documentObserver)
                self.documentObserver = nil
            }
            if let screenObserver {
                NotificationCenter.default.removeObserver(screenObserver)
                self.screenObserver = nil
            }
        }

        private func attachWindowObserver() {
            if observedWindow === window { return }
            if let screenObserver {
                NotificationCenter.default.removeObserver(screenObserver)
                self.screenObserver = nil
            }
            observedWindow = window
            hasSizedWindow = false
            guard let window else { return }
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleMeasure() }
            }
        }

        private func attachDocumentObserver(_ documentView: NSView) {
            if observedDocumentView === documentView { return }
            if let documentObserver {
                NotificationCenter.default.removeObserver(documentObserver)
                self.documentObserver = nil
            }
            observedDocumentView = documentView
            documentView.postsFrameChangedNotifications = true
            documentObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: documentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleMeasure() }
            }
        }

        private func measureNow() {
            guard let window,
                  !isHiddenOrHasHiddenAncestor,
                  let scrollView = findFormScrollView(),
                  !scrollView.isHiddenOrHasHiddenAncestor,
                  let documentView = scrollView.documentView else { return }
            attachDocumentObserver(documentView)
            attachWindowObserver()
            let contentHeight = documentView.frame.height
                + scrollView.contentInsets.top
                + scrollView.contentInsets.bottom
            guard contentHeight > 0 else { return }
            let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
                ?? CGRect(x: 0, y: 0, width: 1440, height: SettingsLayout.defaultScreenHeight)
            let chromeHeight = window.frame.height > 0
                ? max(0, window.frame.height - window.contentLayoutRect.height)
                : SettingsLayout.defaultChromeHeight
            let targetFrame = SettingsLayout.windowFrame(
                currentFrame: window.frame,
                contentHeight: contentHeight,
                chromeHeight: chromeHeight,
                visibleFrame: visibleFrame
            )
            guard abs(window.frame.height - targetFrame.height) > 1.5
                    || abs(window.frame.origin.y - targetFrame.origin.y) > 1.5 else {
                hasSizedWindow = true
                return
            }
            let shouldAnimate = hasSizedWindow && window.isVisible
            hasSizedWindow = true
            window.setFrame(targetFrame, display: true, animate: shouldAnimate)
        }

        /// Walks upward to the pane's hosting container and finds the grouped
        /// `Form`'s outer `NSScrollView` (ignoring inner `TextEditor` scroll views).
        private func findFormScrollView() -> NSScrollView? {
            var ancestor: NSView? = self
            while let current = ancestor {
                if let scrollView = firstFormScrollView(in: current) {
                    return scrollView
                }
                ancestor = current.superview
            }
            return nil
        }

        private func firstFormScrollView(in root: NSView) -> NSScrollView? {
            if let scrollView = root as? NSScrollView,
               !(scrollView.documentView is NSTextView) {
                return scrollView
            }
            for subview in root.subviews {
                if let found = firstFormScrollView(in: subview) {
                    return found
                }
            }
            return nil
        }
    }
}

/// A 32×32 continuous-corner icon badge matching macOS System Settings device
/// and service rows.
struct SettingsIconBadge<Content: View>: View {
    private let tint: Color
    private let content: Content

    init(tint: Color = .secondary, @ViewBuilder content: () -> Content) {
        self.tint = tint
        self.content = content()
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary.opacity(0.6))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
            content
                .foregroundStyle(tint)
        }
        .frame(width: 32, height: 32)
    }
}

struct SettingsSymbolIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .medium))
            .symbolRenderingMode(.hierarchical)
    }
}

extension SettingsIconBadge where Content == SettingsSymbolIcon {
    init(systemName: String, tint: Color = .secondary) {
        self.init(tint: tint) {
            SettingsSymbolIcon(systemName: systemName)
        }
    }

    init(deviceKind: RemoteDeviceKind?, tint: Color = .secondary) {
        self.init(systemName: RemoteDeviceKind.hostSymbol(deviceKind), tint: tint)
    }
}

/// Crisp status dot + label used across Settings panes for live connection,
/// pairing visibility, plugin, and web server states.
struct SettingsStatusIndicator: View {
    let color: Color
    let text: String
    var font: Font = .caption
    var textStyle: Color = .secondary

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(font)
                .foregroundStyle(textStyle)
        }
    }
}

/// Subtle inset container for monospaced technical values (fingerprints,
/// manual scripts, and template editors) inside grouped macOS Forms.
struct SettingsCodeWell<Content: View>: View {
    private let padding: CGFloat
    private let content: Content

    init(padding: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
            )
    }
}

/// Borderless icon button that copies a string to the pasteboard and shows a
/// brief green checkmark confirmation.
struct SettingsCopyButton: View {
    let value: String
    var helpText: String = "Copy"
    var accessibilityText: String = "Copy"

    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            didCopy = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                didCopy = false
            }
        } label: {
            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                .foregroundStyle(didCopy ? Color.green : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .help(didCopy ? "Copied" : helpText)
        .accessibilityLabel(accessibilityText)
        .onDisappear { resetTask?.cancel() }
    }
}

/// Formatting helpers for displaying 32-byte identity fingerprints cleanly
/// without turning list rows into hex walls.
enum SettingsFingerprintFormat {
    /// First 8-character hex block (e.g. `F4B8863A`) to distinguish peers that
    /// share a display name while keeping list rows scannable.
    static func short(_ fingerprint: RemoteIdentityFingerprint) -> String {
        short(fingerprint.display)
    }

    static func short(_ display: String) -> String {
        String(display.prefix(8))
    }

    /// Formats the 8 space-separated hex blocks into two balanced lines of 4
    /// blocks for detail popovers.
    static func multiline(_ fingerprint: RemoteIdentityFingerprint) -> String {
        multiline(fingerprint.display)
    }

    static func multiline(_ display: String) -> String {
        let blocks = display.split(separator: " ")
        guard blocks.count == 8 else { return display }
        let first = blocks[0..<4].joined(separator: " ")
        let second = blocks[4..<8].joined(separator: " ")
        return "\(first)\n\(second)"
    }
}
