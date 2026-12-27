import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Network
import os

/// A window that attaches panes from other Macs.
@MainActor
protocol ControlledPaneSource: AnyObject {
    /// The panes that this Mac controls through a direct connection, including attached panes that are hidden.
    var controlledPanes: [RemoteMacIdentity: Set<ControlledPane>] { get }
}

/// Opens what other Macs offer to this one while it controls their panes.
/// `OfferArrivalWatcher` decides what to open and when. This supplies Chrome, the default browser and default apps.
@MainActor
final class RemoteOpenArrivals: OfferArrivalDevice {
    typealias PageBrowser = @Sendable (URL, @escaping DedicatedChromeBackend.AgentTunnel) async throws -> Void
    typealias Presenter = @MainActor (_ title: String, _ message: String, _ buttons: [String]) async -> Int

    private static let log = Logger(subsystem: "com.quotably.graftty", category: "open-arrivals")

    private final class WeakSource {
        weak var source: (any ControlledPaneSource)?
        init(_ source: any ControlledPaneSource) { self.source = source }
    }

    private weak var model: RemoteMacsModel?
    private let opener: LocalResourceOpener
    private let showPage: PageBrowser
    private let present: Presenter
    private let store: HandledOfferStore
    private let loadDeviceID: @Sendable () throws -> RemoteDeviceID
    private let sleep: @Sendable (Duration) async throws -> Void
    private let signIns = SignInForwards()
    private var sources: [WeakSource] = []
    /// Set once this Mac's device ID has loaded.
    private var watcher: OfferArrivalWatcher<RemoteOpenArrivals>?
    private var starting: Task<Void, Never>?
    /// Sign-in ports are shared only between pages from one host.
    private var forwardIDs: [RemoteMacIdentity: UUID] = [:]
    /// Each copy is deleted with its last reference, and the app that opened it may still need it.
    private var openedFiles = OpenedOfferFiles()

    init(model: RemoteMacsModel, opener: LocalResourceOpener? = nil,
         showPage: @escaping PageBrowser = { try await DedicatedChromeBackend.showAgentPage($0, tunnel: $1) },
         present: @escaping Presenter = { await RemoteOpenArrivals.showAlert(title: $0, message: $1, buttons: $2) },
         store: HandledOfferStore = .init(),
         loadDeviceID: @escaping @Sendable () throws -> RemoteDeviceID = { try AppServices.localRemoteDeviceID() },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.model = model
        self.opener = opener ?? .live
        self.showPage = showPage
        self.present = present
        self.store = store
        self.loadDeviceID = loadDeviceID
        self.sleep = sleep
    }

    var isWatching: Bool { watcher != nil }

    /// Call when a window's controlled panes change.
    func controlChanged(in source: any ControlledPaneSource) {
        sources.removeAll { $0.source == nil }
        if !sources.contains(where: { $0.source === source }) { sources.append(WeakSource(source)) }
        if let watcher { watcher.controlChanged(); return }
        guard starting == nil, !source.controlledPanes.isEmpty else { return }
        starting = Task { [weak self, loadDeviceID, sleep] in
            while !Task.isCancelled {
                do {
                    let deviceID = try await OffMainIO.run { try loadDeviceID() }
                    self?.startWatching(as: deviceID)
                    return
                } catch { Self.log.error("Can't open links from other Macs without this Mac's device ID: \(error, privacy: .public)") }
                do { try await sleep(.seconds(10)) } catch { return }
                guard let self, !controlledPanes().isEmpty else { self?.starting = nil; return }
            }
        }
    }

    private func startWatching(as deviceID: RemoteDeviceID) {
        starting = nil
        let watcher = OfferArrivalWatcher(device: self, deviceID: deviceID, handled: store.load(), save: store.save)
        self.watcher = watcher
        watcher.controlChanged()
    }

    // MARK: - OfferArrivalDevice

    func controlledPanes() -> [RemoteMacIdentity: Set<ControlledPane>] {
        sources.compactMap(\.source).reduce(into: [:]) { $0.merge($1.controlledPanes) { $0.union($1) } }
    }

    func place(for host: RemoteMacIdentity) -> BrowserPlace {
        BrowserPlace(device: "This Mac", host: model?.savedRemoteMacs.first { RemoteMacIdentity($0) == host }?.label)
    }

    func send(_ request: WorktreeManagementRequest, to host: RemoteMacIdentity) async throws -> WorktreeManagementResponse {
        guard let model else { throw CancellationError() }
        return try await model.sendWorktreeManagement(identity: host, request: request)
    }

    func openInBrowser(_ url: URL) async throws {
        do { try await opener.open(.web(url)) }
        catch { throw OfferFailure(error.localizedDescription, isLink: true) }
    }

    func openHostPage(_ url: URL, at destination: BrowserDestination, on host: RemoteMacIdentity) async throws {
        let place = place(for: host)
        guard let connection = model?.browserConnection(for: host) else { throw OfferFailure(place.hostDisconnected, isLink: true) }
        try await openHostPage(url, place: place) { socket in
            try await connection.openBrowserTunnel(socket, host: destination.host, port: Int(destination.port))
        }
    }

    /// The window outlives this call, which ends when the page first reaches its server, or fails to.
    func openHostPage(_ url: URL, place: BrowserPlace, tunnel: @escaping DedicatedChromeBackend.AgentTunnel) async throws {
        let (outcome, report) = AsyncThrowingStream<Never, Error>.makeStream()
        Task { [showPage] in
            do {
                try await showPage(url) { socket in
                    do {
                        try await tunnel(socket)
                        report.finish()
                    } catch {
                        report.finish(throwing: OfferFailure(place.pageUnreachable, isLink: true))
                        throw error
                    }
                }
                report.finish()
            } catch DedicatedChromeBackend.Failure.unavailable {
                report.finish(throwing: OfferFailure(place.needsChrome, isLink: true))
            } catch {
                report.finish(throwing: OfferFailure(place.chromeFailed, isLink: true))
            }
        }
        for try await _ in outcome {}
    }

    func forwardSignIn(_ url: URL, callbackHost: String, to host: RemoteMacIdentity) async throws -> @MainActor () -> Void {
        let place = place(for: host)
        guard let connection = model?.browserConnection(for: host) else { throw OfferFailure(place.hostDisconnected, isLink: true) }
        let hostID = forwardIDs[host] ?? UUID()
        forwardIDs[host] = hostID
        let id: UUID
        do {
            id = try await signIns.open(url, callbackHost: callbackHost, hostID: hostID) { socket, host, port, reply in
                try await connection.openBrowserTunnel(socket, host: host, port: port, handshakeReply: reply)
            }
        } catch { throw OfferFailure(place.signInPortFailure(error, for: url), isLink: true) }
        await connection.onClose { [weak self] in await self?.signIns.close(id) }
        // It may have closed before it could report that.
        guard await connection.state == .connected else {
            signIns.close(id)
            throw OfferFailure(place.hostDisconnected, isLink: true)
        }
        return { [signIns] in signIns.close(id) }
    }

    func download(_ offer: RemoteOpenOffer, read: @MainActor (Int) async throws -> Data) async throws -> FilePreviewFile {
        try await FilePreviewCollectionLoader.load(offer, named: offer.downloadName, folderPrefix: OpenedOfferFiles.folderPrefix, read: read)
    }

    func open(_ file: FilePreviewFile) async throws {
        let path = file.url.path
        let target: OpenResourceTarget
        do { target = try await OffMainIO.run { try OpenResourceTarget.prepare(path) } }
        catch { throw OfferFailure(BrowserPlace.refusedType(file.url.lastPathComponent), canRetry: false, isLink: false) }
        openedFiles.add(file)
        do { try await opener.open(target) }
        catch { throw OfferFailure(error.localizedDescription, isLink: false) }
    }

    func show(_ failure: OfferFailure, title: String, place: BrowserPlace) async -> OfferFailure.Choice {
        let index = await present(title, failure.message, failure.choices.map { place.title(for: $0, in: failure) })
        return failure.choices.indices.contains(index) ? failure.choices[index] : .dismiss
    }

    /// Waits for a window to show the message in. An app-modal alert would stop every terminal and connection until
    /// someone answered it, and an offer can fail while the user is away.
    static func showAlert(title: String, message: String, buttons: [String], center: NotificationCenter = .default,
                          readyWindow: @escaping @MainActor () -> NSWindow? = SheetAlert.readyHostWindow,
                          present: @MainActor (SheetAlert.Configuration, NSWindow) async -> SheetAlert.Response = {
                              await SheetAlert.presentAsync($0, on: $1)
                          }) async -> Int {
        // The agent's request may arrive while the user works in another app.
        NSApplication.shared.requestUserAttention(.informationalRequest)
        guard let window = await SheetAlert.awaitReadyHostWindow(center: center, readyWindow: readyWindow) else { return -1 }
        let response = await present(.init(
            messageText: title, informativeText: message, style: .warning, primaryButton: buttons[0],
            secondaryButton: buttons.count > 1 ? buttons[1] : nil, tertiaryButton: buttons.count > 2 ? buttons[2] : nil
        ), window)
        return switch response {
        case .primary: 0
        case .secondary: 1
        case .tertiary: 2
        case .cancelled: -1
        }
    }
}
