#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import QuickLook
import SwiftUI

struct MobilePreviewCollection: View {
    let urls: [URL]
    let snapshot: (any Sendable)?
    let theme: GhosttyThemeColors
    let dismiss: () -> Void
    @State private var selection = 0

    static func canPreview(_ url: URL) -> Bool {
        SelectableFilePreview.rendersRichText(url) || QLPreviewController.canPreview(url as NSURL)
    }

    var body: some View {
        if urls.contains(where: SelectableFilePreview.rendersRichText) {
            let url = urls[min(selection, urls.count - 1)]
            NavigationStack {
                TabView(selection: $selection) {
                    ForEach(urls.indices, id: \.self) { index in
                        NativeFilePreview(url: urls[index], collectionTheme: theme)
                            .id(urls[index])
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .navigationTitle(url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done", action: dismiss) }
                    if urls.count > 1 {
                        ToolbarItem(placement: .principal) {
                            Picker("Preview file", selection: $selection) {
                                ForEach(urls.indices, id: \.self) { Text(urls[$0].lastPathComponent).tag($0) }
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
