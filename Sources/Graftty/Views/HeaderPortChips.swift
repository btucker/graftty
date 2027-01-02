import AppKit
import SwiftUI
import GrafttyKit
import GrafttyProtocol

/// The ports the selected worktree's panes listen on, one chip per port.
struct HeaderPortChips: Equatable {
    struct Entry: Equatable {
        let binding: PortBinding
        /// The pane that owns it, needed to forward a remote port.
        let session: String?
    }

    static let visibleLimit = 2
    let visible: [Entry]
    let overflow: [Entry]
    var all: [Entry] { visible + overflow }

    init(entries: [Entry]) {
        var seen: Set<UInt16> = []
        let unique = entries.sorted { $0.binding.port < $1.binding.port }.filter { seen.insert($0.binding.port).inserted }
        visible = Array(unique.prefix(Self.visibleLimit))
        overflow = Array(unique.dropFirst(Self.visibleLimit))
    }
}

struct HeaderPortChipsView: View {
    let chips: HeaderPortChips
    let theme: GhosttyTheme
    /// Nil opens a local port directly, as `PortChip` does by default.
    let onOpen: ((HeaderPortChips.Entry) -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(chips.visible, id: \.binding.port) { entry in
                PortChip(binding: entry.binding, theme: theme, onOpen: onOpen.map { open in { open(entry) } })
            }
            if !chips.overflow.isEmpty {
                Menu("+\(chips.overflow.count)") { HeaderPortMenuItems(entries: chips.overflow, onOpen: onOpen) }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .font(.system(size: 10.5, weight: .medium))
            }
        }
        .fixedSize()
    }
}

/// One chip that stands for the ports, and for the pull request when that has no room of its own.
struct HeaderFoldedChip: View {
    let menu: HeaderChipMenu
    let theme: GhosttyTheme
    var iconOnly = false

    var body: some View {
        Menu { menu } label: {
            PortChipLabel(iconName: menu.ports.isEmpty ? "arrow.triangle.pull" : "personalhotspot",
                          text: iconOnly || menu.ports.isEmpty ? nil : "\(menu.ports.count)", theme: theme)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(menu.summary)
        .accessibilityLabel(menu.summary)
        .accessibilityIdentifier("header.chips.folded")
        .fixedSize()
    }
}

/// The folded chip's menu: the pull request it holds, then the ports.
struct HeaderChipMenu: View {
    var prInfo: PRInfo? = nil
    var onRefreshPR: () -> Void = {}
    let ports: [HeaderPortChips.Entry]
    let onOpenPort: ((HeaderPortChips.Entry) -> Void)?
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var copy: (String) -> Void = Pasteboard.copy

    var summary: String {
        [prInfo.map { "Pull request \($0.number)" }, ports.isEmpty ? nil : ports.count == 1 ? "1 port" : "\(ports.count) ports"]
            .compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        if let prInfo {
            Button { openURL(prInfo.url) } label: { Text(verbatim: "Open #\(prInfo.number)") }
            PRMenuItems(info: prInfo, onRefresh: onRefreshPR, copy: copy)
            if !ports.isEmpty { Divider() }
        }
        HeaderPortMenuItems(entries: ports, onOpen: onOpenPort, openURL: openURL)
    }
}

/// Ports in a menu. Choosing one does what clicking its chip does.
struct HeaderPortMenuItems: View {
    let entries: [HeaderPortChips.Entry]
    let onOpen: ((HeaderPortChips.Entry) -> Void)?
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    var body: some View {
        ForEach(entries, id: \.binding.port) { entry in
            Button(PortChip.label(for: entry.binding)) {
                if let onOpen { onOpen(entry) }
                else if let url = PortChip.url(for: entry.binding) { openURL(url) }
            }
        }
    }
}
