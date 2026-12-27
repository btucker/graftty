#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// Sheet content shared by a worktree visit and a standalone decision on Home.
struct MobileWorktreeDecision: View {
    let host: Host
    let context: SidebarWorktreeContext
    let hide: () -> Void
    var onAnswered: (() -> Void)? = nil
    var openTerminal: (() -> Void)? = nil
    var theme: GhosttyThemeColors = .fallback
    var managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil

    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate
    private enum Mode { case checking, preview, question }
    @State private var mode = Mode.checking
    @State private var preview: RemotePreviewHistory.Entry?
    /// The files of `preview` that this device can show.
    @State private var files: [URL] = []
    @State private var initialIndex = 0
    @State private var compact = false
    @State private var failure: String?
    /// A document with no file that this device can show, so the question stands alone.
    @State private var unshowable: QuestionDocument?
    @State private var failedRefresh: QuestionDocument?

    private var ready: Bool {
        LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked)
    }

    private var source: MobilePreviewSource? {
        guard let coordinator, context.questionPaneID != nil || context.questionPreviewID != nil else { return nil }
        return MobilePreviewSource(host: host, worktree: context.worktree.path, coordinator: coordinator,
                                   managementTransport: managementTransport)
    }

    var body: some View {
        let source = self.source
        let snapshot = source.flatMap { $0.coordinator.resourceOfferPolls.snapshot(for: $0.pollKey) }
        let match = snapshot.flatMap { QuestionDocument.match(in: $0.offers, context: context, device: coordinator?.localDeviceID) }
        let checking = source != nil && QuestionDocument.hasReference(in: context)
        let download = ready && mode == .preview && failedRefresh != match ? match : nil
        let form = MobileDecisionForm(context: context, hide: hide, onAnswered: onAnswered, openTerminal: openTerminal,
            showPreview: (match != nil && match != unshowable) || preview != nil ? { failure = nil; mode = .preview } : nil)
        ZStack {
            if let preview {
                MobilePreviewCollection(urls: files, snapshot: preview, theme: theme,
                    dismiss: { mode = .question }, selection: initialIndex,
                    panel: PreviewDecisionPanel(form: form, expanded: mode == .question, compact: $compact,
                                                expand: { mode = .question }))
            } else if mode == .preview || (mode == .checking && checking) {
                VStack(spacing: 20) {
                    ProgressView("Opening preview…")
                    Button("Go to question") { mode = .question }
                }
            } else {
                form
                    .safeAreaInset(edge: .bottom) {
                        if let failure {
                            Text(failure).font(.footnote).foregroundStyle(.secondary).padding()
                        }
                    }
            }
        }
        .mobileAgentLinks(host: host, worktree: context.worktree, session: context.questionPaneID)
        .task(id: ready) {
            if ready { await source?.watch() }
        }
        // The terminal may have cached an earlier listing. Wait for a new response.
        .onChange(of: snapshot?.responses) { _, response in
            guard response != nil else { return }
            failedRefresh = nil
            // Once the question is visible a late listing must never steal focus.
            if mode == .checking {
                mode = checking && match?.opensFirst == true ? .preview : .question
            } else if mode == .preview, preview == nil, match == nil {
                mode = .question
            }
        }
        .task {
            guard mode == .checking else { return }
            guard checking else { mode = .question; return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled, mode == .checking { mode = .question }
        }
        .task(id: download) {
            guard let source, let download, let offer = download.collection.offers.last,
                  let session = offer.paneSessionName else { return }
            if let preview, !download.replaces(preview.offer, for: context) { return }
            let scope = TerminalBrowserRequest.Scope(hostID: host.id, worktree: context.worktree.path,
                                                     sessionName: session, ownerDeviceID: offer.previewOwnerDeviceID)
            if let cached = source.coordinator.previewHistory.latest(in: scope),
               cached.offer.id == offer.id, cached.offer.contentRevision == offer.contentRevision,
               (try? show(cached, for: download)) != nil {
                return
            }
            do {
                let files = try await source.download(download.collection.offers)
                let result = RemotePreviewHistory.Entry(offer: offer, scope: scope, files: files,
                    byteCount: download.collection.offers.reduce(0) { $0 + $1.byteCount })
                try Task.checkCancellation()
                try show(result, for: download)
                if offer.previewOwnerDeviceID != nil {
                    // The pane's own preview reopens from this history and needs every file.
                    if self.files.count == files.count { source.coordinator.previewHistory.record(result) }
                    source.coordinator.completePreviewAutoOpen(offer.id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                // Keep the last good document and retry only after another listing.
                if preview != nil { failedRefresh = download; return }
                if offer.previewOwnerDeviceID != nil { source.coordinator.completePreviewAutoOpen(offer.id) }
                if error is NothingToShow { unshowable = download } else {
                    failure = "Could not open preview. " + error.localizedDescription
                }
                mode = .question
            }
        }
        .onChange(of: gate.isUnlocked) { _, unlocked in
            if !unlocked { preview = nil }
        }
    }

    private struct NothingToShow: Error {}

    /// A question can name source files that this device cannot show. They must not hide the rest.
    private func show(_ entry: RemotePreviewHistory.Entry, for document: QuestionDocument) throws {
        guard let shown = document.showable(entry.files, canPreview: MobilePreviewCollection.canPreview) else {
            throw NothingToShow()
        }
        files = shown.files
        initialIndex = shown.index
        preview = entry
    }
}

struct MobileDecisionForm: View {
    let context: SidebarWorktreeContext
    let hide: () -> Void
    let onAnswered: (() -> Void)?
    let openTerminal: (() -> Void)?
    let showPreview: (() -> Void)?

    var body: some View {
        WorktreeDecisionView(context: context, hide: hide, showPreview: showPreview, onAnswered: onAnswered)
            .safeAreaInset(edge: .bottom) {
                if let openTerminal {
                    Button("Open terminal", systemImage: "terminal", action: openTerminal)
                        .frame(minHeight: 44)
                }
            }
    }
}

/// Keep the document mounted under the answer form, including in iPad full screen.
struct PreviewDecisionPanel: ViewModifier {
    let form: MobileDecisionForm
    let expanded: Bool
    @Binding var compact: Bool
    let expand: () -> Void

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
            Button(action: expand) {
                VStack(spacing: 6) {
                    if !compact { Capsule().fill(.tertiary).frame(width: 36, height: 4) }
                    HStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.text.bubble.right").foregroundStyle(.tint)
                        Text(compact ? "Answer question" : (form.context.question ?? "Question"))
                            .font(.subheadline.weight(.semibold)).lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.up").font(.footnote.bold()).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: compact ? 28 : 40)
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
                .background(.bar)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.18), value: compact)
            .simultaneousGesture(DragGesture().onEnded { if $0.translation.height < -20 { expand() } })
            .accessibilityLabel("Show question")
            .accessibilityValue(form.context.question ?? "")
        }
        .accessibilityElement(children: .contain)
        .allowsHitTesting(!expanded)
        .accessibilityHidden(expanded)
        .overlay {
            if expanded {
                form.background(Color(uiColor: .systemBackground).ignoresSafeArea())
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: expanded)
    }
}
#endif
