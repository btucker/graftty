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
    var embedded = false
    var webView: ((URL, Int) -> AnyView)?
    let dismiss: () -> Void
    @State private var selection = 0
    @State private var fullScreen = false

    static func canPreview(_ url: URL) -> Bool {
        WorktreePreviewItem.webURL(url.absoluteString) != nil || SelectableFilePreview.rendersRichText(url) || QLPreviewController.canPreview(url as NSURL)
    }

    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            page(expanded: false)
                .accessibilityHidden(fullScreen)
                .fullScreenCover(isPresented: $fullScreen) { page(expanded: true) }
        } else {
            page(expanded: false)
        }
    }

    private func page(expanded: Bool) -> some View {
        MobilePreviewPage(urls: urls, snapshot: snapshot, theme: theme, host: host, worktree: worktree,
                          pins: pins, focusAgent: focusAgent, embedded: embedded, webView: webView, dismiss: dismiss,
                          selection: $selection, expanded: expanded,
                          toggleSize: { fullScreen = !expanded })
    }
}

private struct MobilePreviewPage: View {
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    let urls: [URL]
    let snapshot: (any Sendable)?
    let theme: GhosttyThemeColors
    let host: Host?
    let worktree: String?
    let pins: [ChatPreviewPin]
    let focusAgent: ((String) -> Void)?
    let embedded: Bool
    let webView: ((URL, Int) -> AnyView)?
    let dismiss: () -> Void
    @Binding var selection: Int
    let expanded: Bool
    let toggleSize: () -> Void
    @State private var quickLook = QuickLookPosition()
    @State private var error: String?
    @State private var openingBrowser = false

    private final class QuickLookPosition {
        weak var controller: QLPreviewController?
    }

    private var index: Int { min(max(0, selection), urls.count - 1) }
    private var usesPageView: Bool {
        urls.contains { !$0.isFileURL || SelectableFilePreview.rendersRichText($0) }
    }
    private var selectedURL: URL {
        let current = quickLook.controller?.currentPreviewItemIndex ?? index
        return urls[urls.indices.contains(current) ? current : index]
    }

    var body: some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if UIDevice.current.userInterfaceIdiom == .pad, !urls.isEmpty {
                    controls
                }
            }
            .alert("Could not open preview", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
    }

    private var controls: some View {
        HStack {
            Button {
                if let current = quickLook.controller?.currentPreviewItemIndex, urls.indices.contains(current) {
                    selection = current
                }
                toggleSize()
            } label: {
                Label(expanded ? "Exit Full Screen" : "Enter Full Screen",
                      systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            Spacer()
            if urls[index].isFileURL, SelectableFilePreview.rendersHTML(urls[index]) {
                Button(action: openInBrowser) {
                    Label("Open in Browser", systemImage: "safari")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(openingBrowser)
            } else if urls[index].isFileURL {
                PreviewOpenInButton(file: { selectedURL }, snapshot: snapshot) {
                    error = "No installed app can open this file."
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 44)
            }
        }
        .padding(.horizontal)
        .background(.bar)
    }

    private func openInBrowser() {
        let url = urls[index]
        openingBrowser = true
        Task { [snapshot] in
            defer {
                withExtendedLifetime(snapshot) {}
                openingBrowser = false
            }
            do { try await PreviewBrowserHandoff.open(url) }
            catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder private var content: some View {
        if usesPageView {
            let url = urls[index]
            NavigationStack {
                TabView(selection: $selection) {
                    ForEach(urls.indices, id: \.self) { index in
                        Group {
                            if urls[index].isFileURL {
                                NativeFilePreview(url: urls[index], collectionTheme: theme, pins: pins, focusAgent: focusAgent)
                            } else if let webView {
                                webView(urls[index], index)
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
                    if !embedded {
                        ToolbarItem(placement: .cancellationAction) { Button("Done", action: dismiss) }
                    }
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
            NativeImagePreview(urls: urls, dismiss: dismiss) { controller in
                quickLook.controller = controller
                if urls.indices.contains(selection) { controller.currentPreviewItemIndex = selection }
            }
            .onChange(of: selection) { _, current in
                if urls.indices.contains(current) { quickLook.controller?.currentPreviewItemIndex = current }
            }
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
