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
    /// One chip with a count stands for two or more ports.
    var folded = false
    /// Nil opens a local port directly, as `PortChip` does by default.
    let onOpen: ((HeaderPortChips.Entry) -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            if folded, chips.all.count > 1 {
                foldedChip
            } else {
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
        }
        .fixedSize()
    }

    private var foldedChip: some View {
        Menu {
            HeaderPortMenuItems(entries: chips.all, onOpen: onOpen)
        } label: {
            PortChipLabel(iconName: "personalhotspot", text: "\(chips.all.count)", theme: theme)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Show the \(chips.all.count) ports")
        .accessibilityLabel("\(chips.all.count) ports")
        .accessibilityIdentifier("header.ports.folded")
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
