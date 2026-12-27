import Foundation
import GrafttyProtocol

enum RemoteOpenPresentation {
    /// @spec CHROME-2.17: If the host, worktree, pane or owner changes while a browser offer list awaits refresh, then the application shall hide the old list instead of opening its URLs in the replacement scope.
    struct ScopedOffers {
        private var scope: TerminalBrowserRequest.Scope?
        private var values: [RemoteOpenOffer] = []

        mutating func update(_ offers: [RemoteOpenOffer], in scope: TerminalBrowserRequest.Scope) {
            self.scope = scope
            values = offers
        }

        func offers(in current: TerminalBrowserRequest.Scope) -> [RemoteOpenOffer] {
            scope == current ? values : []
        }
    }

    static func belongsToPane(_ offer: RemoteOpenOffer, sessionName: String, ownerDeviceID: RemoteDeviceID?) -> Bool {
        guard let url = offer.browserLink else { return false }
        // Only explicit ordinary browsing may use an older offer without scope.
        if offer.paneSessionName == nil && offer.browserOwnerDeviceID == nil {
            return WorktreeAuthenticationURL(url: url) == nil
        }
        return ownerDeviceID.map { offer.isAddressed(to: $0, from: sessionName) } ?? false
    }

    static func directBrowserOffer(in offers: [RemoteOpenOffer]) -> RemoteOpenOffer? {
        guard offers.count == 1, let offer = offers.first,
              let scheme = offer.url?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return offer
    }
}

/// Retained by the host connection coordinator, across pane navigation and focus changes.
struct RemoteAuthenticationOffers {
    private struct Entry {
        let expires: Date
        var completed: Bool
    }
    private var seen: [UUID: Entry] = [:]

    mutating func deferPresentation(of id: UUID) {
        if seen[id]?.completed == false { seen[id] = nil }
    }

    mutating func complete(_ id: UUID, now: Date = Date()) {
        seen[id] = Entry(expires: now.addingTimeInterval(900), completed: true)
    }

    mutating func dismiss(_ id: UUID) { complete(id) }

    mutating func consume(_ offers: [RemoteOpenOffer], sessionName: String,
                         ownerDeviceID: RemoteDeviceID?, canPresent: Bool = true,
                         now: Date = Date()) -> RemoteOpenOffer? {
        seen = seen.filter { $0.value.expires > now }
        guard canPresent, let ownerDeviceID else { return nil }
        guard let offer = offers.last(where: {
            seen[$0.id] == nil && $0.isAddressed(to: ownerDeviceID, from: sessionName) && $0.browserLink != nil
        }) else { return nil }
        seen[offer.id] = Entry(expires: now.addingTimeInterval(900), completed: false)
        return offer
    }
}
