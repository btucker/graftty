#if canImport(UIKit)
import Combine
import GrafttyCommandUI
import GrafttyProtocol
import QuickLook
import SwiftUI
import UIKit

/// One browser resource opens directly; multiple resources retain a selection menu.
struct RemoteOpenButton: View {
    @Environment(\.openWorktreeContext) private var openWorktreeContext
    @Environment(WorktreeDecisionPresentation.self) private var decision: WorktreeDecisionPresentation?
    let host: Host
    let worktree: String
    let coordinator: RemoteConnectionCoordinator
    let sessionName: String
    let ownerDeviceID: RemoteDeviceID?
    let isActive: Bool
    var managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    var pollingClock: any Clock = SystemClock()
    let browserConnectionReady: Bool
    let isPaneFocused: Bool
    let hasOwnershipSnapshot: Bool
    var theme: GhosttyThemeColors = .fallback
    /// IPAD-1.31: iPad panes leave Worktree context to the toolbar's group.
    var showsWorktreeContext = true
    /// Compact agent routes keep the worktree library and the latest pane
    /// preview in one control, rather than two matching document glyphs.
    var showsPreviewLibrary = false
    /// What that control lists, and whether there is anything to show.
    @State private var previews = WorktreePreviewLibrary()
    /// The iPhone's Agent view switch, first in the capsule so all trailing
    /// controls share one pill.
    var leadingControl: AnyView? = nil
    /// IPAD-1.31: when set, the pane draws no capsule and hands its browser
    /// action to the iPad toolbar's single group instead.
    var exportControls: ((PaneResourceControls?) -> Void)? = nil
    @State private var offerSnapshot = RemoteOpenPresentation.ScopedOffers()
    private var browserScope: TerminalBrowserRequest.Scope {
        .init(hostID: host.id, worktree: worktree, sessionName: sessionName, ownerDeviceID: ownerDeviceID)
    }
    private var allOffers: [RemoteOpenOffer] { offerSnapshot.offers(in: browserScope) }
    private var offers: [RemoteOpenOffer] { RemoteImageOffers.browserResources(in: allOffers) }
    private var remoteImageOffer: RemoteOpenOffer? { RemoteImageOffers.latest(in: allOffers, scope: browserScope) }
    private var retainedPreview: RemotePreviewHistory.Entry? { coordinator.previewHistory.latest(in: browserScope) }
    private var imageOffer: RemoteOpenOffer? { remoteImageOffer ?? retainedPreview?.offer }
    private var imageScopeReady: Bool {
        isPaneFocused && hasOwnershipSnapshot && isPaneOwner() && ownerDeviceID != nil
    }
    private var imageReady: Bool { isActive && browserConnectionReady && imageScopeReady && decision?.isPresented != true }
    private var imagePresentationReady: Bool { chromePresentation.isMounted ? imageScopeReady : imageReady }
    @State private var download: Task<Void, Never>?
    @State private var isDownloading = false
    @State private var imageDownload: RemoteImageOffers.Request?
    @State private var previewRefresh: Task<Void, Never>?
    @State private var preview: Preview?
    @State private var showingPreview = false
    @State private var cachedFiles: [URL] = []
    @State private var error: String?
    @State private var choosingResource = false
    let isPaneOwner: () -> Bool
    let canPresentAuthentication: () -> Bool
    @Binding var terminalRequest: TerminalBrowserRequest?
    @State private var operationID = UUID()
    @State var chromePresentation = ChromeOfferPresentation()

    private var pollKey: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktree) }
    private var pollScope: PollScope {
        PollScope(hostID: host.id, worktree: worktree, sessionName: sessionName)
    }

    private var place: BrowserPlace { .thisDevice(host: host.label) }

    private struct Preview: Identifiable {
        let id = UUID()
        let url: URL?
        var browser = false
        var startsOnHost = false
        var originSession: String? = nil
        var originWorktree: String? = nil
        var chromeLaunch: ChromeTabInitialLaunch? = nil
        var originHost: Host? = nil
        var imageRequest: RemoteImageOffers.Request? = nil
        var files: [URL] = []
        var retainedFiles: RemotePreviewHistory.Entry? = nil
    }

    private struct PollScope: Equatable {
        let hostID: UUID
        let worktree: String
        let sessionName: String
    }

    private struct PollTaskScope: Equatable {
        let route: PollScope
        let ownerDeviceID: RemoteDeviceID?
        let active: Bool
    }

    static func floatingControl(availableCount: Int, isBusy: Bool,
                                action: @escaping () -> Void) -> some View {
        TerminalFloatingGlyphButton(systemName: "globe", accessibilityLabel: "Browser",
                                    isBusy: isBusy, action: action)
            .overlay(alignment: .topTrailing) {
                if availableCount > 0 {
                    Text("\(availableCount)").font(.caption2.monospacedDigit())
                        .padding(4).background(.tint, in: Circle()).foregroundStyle(.white)
                        .offset(x: 4, y: -4)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityValue("\(availableCount) available resources")
    }

    @ViewBuilder
    private var resourceControls: some View {
        let actionID = operationID
        floatingControls(actionID: actionID)
        .onChange(of: exportControls == nil ? nil : exportedControls(actionID: actionID), initial: true) { _, controls in
            exportControls?(controls)
        }
        .onDisappear { exportControls?(nil) }
        .confirmationDialog("Browser resources", isPresented: $choosingResource) {
            // A dialog can't group its buttons, so each action names its page.
            Button(place.hostTabs) { openChromeTabs(actionID: actionID) }.disabled(!isPaneOwner())
            ForEach(offers) { offer in
                Button(offer.url == nil ? offer.filename : "\(place.openOn(place.device)): \(offer.filename)") { open(offer, actionID: actionID) }
                if offer.url != nil {
                    Button("\(place.openOn(place.host)): \(offer.filename)") { open(offer, onHost: true, actionID: actionID) }
                        .disabled(!isPaneOwner())
                }
            }
        }
        .onChange(of: terminalRequest?.id, initial: true) { _, _ in
            guard let request = terminalRequest else { return }
            terminalRequest = nil
            openTerminalLink(request)
        }
        .onChange(of: pollScope) { _, _ in
            offerSnapshot = .init()
            choosingResource = false
            cancelOperation()
            if preview?.browser == true || preview?.imageRequest != nil {
                cancelPresentation()
            }
        }
        .onChange(of: isActive) { _, active in
            if active { checkOwnership() } else {
                // A mounted native preview and its share sheet still own their
                // local file while the source scene is temporarily inactive.
                if preview?.imageRequest == nil || !chromePresentation.isMounted { offerSnapshot = .init() }
                choosingResource = false; cancelOperation()
                if !chromePresentation.isMounted { cancelPresentation() }
            }
        }
        .onChange(of: ownerDeviceID) { _, _ in
            offerSnapshot = .init(); choosingResource = false; cancelOperation()
            if preview?.imageRequest != nil { cancelStaleImage() }
            // A nil owner during suspension is an unknown snapshot. Mounted
            // browsers wait for a fresh authoritative snapshot before closing.
            if !chromePresentation.isMounted { cancelPresentation() }
            checkOwnership()
        }
        .onChange(of: hasOwnershipSnapshot) { _, _ in checkOwnership() }
        .onChange(of: isPaneFocused) { _, focused in
            if !focused, preview?.browser == true { cancelPresentation() }
            cancelStaleImage()
        }
        .onChange(of: imageOffer) { _, _ in cancelStaleImage(); autoOpenPreviewIfReady() }
        .onChange(of: imageReady) { _, _ in cancelStaleImage(); autoOpenPreviewIfReady() }
    }

    var body: some View {
        resourceControls
        .task(id: PollTaskScope(route: pollScope, ownerDeviceID: ownerDeviceID, active: isActive)) {
            guard isActive else { return }
            // Other panes' buttons and the worktree preview menu share this poll.
            await coordinator.resourceOfferPolls.watch(pollKey, sleep: { [pollingClock] in try await pollingClock.sleep(for: $0) }) {
                try ResourceOfferPolls.offers(in: await sendWorktreeManagement(
                    .openResource(worktreeID: worktree, request: .list), to: host, wake: .never))
            }
        }
        .onChange(of: coordinator.resourceOfferPolls.snapshot(for: pollKey), initial: true) { _, snapshot in
            guard isActive, let snapshot else { return }
            offerSnapshot.update(snapshot.offers, in: browserScope)
            let authentication = coordinator.consumeAuthenticationOffer(RemoteImageOffers.browserResources(in: snapshot.offers), sessionName: sessionName,
                                                               ownerDeviceID: ownerDeviceID,
                                                               canPresent: isPaneFocused && isPaneOwner() && preview == nil && chromePresentation.canPresent && !isDownloading && error == nil && canPresentAuthentication())
            if let authentication { open(authentication, automatically: true) }
            autoOpenPreviewIfReady()
            refreshMountedPreview()
        }
        .background {
            if let item = preview {
                ResourcePreviewSheet(isPresented: Binding(
                    get: { preview?.id == item.id && showingPreview },
                    set: { if preview?.id == item.id { showingPreview = $0 } }
                ), didMount: { markMounted(item) }, didDismiss: { finishPresentation(item.id) },
                   didDetach: { if chromePresentation.presentationID == item.id { cancelPresentation(abandon: true) } }) {
                    previewContent(item)
                }
                .id(item.id)
            }
        }
        .task(id: preview?.id) {
            guard let id = preview?.id else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard preview?.id == id, !chromePresentation.isMounted else { return }
            let resourceName = preview?.imageRequest == nil ? "Browser" : "Preview"
            if let request = preview?.imageRequest { coordinator.completePreviewAutoOpen(request.offer.id) }
            cancelPresentation()
            if isActive {
                error = "The resource could not be presented. Close any other dialog and tap \(resourceName) to try again."
            }
        }

        .alert("Could not open resource", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .onAppear(perform: preparePresentation)
        .onDisappear {
            cancelOperation()
            // SwiftUI also relays disappearance while the mounted sheet or a
            // system modal covers its source. Attachment owns mounted cleanup.
            if !chromePresentation.isMounted { cancelPresentation() }
        }
    }

    private func preparePresentation() {
        if preview == nil, !chromePresentation.isMounted { apply(chromePresentation.cancelPending()) }
    }

    @ViewBuilder
    private func floatingControls(actionID: UUID) -> some View {
        // Exported controls keep this view mounted as the sheet anchor.
        if exportControls != nil { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
        else { capsuleControls(actionID: actionID) }
    }

    private func exportedControls(actionID: UUID) -> PaneResourceControls {
        PaneResourceControls(
            actionID: actionID,
            browserAvailable: isActive && (isPaneOwner() || !offers.isEmpty),
            menu: browserMenu(actionID: actionID),
            isDownloading: isDownloading,
            openBrowser: { openBrowser(actionID: actionID) })
    }

    private func openBrowser(actionID: UUID) {
        if let offer = RemoteOpenPresentation.directBrowserOffer(in: offers) { open(offer, actionID: actionID) }
        else if !offers.isEmpty { choosingResource = true }
        else { openChromeTabs(actionID: actionID) }
    }

    private func browserMenu(actionID: UUID) -> BrowserMenu {
        BrowserMenu(place: place, offers: offers, canUseHost: isPaneOwner(),
                    open: { offer, onHost in open(offer, onHost: onHost, actionID: actionID) },
                    openHostTabs: { openChromeTabs(actionID: actionID) })
    }

    private var showsBrowserControl: Bool {
        if showsPreviewLibrary {
            // Compact agent headers only surface Browser when active browser
            // offers exist; never reserve an empty slot in the top capsule.
            return isActive && !offers.isEmpty
        }
        return isActive && (isPaneOwner() || !offers.isEmpty)
    }

    @ViewBuilder
    private func capsuleControls(actionID: UUID) -> some View {
        let visible = leadingControl != nil
            || (isPaneFocused && showsWorktreeContext && openWorktreeContext != nil)
            || (isPaneFocused && showsPreviewLibrary) || (imageReady && imageOffer != nil) || showsBrowserControl
        if showsPreviewLibrary {
            TerminalFloatingControlGroup(isVisible: visible, compactGlyphs: true) {
                HStack(spacing: 0) { resourceButtons(actionID: actionID) }.fixedSize()
            }
            // The capsule stays mounted while the Preview button comes and goes.
            .modifier(WorktreePreviewPresenter(library: previews, host: host, worktree: worktree, theme: theme,
                                               managementTransport: managementTransport))
        } else {
            // Keep the presentation anchor mounted while scene activity hides the controls.
            ViewThatFits {
                TerminalFloatingControlGroup(isVisible: visible) {
                    HStack(spacing: 8) { resourceButtons(actionID: actionID) }.fixedSize()
                }
                TerminalFloatingControlGroup(isVisible: visible) {
                    VStack(spacing: 8) { resourceButtons(actionID: actionID) }.fixedSize()
                }
                ScrollView(.vertical) {
                    TerminalFloatingControlGroup(isVisible: visible) {
                        VStack(spacing: 8) { resourceButtons(actionID: actionID) }.fixedSize()
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(minWidth: 44)
            }
        }
    }

    @ViewBuilder
    private func resourceButtons(actionID: UUID) -> some View {
        if let leadingControl { leadingControl }
        if showsPreviewLibrary {
            let openLatest = imageReady ? imageOffer.map { offer in { open(offer, actionID: actionID) } } : nil
            if openLatest != nil || !previews.collections(for: host, worktree: worktree).isEmpty {
                WorktreePreviewButton(library: previews, host: host, worktree: worktree, usesFloatingStyle: true,
                    openLatest: openLatest, latestFilename: imageOffer?.filename, isLatestBusy: isDownloading,
                    managementTransport: managementTransport)
            }
        } else if imageReady, let offer = imageOffer {
            TerminalFloatingGlyphButton(systemName: "doc.richtext", accessibilityLabel: "Preview",
                                        isBusy: imageDownload != nil) {
                open(offer, actionID: actionID)
            }
            .accessibilityValue(offer.filename)
            .accessibilityHint("Preview the latest files from this pane")
            .overlay(alignment: .topTrailing) {
                Circle().fill(.tint).frame(width: 8, height: 8)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
            .disabled(isDownloading)
        }
        if !showsPreviewLibrary { worktreeContextControl }
        if showsBrowserControl {
            Self.floatingControl(availableCount: offers.count, isBusy: isDownloading && imageDownload == nil) {
                openBrowser(actionID: actionID)
            }
            .accessibilityAction(named: place.hostTabs) { openChromeTabs(actionID: actionID) }
            .contextMenu { browserMenu(actionID: actionID) }
            .disabled(isDownloading)
        }
        if showsPreviewLibrary { worktreeContextControl }
    }

    @ViewBuilder
    private var worktreeContextControl: some View {
        if isPaneFocused, showsWorktreeContext, let openWorktreeContext {
            TerminalFloatingGlyphButton(systemName: showsPreviewLibrary ? "sidebar.right" : "text.alignleft",
                accessibilityLabel: showsPreviewLibrary ? "Agents and context" : "Worktree context", action: openWorktreeContext)
                .accessibilityIdentifier("worktree.context.open")
        }
    }

    @ViewBuilder
    private func previewContent(_ preview: Preview) -> some View {
        if preview.browser {
            let originHost = preview.originHost ?? host
            let originWorktree = preview.originWorktree ?? worktree
            DeviceBrowserView(target: preview.originSession ?? sessionName, hostID: originHost.id,
                              place: .thisDevice(host: originHost.label), canUseHost: isPaneOwner(),
                              connectionProvider: { await coordinator.connection(for: originHost) },
                              originalURL: preview.url, checkAgain: { url in
                                  await WorktreePortClient.checkAgain(url, in: originWorktree) { request in
                                      try await sendWorktreeManagement(request, to: originHost)
                                  }
                              }, authenticate: { url in
                                  try await WorktreePortClient.authenticate(url, in: originWorktree) { request in
                                      try await sendWorktreeManagement(request, to: originHost)
                                  }
                              }, isPaneOwner: isPaneOwner, initialLaunch: preview.chromeLaunch,
                              startsOnHost: preview.startsOnHost,
                              paneReady: browserConnectionReady && isPaneFocused && isPaneOwner(), onLaunch: {
                                  if let launch = preview.chromeLaunch { coordinator.completeAuthenticationOffer(launch.offerID) }
                              })
        } else if let url = preview.url, preview.imageRequest != nil {
            MobilePreviewCollection(urls: preview.files.isEmpty ? [url] : preview.files, snapshot: preview.retainedFiles,
                                    theme: theme,
                                    dismiss: { if self.preview?.id == preview.id { showingPreview = false } })
                .mobileAgentLinks(host: host, worktreePath: worktree,
                                  session: sessionName, controlsPane: browserConnectionReady && isPaneOwner())
        } else if let url = preview.url, url.isFileURL {
            NativeFilePreview(url: url, collectionTheme: theme)
                .mobileAgentLinks(host: host, worktreePath: worktree,
                                  session: sessionName, controlsPane: browserConnectionReady && isPaneOwner())
        } else if let url = preview.url {
            HostBrowserView(url: url, host: preview.originHost ?? host,
                            connectionProvider: { await coordinator.connection(for: preview.originHost ?? host) })
        }
    }


    private func sendWorktreeManagement(_ request: WorktreeManagementRequest, to host: Host,
                                       wake: RemoteConnectionCoordinator.WakePolicy = .now) async throws -> WorktreeManagementResponse {
        if let managementTransport { return try await managementTransport(request, host) }
        return try await coordinator.sendWorktreeManagement(request, to: host, wake: wake)
    }

    private func openTerminalLink(_ request: TerminalBrowserRequest) {
        guard request.canPresent(in: browserScope, isActive: isActive && isPaneFocused, isOwner: isPaneOwner()) else {
            error = "Take control of the originating pane and try the link again."
            return
        }
        guard canBegin() else { return }
        cancelOperation()
        present(Preview(url: request.url, browser: true, startsOnHost: request.onHost, originSession: request.scope.sessionName,
                        originWorktree: request.scope.worktree,
                        chromeLaunch: ChromeTabInitialLaunch(id: request.id, url: request.url.absoluteString), originHost: host), offerID: nil)
    }

    private func openChromeTabs(actionID: UUID? = nil) {
        guard canBegin(actionID: actionID) else { return }
        guard isPaneOwner() else {
            error = "Take control of this pane before opening \(place.hostTabs)."
            return
        }
        present(Preview(url: nil, browser: true, originSession: sessionName, originWorktree: worktree, originHost: host), offerID: nil)
    }

    private func canBegin(actionID: UUID? = nil, automatically: Bool = false, offerID: UUID? = nil,
                          resourceName: String = "Browser") -> Bool {
        let reason: String?
        if let actionID, actionID != operationID {
            reason = "This resource action changed. Tap \(resourceName) again to refresh it."
        } else if !isActive || !isPaneFocused || !browserConnectionReady || !canPresentAuthentication() {
            reason = "Reconnect and unlock the originating pane, then tap \(resourceName) again."
        } else if preview != nil || !chromePresentation.canPresent {
            reason = "A resource is opening or closing. Wait a moment and tap \(resourceName) again."
        } else { reason = nil }
        guard let reason else { return true }
        if let offerID { coordinator.deferAuthenticationOffer(offerID) }
        if !automatically { error = reason }
        return false
    }

    private func present(_ item: Preview, offerID: UUID?) {
        guard chromePresentation.begin(offerID, presentationID: item.id) else {
            error = "A resource is opening or closing. Wait a moment and tap Browser again."
            if let offerID { coordinator.deferAuthenticationOffer(offerID) }
            if let request = item.imageRequest { coordinator.completePreviewAutoOpen(request.offer.id) }
            return
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        preview = item
        showingPreview = true
    }

    private func markMounted(_ item: Preview) -> Bool {
        guard preview?.id == item.id else { return false }
        if let request = item.imageRequest,
           !request.isCurrent(latest: imageOffer, scope: browserScope, isReady: imagePresentationReady) {
            cancelPresentation()
            return false
        }
        guard isActive || chromePresentation.isMounted,
              !item.browser || (isPaneFocused && (isPaneOwner() || chromePresentation.isMounted && !hasOwnershipSnapshot)) else {
            cancelPresentation()
            return false
        }
        guard chromePresentation.markMounted(item.id) else { return false }
        if let request = item.imageRequest { coordinator.completePreviewAutoOpen(request.offer.id) }
        return true
    }

    private func finishPresentation(_ id: UUID) {
        guard chromePresentation.presentationID == id else { return }
        previewRefresh?.cancel()
        apply(chromePresentation.finishDismissal(id))
        preview = nil; showingPreview = false
        removeCachedFile()
        autoOpenPreviewIfReady()
    }

    private func cancelPresentation(abandon: Bool = false) {
        guard let id = chromePresentation.presentationID else { return }
        previewRefresh?.cancel()
        if let request = preview?.imageRequest { coordinator.deferPreviewAutoOpen(request.offer.id) }
        if let offerID = chromePresentation.deferCurrent() { coordinator.deferAuthenticationOffer(offerID) }
        showingPreview = false
        if abandon { apply(chromePresentation.finishDismissal(id)) }
        else { apply(chromePresentation.cancelPending()) }
        if chromePresentation.canPresent { preview = nil; removeCachedFile() }
    }

    private func apply(_ dismissal: ChromeOfferPresentation.Dismissal?) {
        switch dismissal {
        case .dismissed(let id): coordinator.dismissAuthenticationOffer(id)
        case .deferred(let id): coordinator.deferAuthenticationOffer(id)
        case nil: break
        }
    }

    private func autoOpenPreviewIfReady() {
        let canPresent = preview == nil && chromePresentation.canPresent && !isDownloading
            && error == nil && canPresentAuthentication()
        // A retained snapshot is for manual reopening, never a new arrival.
        guard let offer = remoteImageOffer,
              coordinator.reservePreviewAutoOpen(offer, isReady: imageReady, canPresent: canPresent) else { return }
        open(offer, automatically: true)
    }

    /// Swaps newer bytes into the open sheet. A failed attempt leaves the current
    /// content on screen, and the next poll tries again.
    private func refreshMountedPreview() {
        guard previewRefresh == nil, let item = preview, let request = item.imageRequest, chromePresentation.isMounted,
              let collection = RemoteImageOffers.revisedCollection(of: request.offer, in: allOffers),
              let offer = collection.first(where: { $0.id == request.offer.id }) else { return }
        previewRefresh = Task { @MainActor in
            defer { previewRefresh = nil }
            guard let files = try? await FilePreviewDownload.download(collection, read: readChunk) else { return }
            guard self.preview?.id == item.id, chromePresentation.isMounted,
                  files.allSatisfy(MobilePreviewCollection.canPreview) else {
                files.forEach(FilePreviewDownload.remove)
                return
            }
            let retained = coordinator.previewHistory.record(offer: offer, scope: request.scope, files: files,
                                                             byteCount: collection.reduce(0) { $0 + $1.byteCount })
            self.preview?.imageRequest = RemoteImageOffers.Request(offer: offer, scope: request.scope)
            self.preview?.files = files
            self.preview?.retainedFiles = retained
        }
    }

    private func readChunk(_ item: RemoteOpenOffer, offset: Int) async throws -> Data {
        let response = try await sendWorktreeManagement(
            .openResource(worktreeID: worktree, request: .read(id: item.id, offset: offset)), to: host
        )
        switch response {
        case .openResource(.chunk(let data)): return data
        case .error(_, let message, _, _): throw PreviewError(message: message)
        default: throw FilePreviewDownload.Failure.invalidChunk
        }
    }

    private func listOffers() async throws -> [RemoteOpenOffer] {
        let response = try await sendWorktreeManagement(.openResource(worktreeID: worktree, request: .list), to: host)
        guard case .openResource(.offers(let offers)) = response else { throw FilePreviewDownload.Failure.invalidChunk }
        return offers
    }

    private func checkOwnership() {
        if isActive, hasOwnershipSnapshot, !isPaneOwner(), preview?.browser == true {
            cancelPresentation()
        }
        cancelStaleImage()
    }

    private func cancelStaleImage() {
        if let request = imageDownload,
           !request.isCurrent(latest: imageOffer, scope: browserScope, isReady: imageReady) {
            cancelOperation()
        }
        if let request = preview?.imageRequest,
           !request.isCurrent(latest: imageOffer, scope: browserScope, isReady: imagePresentationReady) {
            cancelPresentation()
        }
    }

    private func cancelOperation() {
        if let request = imageDownload { coordinator.deferPreviewAutoOpen(request.offer.id) }
        operationID = UUID()
        download?.cancel()
        download = nil
        isDownloading = false
        imageDownload = nil
    }

    private func removeCachedFile() {
        cachedFiles.forEach(FilePreviewDownload.remove)
        cachedFiles = []
    }

    private func open(_ offer: RemoteOpenOffer, onHost: Bool = false, automatically: Bool = false, actionID: UUID? = nil) {
        let imageRequest = offer.isNativePreview ? RemoteImageOffers.Request(offer: offer, scope: browserScope) : nil
        let resourceName = imageRequest == nil ? "Browser" : "Preview"
        guard canBegin(actionID: actionID, automatically: automatically, offerID: offer.id, resourceName: resourceName) else {
            if imageRequest != nil { coordinator.deferPreviewAutoOpen(offer.id) }
            return
        }
        if let imageRequest, !imageRequest.isCurrent(latest: imageOffer, scope: browserScope, isReady: imageReady) {
            coordinator.deferPreviewAutoOpen(offer.id)
            error = "Take control of the originating pane and tap Preview again. If the preview expired, run graftty preview again."
            return
        }
        if let imageRequest, let retained = retainedPreview, retained.offer == offer {
            cancelOperation()
            present(Preview(url: retained.files.first, imageRequest: imageRequest,
                            files: retained.files, retainedFiles: retained), offerID: nil)
            return
        }
        guard allOffers.contains(offer) else {
            if imageRequest != nil { coordinator.deferPreviewAutoOpen(offer.id) }
            coordinator.deferAuthenticationOffer(offer.id)
            if !automatically { error = "This resource is no longer available. Wait for the list to refresh and tap \(resourceName) again." }
            return
        }
        cancelOperation()
        let currentOperation = operationID
        if let url = offer.url {
            guard RemoteOpenPresentation.belongsToPane(offer, sessionName: sessionName, ownerDeviceID: ownerDeviceID) else {
                coordinator.deferAuthenticationOffer(offer.id)
                if !automatically { error = "Open this link from its originating pane after taking control." }
                return
            }
            guard !worktree.hasPrefix("relay-worktree-") else {
                coordinator.deferAuthenticationOffer(offer.id)
                error = "Connect directly to this resource's host to browse its URLs."
                return
            }
            if DeviceBrowserLink(url: url) == .signIn {
                guard isPaneOwner(), ownerDeviceID != nil,
                      offer.paneSessionName == sessionName, offer.browserOwnerDeviceID == ownerDeviceID,
                      canPresentAuthentication() else {
                    coordinator.deferAuthenticationOffer(offer.id)
                    if !automatically { error = "Take control of the originating pane before starting sign-in." }
                    return
                }
            }
            if isPaneOwner() {
                present(Preview(url: url, browser: true, startsOnHost: onHost, originSession: sessionName, originWorktree: worktree,
                                chromeLaunch: ChromeTabInitialLaunch(offer: offer), originHost: host), offerID: offer.id)
            } else if onHost {
                error = "Take control of this pane before opening \(place.hostTabs)."
            } else { present(Preview(url: url, originHost: host), offerID: offer.id) }
            return
        }
        isDownloading = true
        imageDownload = imageRequest
        download = Task { @MainActor in
            defer { if operationID == currentOperation { isDownloading = false; imageDownload = nil } }
            do {
                let requested = imageRequest == nil ? [offer] : RemoteImageOffers.collection(in: allOffers, scope: browserScope)
                let (files, collection) = try await FilePreviewDownload.downloadLatest(requested, read: readChunk, list: listOffers)
                func removeFiles() { files.forEach(FilePreviewDownload.remove) }
                guard isActive, !Task.isCancelled, operationID == currentOperation else { removeFiles(); return }
                if let imageRequest {
                    guard imageRequest.isCurrent(latest: imageOffer, scope: browserScope, isReady: imageReady) else {
                        removeFiles()
                        coordinator.deferPreviewAutoOpen(offer.id)
                        return
                    }
                    guard files.allSatisfy(MobilePreviewCollection.canPreview) else {
                        removeFiles()
                        coordinator.completePreviewAutoOpen(offer.id)
                        self.error = "This file could not be previewed. Run graftty preview again with a supported file."
                        return
                    }
                }
                guard chromePresentation.canPresent, preview == nil else {
                    removeFiles()
                    if imageRequest != nil { coordinator.completePreviewAutoOpen(offer.id) }
                    self.error = "Another resource is opening. Tap \(resourceName) again after it closes."
                    return
                }
                removeCachedFile()
                let retained = imageRequest.map { request in
                    coordinator.previewHistory.record(offer: request.offer, scope: request.scope,
                        files: files, byteCount: collection.reduce(0) { $0 + $1.byteCount })
                }
                cachedFiles = retained == nil ? files : []
                present(Preview(url: files.first, imageRequest: imageRequest,
                                files: files, retainedFiles: retained), offerID: nil)
            } catch {
                if !Task.isCancelled, operationID == currentOperation {
                    if imageRequest != nil { coordinator.completePreviewAutoOpen(offer.id) }
                    self.error = imageRequest == nil ? error.localizedDescription
                        : "Could not download preview: \(error.localizedDescription) Tap Preview to retry or run graftty preview again."
                }
            }
        }
    }

    private struct PreviewError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}

/// Each sheet owns immutable callbacks, even if a pending request is abandoned
/// and its replacement is reserved before SwiftUI delivers the old callbacks.
private struct ResourcePreviewSheet<Content: View>: View {
    @Binding var isPresented: Bool
    let didMount: () -> Bool
    let didDismiss: () -> Void
    let didDetach: () -> Void
    @ViewBuilder let content: () -> Content
    var body: some View {
        ViewAttachmentObserver(didDetach: didDetach).frame(width: 0, height: 0)
            .sheet(isPresented: $isPresented, onDismiss: didDismiss) {
                MountedResourceContent(didMount: didMount, content: content())
            }
    }
}

/// Actual host removal ends an attachment. Covering the source with a system
/// modal or changing scene activity does not remove its hosting controller.
struct ViewAttachmentObserver: UIViewControllerRepresentable {
    let didDetach: () -> Void
    func makeUIViewController(context: Context) -> Anchor { Anchor() }
    func updateUIViewController(_ anchor: Anchor, context: Context) { anchor.didDetach = didDetach }
    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) {
        let callback = anchor.didDetach
        anchor.didDetach = nil
        Task { @MainActor in callback?() }
    }

    final class Anchor: UIViewController {
        var didDetach: (() -> Void)?
        private weak var attachedWindow: UIWindow?
        private var wasAttached = false
        override func loadView() {
            let view = AttachmentView()
            view.windowChanged = { [weak self] in self?.windowChanged() }
            self.view = view
        }
        private func windowChanged() {
            if let window = view.window { attachedWindow = window; wasAttached = true; return }
            guard wasAttached else { return }
            // The parent chain finishes changing after didMoveToWindow(nil).
            Task { @MainActor [weak self] in
                guard let self, view.window == nil else { return }
                if let window = attachedWindow {
                    var root: UIViewController = self
                    while let parent = root.parent { root = parent }
                    guard root !== window.rootViewController else { return }
                }
                didDetach?()
            }
        }
    }
    private final class AttachmentView: UIView {
        var windowChanged: (() -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); windowChanged?() }
    }
}

private struct MountedResourceContent<Content: View>: View {
    let didMount: () -> Bool
    let content: Content
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        content.onAppear { if !didMount() { dismiss() } }
    }
}

private final class PreviewWebController: UIViewController {
    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        let shortcuts: [(String, UIKeyModifierFlags)] = [
            ("+", .command), ("=", .command), ("=", [.command, .shift]), ("-", .command)
        ]
        return shortcuts.map { input, flags in
            let command = UIKeyCommand(input: input, modifierFlags: flags, action: #selector(zoom(_:)))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    @objc private func zoom(_ command: UIKeyCommand) {
        (view as? SelectableFilePreview)?.adjustZoom(increase: command.input != "-")
    }
}

/// Preview collections use selectable rich text. Other files use the system preview or sharing UI.
struct NativeFilePreview: UIViewControllerRepresentable {
    @Environment(\.openPreviewAgentLink) private var openAgentLink
    let url: URL
    var collectionTheme: GhosttyThemeColors? = nil
    var onScroll: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(url: url)
        coordinator.collectionTheme = collectionTheme
        return coordinator
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = Self.makeController(url: url, dataSource: context.coordinator, collectionTheme: collectionTheme)
        if let web = controller.view as? SelectableFilePreview {
            web.openLink = { [openAgentLink] target in
                guard AgentLink.handles(target) else { return try await PreviewBrowserHandoff.openBrowser(target) }
                guard let openAgentLink else { throw AgentLink.Failure.unavailable }
                openAgentLink(target)
            }
        }
        if let onScroll, let web = controller.view as? SelectableFilePreview {
            context.coordinator.scroll = web.scrollView.publisher(for: \.contentOffset)
                .map { $0.y > 64 }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink(receiveValue: onScroll)
        }
        return controller
    }

    static func makeController(url: URL, dataSource: any QLPreviewControllerDataSource,
                               collectionTheme: GhosttyThemeColors? = nil) -> UIViewController {
        if SelectableFilePreview.rendersRichText(url) {
            let controller = PreviewWebController()
            if let web = SelectableFilePreview.displaying(url, markdownTheme: collectionTheme ?? .fallback) {
                web.onLinkOpened = { [weak controller] success in
                    guard !success else { return }
                    let alert = UIAlertController(title: "Could not open link", message: "Check the link or reopen the preview from a connected worktree.", preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    controller?.present(alert, animated: true)
                }
                controller.view = web
            } else {
                let message = UILabel()
                message.text = "This document could not be previewed."
                message.textAlignment = .center
                controller.view = message
            }
            return controller
        }
        if QLPreviewController.canPreview(url as NSURL) {
            let controller = QLPreviewController()
            controller.dataSource = dataSource
            return controller
        }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = controller.view
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        guard let collectionTheme, context.coordinator.collectionTheme != collectionTheme,
              SelectableFilePreview.rendersMarkdown(url),
              let web = uiViewController.view as? SelectableFilePreview else { return }
        context.coordinator.collectionTheme = collectionTheme
        _ = SelectableFilePreview.displaying(url, markdownTheme: collectionTheme, reusing: web)
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var urls: [URL]
        var scroll: AnyCancellable?
        var collectionTheme: GhosttyThemeColors?
        init(url: URL) { self.urls = [url] }
        init(urls: [URL]) { self.urls = urls }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            urls[index] as NSURL
        }
    }
}

/// Quick Look owns image gestures and sharing; the navigation bar exposes Done.
struct NativeImagePreview: UIViewControllerRepresentable {
    let urls: [URL]
    let dismiss: () -> Void

    var didCreate: ((QLPreviewController) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(urls: urls, dismiss: dismiss) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let navigation = Self.makeController(coordinator: context.coordinator)
        if let preview = navigation.topViewController as? QLPreviewController { didCreate?(preview) }
        return navigation
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {
        Self.apply(urls, to: context.coordinator, in: controller)
    }

    /// Quick Look keeps showing the mounted controller and its file position.
    static func apply(_ urls: [URL], to coordinator: Coordinator, in controller: UINavigationController) {
        guard coordinator.source.urls != urls else { return }
        coordinator.source.urls = urls
        (controller.viewControllers.first as? QLPreviewController)?.reloadData()
    }

    static func makeController(coordinator: Coordinator) -> UINavigationController {
        let preview = QLPreviewController()
        preview.dataSource = coordinator.source
        let done = UIBarButtonItem(title: "Done", style: .done, target: coordinator, action: #selector(Coordinator.done))
        done.accessibilityLabel = "Done"
        // Quick Look puts its collection picker on the leading side in iOS 26
        // and the trailing side in iOS 27. Leave that side under its control.
        if #available(iOS 27, *) {
            preview.navigationItem.leftBarButtonItem = done
        } else {
            preview.navigationItem.rightBarButtonItem = done
        }
        return UINavigationController(rootViewController: preview)
    }

    final class Coordinator: NSObject {
        let source: NativeFilePreview.Coordinator
        private let dismiss: () -> Void
        convenience init(url: URL, dismiss: @escaping () -> Void) {
            self.init(urls: [url], dismiss: dismiss)
        }
        init(urls: [URL], dismiss: @escaping () -> Void) {
            source = NativeFilePreview.Coordinator(urls: urls)
            self.dismiss = dismiss
        }
        @objc func done() { dismiss() }
    }
}
#endif

#if canImport(UIKit)
/// Lists the host's Chrome tabs, then each offer's places to open.
struct BrowserMenu: View {
    let place: BrowserPlace
    let offers: [RemoteOpenOffer]
    let canUseHost: Bool
    let open: (_ offer: RemoteOpenOffer, _ onHost: Bool) -> Void
    let openHostTabs: () -> Void

    var body: some View {
        Button(place.hostTabs, systemImage: "rectangle.on.rectangle", action: openHostTabs).disabled(!canUseHost)
        ForEach(offers) { offer in
            if offer.url == nil {
                Button(offer.filename) { open(offer, false) }
            } else {
                Section(offer.filename) {
                    Button(place.openOn(place.device), systemImage: "safari") { open(offer, false) }
                    Button(place.openOn(place.host), systemImage: "desktopcomputer") { open(offer, true) }.disabled(!canUseHost)
                }
            }
        }
    }
}

/// A focused pane's browser action, shown in the iPad toolbar.
struct PaneResourceControls: Equatable {
    let actionID: UUID
    let browserAvailable: Bool
    let menu: BrowserMenu
    let isDownloading: Bool
    let openBrowser: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.actionID == rhs.actionID && lhs.browserAvailable == rhs.browserAvailable
            && lhs.menu.offers == rhs.menu.offers && lhs.menu.place == rhs.menu.place
            && lhs.menu.canUseHost == rhs.menu.canUseHost && lhs.isDownloading == rhs.isDownloading
    }
}

private struct WorkspacePaneControlsSinkKey: EnvironmentKey {
    static let defaultValue: ((String, PaneResourceControls?) -> Void)? = nil
}

extension EnvironmentValues {
    /// Embedded iPad panes report their controls by session name.
    var workspacePaneControlsSink: ((String, PaneResourceControls?) -> Void)? {
        get { self[WorkspacePaneControlsSinkKey.self] }
        set { self[WorkspacePaneControlsSinkKey.self] = newValue }
    }
}
#endif
