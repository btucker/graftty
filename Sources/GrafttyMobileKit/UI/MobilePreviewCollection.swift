#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import QuickLook
import SwiftUI

struct MobilePreviewCollection: View {
    let urls: [URL]
    let snapshot: (any Sendable)?
    let theme: GhosttyThemeColors
    var host: Host?
    var worktree: String?
    var pins: [ChatPreviewPin] = []
    var focusAgent: ((String) -> Void)?
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    let dismiss: () -> Void
    @State private var selection = 0

    static func canPreview(_ url: URL) -> Bool {
        WorktreePreviewItem.webURL(url.absoluteString) != nil || SelectableFilePreview.rendersRichText(url) || QLPreviewController.canPreview(url as NSURL)
    }

    var body: some View {
        if urls.contains(where: { !$0.isFileURL || SelectableFilePreview.rendersRichText($0) }) {
            let url = urls[min(selection, urls.count - 1)]
            NavigationStack {
                TabView(selection: $selection) {
                    ForEach(urls.indices, id: \.self) { index in
                        Group {
                            if urls[index].isFileURL {
                                NativeFilePreview(url: urls[index], collectionTheme: theme, pins: pins, focusAgent: focusAgent)
                            } else if let host, let coordinator, let worktree {
                                HostBrowserView(url: urls[index], host: host, coordinator: coordinator, previewWorktree: worktree)
                            } else { Text("The paired host is unavailable.") }
                        }.id(urls[index]).tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .navigationTitle(url.isFileURL ? url.lastPathComponent : url.absoluteString)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done", action: dismiss) }
                    if urls.count > 1 {
                        ToolbarItem(placement: .principal) {
                            Picker("Preview file", selection: $selection) {
                                ForEach(urls.indices, id: \.self) { Text(urls[$0].isFileURL ? urls[$0].lastPathComponent : urls[$0].absoluteString).tag($0) }
                            }
                            .pickerStyle(.menu)
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: SharedPreviewFile(url: url, snapshot: snapshot),
                                  preview: SharePreview(url.lastPathComponent))
                    }
                }
            }
            .onChange(of: urls.count) { _, count in selection = min(selection, max(0, count - 1)) }
        } else {
            NativeImagePreview(urls: urls, dismiss: dismiss)
        }
    }
}

/// The share provider can request the URL after a live revision replaces the displayed file.
private struct SharedPreviewFile: Transferable {
    let url: URL
    let snapshot: (any Sendable)?

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.url)
    }
}
#endif
