import Foundation
import Observation
import GrafttyProtocol

/// A page opens on this device only while its originating scope allows it.
@MainActor @Observable
final class LocalBrowserSession {
    private(set) var url: URL?
    private(set) var preparing = false
    private(set) var error: String?
    private var generation: UUID?
    private let release: () -> Void

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    init(release: @escaping () -> Void = {}) { self.release = release }

    func open(originalURL: URL, isAllowed: () -> Bool,
              authorize: () async throws -> URL,
              prepare: (URL) async throws -> Void) async {
        guard !preparing, url == nil else { return }
        stop()
        let generation = UUID()
        self.generation = generation
        preparing = true
        defer { if self.generation == generation { preparing = false } }
        do {
            try checkCurrent(generation, isAllowed: isAllowed)
            let approved = try await authorize()
            try checkCurrent(generation, isAllowed: isAllowed)
            guard approved == originalURL else { throw Failure(message: "The host changed the original browser URL.") }
            try await prepare(approved)
            try checkCurrent(generation, isAllowed: isAllowed)
            url = approved
        } catch {
            guard self.generation == generation else { return }
            // Do not expose untrusted callback URLs or OAuth parameters in errors.
            stop(reason: (error as? Failure)?.message ?? "The page couldn’t open. Take control of the pane, reconnect and try again.")
        }
    }

    func stop(reason: String? = nil) {
        generation = nil
        url = nil
        preparing = false
        error = reason
        release()
    }

    private func checkCurrent(_ generation: UUID, isAllowed: () -> Bool) throws {
        try Task.checkCancellation()
        guard self.generation == generation, isAllowed() else { throw CancellationError() }
    }
}

/// Moving from host Chrome to this device: sign-in uses the retained offer, and
/// ordinary browsing follows the page selected on the host.
enum LocalBrowserSelection {
    /// `checkedServer` is the only localhost server the host checked for an agent's link.
    static func url(originalOffer: URL?, selectedPage: URL?, checkedServer: BrowserDestination? = nil) throws -> URL {
        if let checkedServer, let page = selectedPage, WorktreeAuthenticationURL.isLoopbackHost(page.host ?? "") {
            guard BrowserDestination(url: page) == checkedServer else {
                throw LocalBrowserSession.Failure(message: "This page uses a different server. Open its link from the terminal or Chat instead.")
            }
            return page
        }
        if let originalOffer, ChromeTabAction.launch(url: originalOffer.absoluteString).isValid,
           WorktreeAuthenticationURL(url: originalOffer) != nil,
           !WorktreeAuthenticationURL.isLoopbackHost(originalOffer.host ?? "") { return originalOffer }
        guard let url = selectedPage,
              ChromeTabAction.launch(url: url.absoluteString).isValid else {
            throw LocalBrowserSession.Failure(message: "Select an HTTP or HTTPS page first.")
        }
        guard WorktreeAuthenticationURL(url: url) == nil else {
            throw LocalBrowserSession.Failure(message: "Open the original sign-in link instead of this page.")
        }
        return url
    }
}
