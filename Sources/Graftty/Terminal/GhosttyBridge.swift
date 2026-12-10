import AppKit
import Foundation
import GhosttyKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

// MARK: - GhosttyConfig

/// Swift wrapper around `ghostty_config_t`.
///
/// Lifecycle: `ghostty_config_new` -> load defaults -> finalize -> hand to `GhosttyApp`.
/// `ghostty_app_new` takes ownership of the config on success, so this wrapper only frees
/// the config if ownership was never transferred.
final class GhosttyConfig {
    /// Underlying C handle (`ghostty_config_t` is `typedef void*`).
    let config: ghostty_config_t

    /// Set to `true` once ownership is transferred to a `ghostty_app_t`.
    /// Callers beyond `GhosttyBridge.swift`: `TerminalManager.reloadGhosttyConfig`
    /// sets this after `ghostty_app_update_config` takes ownership
    /// of a freshly-constructed config (TERM-9.1).
    internal var ownershipTransferred: Bool = false

    init(loadUserConfig: Bool = true) {
        // ghostty_config_new returns null only when allocation fails.
        guard let config = ghostty_config_new() else { fatalError("ghostty_config_new failed: out of memory") }
        self.config = config

        // `load_default_files` only walks the XDG paths
        // (`$XDG_CONFIG_HOME/ghostty/config`, `~/.config/ghostty/config`).
        // Most macOS Ghostty users keep their config in the Ghostty.app
        // sandbox location (`~/Library/Application Support/com.mitchellh.ghostty/config`),
        // and we want Graftty to honor that without asking the user to
        // duplicate or symlink the file. So we load the default files first,
        // then layer Ghostty-macOS's config on top — later loads override
        // earlier ones.
        if loadUserConfig {
            ghostty_config_load_default_files(config)
            Self.loadGhosttyMacOSConfigIfPresent(into: config)
            // Resolve any `config-file = …` include directives that appeared in
            // the files we just loaded. No-op if there aren't any.
            ghostty_config_load_recursive_files(config)
        }

        ghostty_config_finalize(config)
    }

    private static func loadGhosttyMacOSConfigIfPresent(into config: ghostty_config_t) {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("com.mitchellh.ghostty")
            .appendingPathComponent("config")
        guard let path = url?.path, FileManager.default.fileExists(atPath: path) else { return }
        path.withCString { ghostty_config_load_file(config, $0) }
    }

    deinit {
        if !ownershipTransferred {
            ghostty_config_free(config)
        }
    }

    /// Read a `ghostty_config_color_s` value from the config by key (e.g.
    /// "background", "foreground", "cursor-color"). Returns nil if the key
    /// is unknown or the value isn't set.
    func color(forKey key: String) -> ghostty_config_color_s? {
        var color = ghostty_config_color_s()
        let ok = key.withCString { keyPtr -> Bool in
            ghostty_config_get(config, &color, keyPtr, UInt(strlen(keyPtr)))
        }
        return ok ? color : nil
    }

    /// Read a floating-point value from the config by key (e.g.
    /// "unfocused-split-opacity"). Returns nil if the key is unknown.
    func double(forKey key: String) -> Double? {
        var value = Double.zero
        let ok = key.withCString { keyPtr -> Bool in
            ghostty_config_get(config, &value, keyPtr, UInt(strlen(keyPtr)))
        }
        return ok ? value : nil
    }
}

// MARK: - GhosttyTheme

/// Snapshot of the ghostty-config-driven theme colors we apply to Graftty's
/// app chrome (sidebar, title bar, breadcrumb) so the whole window visually
/// matches the terminal's appearance.
///
/// Wraps the cross-platform `GhosttyThemeColors` (in GrafttyProtocol) with
/// Mac-specific accessors (NSColor, NSAppearance, unfocused-split dimming).
/// Mobile parses the same `GhosttyThemeColors` from the resolved config text.
struct GhosttyTheme: Equatable {
    /// Convenience alias so existing call sites (`GhosttyTheme.RGB`) keep compiling.
    typealias RGB = GhosttyThemeColors.RGB

    let core: GhosttyThemeColors
    var unfocusedSplitFillRGB: RGB { core.unfocusedSplitFillRGB }
    var unfocusedSplitOpacity: Double { core.unfocusedSplitOpacity }

    var backgroundRGB: RGB { core.backgroundRGB }
    var foregroundRGB: RGB { core.foregroundRGB }

    var background: Color { core.background }
    var foreground: Color { core.foreground }
    var sidebarBackground: Color { core.sidebarBackground }

    /// Share one opaque highlight between selected worktrees and their reports.
    var highlightedWorktreeBackgroundNSColor: NSColor {
        let base = core.sidebarBackgroundRGB
        let foreground = core.foregroundRGB
        return NSColor(srgbRed: base.r * 0.84 + foreground.r * 0.16,
                       green: base.g * 0.84 + foreground.g * 0.16,
                       blue: base.b * 0.84 + foreground.b * 0.16, alpha: 1)
    }
    var highlightedWorktreeBackground: Color { Color(nsColor: highlightedWorktreeBackgroundNSColor) }

    var isDark: Bool { core.isDark }

    // Sidebar text-color accessors live on the shared core type so the iPad
    // sidebar can read them too; forward here for natural call-site reads.
    func sidebarPrimaryText(isActive: Bool) -> Color {
        core.sidebarPrimaryText(isActive: isActive)
    }
    var sidebarStaleText: Color { core.sidebarStaleText }
    var sidebarSecondaryText: Color { core.sidebarSecondaryText }
    var sidebarDimIcon: Color { core.sidebarDimIcon }
    var sidebarChevron: Color { core.sidebarChevron }
    func paneArrow(isFocusedPane: Bool, isActiveWorktree: Bool) -> Color {
        core.paneArrow(isFocusedPane: isFocusedPane, isActiveWorktree: isActiveWorktree)
    }
    func paneTitle(isFocusedPane: Bool, isActiveWorktree: Bool, hasTitle: Bool) -> Color {
        core.paneTitle(
            isFocusedPane: isFocusedPane,
            isActiveWorktree: isActiveWorktree,
            hasTitle: hasTitle
        )
    }

    var unfocusedSplitFill: Color { core.unfocusedSplitFill }

    /// NSColor version of the background, used to tint the NSWindow so the
    /// title-bar area doesn't render as system white behind `.hiddenTitleBar`.
    var backgroundNSColor: NSColor {
        NSColor(
            srgbRed: core.backgroundRGB.r,
            green: core.backgroundRGB.g,
            blue: core.backgroundRGB.b,
            alpha: 1
        )
    }

    /// Ghostty-style unfocused split dimming. Ghostty's config value is the
    /// resulting content opacity, so the overlay alpha is the inverse.
    func paneFocusDimmingStyle(isUnfocused: Bool) -> PaneFocusDimmingStyle {
        return PaneFocusDimmingStyle(
            isUnfocused: isUnfocused,
            contentOpacity: unfocusedSplitOpacity
        )
    }

    /// NSAppearance matching the theme's light/dark-ness. Applied to the
    /// host NSWindow so system-rendered chrome (traffic lights, sidebar
    /// toggle icon, context menus, alert dialogs) picks the right
    /// contrast.
    var nsAppearance: NSAppearance? {
        NSAppearance(named: core.isDark ? .darkAqua : .aqua)
    }

    /// Fallback theme used when ghostty config is unavailable or doesn't
    /// specify background/foreground. Matches macOS dark-mode defaults so
    /// things don't look broken.
    static let fallback = GhosttyTheme(
        core: .fallback
    )

    /// Read theme colors from a `GhosttyConfig`. Missing keys fall back to
    /// `.fallback` component-wise.
    init(config: GhosttyConfig, portableConfig: String = GhosttyConfigReader.portableConfig()) {
        let backgroundRGB = config.color(forKey: "background").map(Self.toRGB)
            ?? GhosttyThemeColors.fallback.backgroundRGB
        let foregroundRGB = config.color(forKey: "foreground").map(Self.toRGB)
            ?? GhosttyThemeColors.fallback.foregroundRGB
        let unfocusedSplitFillRGB = config.color(forKey: "unfocused-split-fill").map(Self.toRGB)
            ?? backgroundRGB
        let unfocusedSplitOpacity = config.double(forKey: "unfocused-split-opacity")
            ?? Self.fallback.unfocusedSplitOpacity

        self.init(
            core: GhosttyThemeColors(
                backgroundRGB: backgroundRGB,
                foregroundRGB: foregroundRGB,
                unfocusedSplitFillRGB: unfocusedSplitFillRGB,
                unfocusedSplitOpacity: unfocusedSplitOpacity,
                ansiPalette: Dictionary(uniqueKeysWithValues: GhosttyPresentationConfig.palette(config: config.config)
                    .prefix(16).enumerated().map { ($0.offset, Self.toRGB($0.element)) }),
                font: GhosttyFontOptions(parsingConfigText: portableConfig,
                                         resolvedSize: GhosttyPresentationConfig.fontSize(config: config.config))
            )
        )
    }

    /// Designated initializer. The cross-platform core carries Ghostty's
    /// split-focus appearance so Mac and iPad render the same treatment.
    init(core: GhosttyThemeColors) {
        self.core = core
    }

    /// Convenience initializer preserving the old `(backgroundRGB:foregroundRGB:…)` call shape
    /// so existing tests and internal callers compile without changes.
    init(
        backgroundRGB: RGB,
        foregroundRGB: RGB,
        unfocusedSplitFillRGB: RGB? = nil,
        unfocusedSplitOpacity: Double = 0.7
    ) {
        self.init(
            core: GhosttyThemeColors(
                backgroundRGB: backgroundRGB,
                foregroundRGB: foregroundRGB,
                unfocusedSplitFillRGB: unfocusedSplitFillRGB,
                unfocusedSplitOpacity: unfocusedSplitOpacity
            )
        )
    }

    private static func toRGB(_ c: ghostty_config_color_s) -> RGB {
        RGB(
            r: Double(c.r) / 255.0,
            g: Double(c.g) / 255.0,
            b: Double(c.b) / 255.0
        )
    }

}

// MARK: - GhosttyApp

/// Swift wrapper around `ghostty_app_t`.
///
/// # Threading
/// libghostty may invoke the wakeup callback from any thread. We
/// post `Notification.Name.ghosttyWakeup`. GhosttyWakeupBridge always defers `tick()` to
/// avoid reentering libghostty while the posting stack holds its renderer mutex.
/// The action callback may also fire from any thread; the supplied `actionHandler`
/// must be thread-safe. Action pointers borrow renderer memory for the callback
/// duration; copy consumed payloads and capture a stable target before deferring.
/// TerminalManager uses GhosttyActionBridge for that handoff.
final class GhosttyApp {
    /// Underlying `ghostty_app_t` handle (opaque pointer).
    let app: ghostty_app_t

    /// Theme snapshot read from the ghostty config at init time. Used by the
    /// app chrome (sidebar, breadcrumb, title area) so the whole window
    /// matches the terminal's visual theme.
    let theme: GhosttyTheme

    /// Retained so the config outlives any internal references. `GhosttyApp` owns the
    /// config from the C side's perspective once `ghostty_app_new` succeeds.
    private let config: GhosttyConfig

    /// Backing storage for the runtime config struct. libghostty copies this at
    /// `ghostty_app_new` time, but we keep it alive defensively for the app's lifetime.
    private var runtimeConfig: ghostty_runtime_config_s

    /// Raw pointer to the retained `ActionHandlerBox`; released in `deinit`.
    private let handlerBoxPointer: UnsafeMutableRawPointer

    /// Creates a new ghostty app.
    /// - Parameters:
    ///   - config: A finalized `GhosttyConfig`. Ownership is transferred to the app on success.
    ///   - actionHandler: Invoked when libghostty emits an action. May fire from any thread.
    ///     The return value is forwarded as the C callback's return value.
    init(config: GhosttyConfig, actionHandler: @escaping (ghostty_target_s, ghostty_action_s) -> Bool) {
        // Read theme BEFORE ghostty_app_new transfers config ownership.
        self.theme = GhosttyTheme(config: config)

        self.config = config

        let handlerBox = ActionHandlerBox(handler: actionHandler)
        let handlerPtr = Unmanaged.passRetained(handlerBox).toOpaque()
        self.handlerBoxPointer = handlerPtr

        // libghostty calls these unconditionally, so each slot holds a C callback;
        // confirmation requests are explicitly denied.
        let wakeupCallback: ghostty_runtime_wakeup_cb = { _ in
            NotificationCenter.default.post(name: .ghosttyWakeup, object: nil)
        }

        let actionCallback: ghostty_runtime_action_cb = { appHandle, target, action -> Bool in
            // Recover the Swift handler. libghostty's action_cb signature has no `userdata`
            // parameter, so we retrieve it from the app via `ghostty_app_userdata`, which
            // returns the `userdata` field we set on the runtime config.
            guard let userdata = ghostty_app_userdata(appHandle) else {
                return false
            }
            let box = Unmanaged<ActionHandlerBox>.fromOpaque(userdata).takeUnretainedValue()
            return box.handler(target, action)
        }

        let readClipboardCallback: ghostty_runtime_read_clipboard_cb = { userdata, clipboardEnum, state, mimes, count, includesAvailableTypes in
            let listOnly = count == 0 && includesAvailableTypes
            // Kitty paste events begin with a type-list request.
            let userPaste = GhosttyClipboardRead.isUserInput
            guard let pasteboard = pasteboardForClipboard(clipboardEnum),
                  let userdata,
                  GhosttyClipboardRead.accepts(mimes, count: count, listOnly: listOnly)
            else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
            let box = Unmanaged<SurfaceUserdataBox>.fromOpaque(userdata).takeUnretainedValue()
            guard let requestID = box.registerClipboardRequest(state) else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
            let terminalID = box.terminalID
            let manager = box.terminalManager
            DispatchQueue.main.async {
                guard let handle = manager?.handle(for: terminalID), handle.ownsUserdata(box) else { return }
                let clipboardVersion = pasteboard.changeCount
                let complete: @MainActor (Bool) -> Void = { [weak handle] permitted in
                    guard let handle, let state = box.takeClipboardRequest(requestID) else { return }
                    guard permitted, pasteboard.changeCount == clipboardVersion,
                          (!userPaste && listOnly) || (handle.view as? SurfaceNSView)?.isReadonly != true else {
                        ghostty_surface_deny_clipboard_request(handle.surface, state)
                        return
                    }
                    GhosttyClipboardRead.complete(
                        requestedMIMECount: count, includesAvailableTypes: includesAvailableTypes,
                        pasteboard: pasteboard,
                        reclaimControl: { }
                    ) { completion in
                        if userPaste { (handle.view as? SurfaceNSView)?.agentCompletion.invalidateBoundary() }
                        ghostty_surface_complete_clipboard_request(handle.surface, completion, state)
                    }
                }
                if userPaste { handle.prepareClipboardPaste(complete) }
                else { complete(true) }
            }
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }

        let confirmReadClipboardCallback: ghostty_runtime_confirm_read_clipboard_cb = { userdata, _, state, _ in
            guard let userdata else { return }
            let box = Unmanaged<SurfaceUserdataBox>.fromOpaque(userdata).takeUnretainedValue()
            guard let requestID = box.registerClipboardRequest(state) else { return }
            DispatchQueue.main.async {
                guard let handle = box.terminalManager?.handle(for: box.terminalID), handle.ownsUserdata(box),
                      let state = box.takeClipboardRequest(requestID) else { return }
                ghostty_surface_deny_clipboard_request(handle.surface, state)
            }
        }
        let writeClipboardCallback: ghostty_runtime_write_clipboard_cb = { userdata, clipboardEnum, content, count, confirm in
            guard !confirm else { return }
            // libghostty hands us an array of `{mime, data}` pairs; we
            // currently honor the plain-text entry (UTF-8 in `data`) and
            // ignore other mime types. `count` is the array length.
            guard count > 0, let pasteboard = pasteboardForClipboard(clipboardEnum) else { return }
            var plainText: String?
            for i in 0..<Int(count) {
                let entry = content[i]
                // Clipboard payloads are length-based; preserve embedded NULs
                // and ignore formats other than UTF-8 plain text.
                guard String(cString: entry.mime) == "text/plain" else { continue }
                plainText = String(decoding: UnsafeRawBufferPointer(start: entry.data, count: entry.len), as: UTF8.self)
                break
            }
            guard let text = plainText else { return }
            let box = userdata.map {
                Unmanaged<SurfaceUserdataBox>.fromOpaque($0).takeUnretainedValue()
            }
            let terminalID = box?.terminalID
            let manager = box?.terminalManager
            DispatchQueue.main.async {
                let copiedText: String
                if let terminalID, let handle = manager?.handle(for: terminalID) {
                    copiedText = TerminalCopyText.cleanSelectionCopy(text, surface: handle.surface)
                } else {
                    copiedText = text
                }
                pasteboard.clearContents()
                pasteboard.setString(copiedText, forType: .string)
            }
        }
        let closeSurfaceCallback: ghostty_runtime_close_surface_cb = { userdata, _ in
            // libghostty passes the *surface's* userdata here (set via
            // `ghostty_surface_config_s.userdata`). That's our
            // `SurfaceUserdataBox` — recover it, read the terminalID, and
            // ask the TerminalManager to tear down the pane.
            //
            // The callback may fire from any thread and is invoked while
            // libghostty is unwinding the surface — we must NOT call
            // `ghostty_surface_free` synchronously. Hop to main and defer
            // the actual destruction through `onSurfaceClosed`.
            guard let userdata else { return }
            let box = Unmanaged<SurfaceUserdataBox>.fromOpaque(userdata).takeUnretainedValue()
            let manager = box.terminalManager
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    manager?.receiveSurfaceClosed(box)
                }
            }
        }

        // ghostty.h requires every callback except close_surface_cb.
        let rtConfig = ghostty_runtime_config_s(
            userdata: handlerPtr,
            supports_selection_clipboard: false,
            wakeup_cb: wakeupCallback,
            action_cb: actionCallback,
            read_clipboard_cb: readClipboardCallback,
            confirm_read_clipboard_cb: confirmReadClipboardCallback,
            write_clipboard_cb: writeClipboardCallback,
            close_surface_cb: closeSurfaceCallback
        )
        self.runtimeConfig = rtConfig

        guard let newApp = ghostty_app_new(&self.runtimeConfig, config.config) else {
            Unmanaged<ActionHandlerBox>.fromOpaque(handlerPtr).release()
            fatalError("ghostty_app_new returned null")
        }
        self.app = newApp
        config.ownershipTransferred = true
    }

    deinit {
        ghostty_app_free(app)
        // Release the handler box after the app is freed so libghostty can't invoke callbacks
        // against a released box.
        Unmanaged<ActionHandlerBox>.fromOpaque(handlerBoxPointer).release()
    }

    /// Advance the ghostty event loop. Call on the main thread in response to a
    /// `ghosttyWakeup` notification.
    func tick() {
        ghostty_app_tick(app)
    }

}

/// Adapts desktop text paste and type-list queries to the length-based clipboard ABI.
enum GhosttyClipboardRead {
    private static let userInputKey = "net.graftty.clipboard-user-input"

    // Ghostty starts explicit paste synchronously inside the key or binding
    // call. OSC reads enter through the app mailbox with no such scope.
    static var isUserInput: Bool { Thread.current.threadDictionary[userInputKey] != nil }

    static func withUserInput<T>(_ body: () -> T) -> T {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[userInputKey]
        dictionary[userInputKey] = true
        defer { dictionary[userInputKey] = previous }
        return body()
    }

    static func accepts(_ mimes: UnsafePointer<UnsafePointer<CChar>>?, count: Int, listOnly: Bool) -> Bool {
        if listOnly { return true }
        guard let mimes, count > 0 else { return false }
        return UnsafeBufferPointer(start: mimes, count: count).contains { String(cString: $0) == "text/plain" }
    }

    static func complete(
        requestedMIMECount: Int, includesAvailableTypes: Bool,
        pasteboard: NSPasteboard, reclaimControl: () -> Void,
        _ body: (UnsafePointer<ghostty_clipboard_complete_s>) -> Void
    ) {
        let listOnly = requestedMIMECount == 0 && includesAvailableTypes
        if !listOnly { reclaimControl() }
        let text = listOnly ? "" : (pasteboard.string(forType: .string) ?? "")
        let hasText = !listOnly || pasteboard.availableType(from: [.string]) != nil
        "text/plain".withCString { mime in
            text.withCString { data in
                var content = ghostty_clipboard_content_s(mime: mime, data: data, len: text.utf8.count)
                withUnsafePointer(to: &content) { contents in
                    let types: [UnsafePointer<CChar>] = hasText ? [mime] : []
                    types.withUnsafeBufferPointer { available in
                        var completion = ghostty_clipboard_complete_s(
                            contents: listOnly ? nil : contents, contents_len: listOnly ? 0 : 1,
                            available: available.baseAddress, available_len: available.count,
                            confirmed: false, remember: false
                        )
                        withUnsafePointer(to: &completion, body)
                    }
                }
            }
        }
    }
}

/// Pick the NSPasteboard that matches the libghostty clipboard enum.
/// Declared at file scope so it can be called from the C-ABI runtime
/// callbacks (closures used as C function pointers can't reference
/// `Self` or capture instance state).
///
/// Graftty on macOS does not expose a separate selection clipboard
/// (`supports_selection_clipboard = false`). Ghostty's macOS default
/// `copy-on-select = primary` still invokes `write_clipboard_cb` with
/// `GHOSTTY_CLIPBOARD_SELECTION`, so only `GHOSTTY_CLIPBOARD_STANDARD`
/// maps to `NSPasteboard.general`.
func pasteboardForClipboard(_ clipboardEnum: ghostty_clipboard_e) -> NSPasteboard? {
    clipboardEnum == GHOSTTY_CLIPBOARD_STANDARD ? .general : nil
}

// MARK: - Action trampoline

/// Box carrying a Swift closure across the C ABI via `Unmanaged`.
private final class ActionHandlerBox {
    let handler: (ghostty_target_s, ghostty_action_s) -> Bool
    init(handler: @escaping (ghostty_target_s, ghostty_action_s) -> Bool) {
        self.handler = handler
    }
}

/// An empty, NULL-terminated argv. libghostty keeps argv in its global state
/// after `ghostty_init` returns, so the vector lives for the whole process.
private let emptyGhosttyArgv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> = {
    let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
    argv.initialize(to: nil)
    return argv
}()

/// Calls `ghostty_init` without command-line arguments. ghostty.h requires a
/// valid argv array even when argc is zero.
func ghosttyInitWithoutArguments() -> Int32 {
    ghostty_init(0, emptyGhosttyArgv)
}
