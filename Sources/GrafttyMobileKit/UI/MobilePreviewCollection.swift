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
    @State var selection = 0
    var panel: PreviewDecisionPanel? = nil
    @State private var fullScreen = false

    static func canPreview(_ url: URL) -> Bool {
        SelectableFilePreview.rendersRichText(url) || QLPreviewController.canPreview(url as NSURL)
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

    @ViewBuilder private func page(expanded: Bool) -> some View {
        let page = MobilePreviewPage(urls: urls, snapshot: snapshot, theme: theme, dismiss: dismiss,
                                     selection: $selection, expanded: expanded, toggleSize: { fullScreen = !expanded },
                                     compactQuestion: panel?.$compact)
        if let panel { page.modifier(panel) }
        else { page }
    }
}

private struct MobilePreviewPage: View {
    let urls: [URL]
    let snapshot: (any Sendable)?
    let theme: GhosttyThemeColors
    let dismiss: () -> Void
    @Binding var selection: Int
    let expanded: Bool
    let toggleSize: () -> Void
    let compactQuestion: Binding<Bool>?
    @State private var quickLook = QuickLookPosition()
    @State private var error: String?
    @State private var openingBrowser = false

    private final class QuickLookPosition {
        weak var controller: QLPreviewController?
    }

    private var index: Int { min(max(0, selection), urls.count - 1) }
    private var usesRichText: Bool { urls.contains(where: SelectableFilePreview.rendersRichText) }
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
            if SelectableFilePreview.rendersRichText(urls[index]) { browserButton }
            if !SelectableFilePreview.rendersHTML(urls[index]) {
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

    private var browserButton: some View {
        Button(action: openInBrowser) {
            Label("Open in Browser", systemImage: "safari")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(openingBrowser)
    }

    private func openInBrowser() {
        let url = urls[index]
        openingBrowser = true
        Task { [snapshot] in
            defer {
                withExtendedLifetime(snapshot) {}
                openingBrowser = false
            }
            do { try await PreviewBrowserHandoff.open(url, theme: theme) }
            catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder private var content: some View {
        if usesRichText {
            let url = urls[index]
            NavigationStack {
                TabView(selection: $selection) {
                    ForEach(urls.indices, id: \.self) { index in
                        NativeFilePreview(url: urls[index], collectionTheme: theme, onScroll: compactQuestion.map { compact in
                            { scrolled in if selection == index { compact.wrappedValue = scrolled } }
                        })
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
                    if UIDevice.current.userInterfaceIdiom != .pad, SelectableFilePreview.rendersMarkdown(url) {
                        ToolbarItem(placement: .primaryAction) { browserButton.labelStyle(.iconOnly) }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: SharedPreviewFile(url: url, snapshot: snapshot),
                                  preview: SharePreview(url.lastPathComponent))
                    }
                }
            }
            .onChange(of: selection) { compactQuestion?.wrappedValue = false }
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
