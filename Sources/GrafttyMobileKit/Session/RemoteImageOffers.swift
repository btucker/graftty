import Foundation
import GrafttyProtocol
import GrafttyCommandUI

/// Selects native preview collections for the originating pane and paired device.
enum RemoteImageOffers {
    static func browserResources(in offers: [RemoteOpenOffer]) -> [RemoteOpenOffer] {
        offers.filter { !$0.isNativePreview }
    }

    static func latest(in offers: [RemoteOpenOffer], scope: TerminalBrowserRequest.Scope) -> RemoteOpenOffer? {
        guard let device = scope.ownerDeviceID else { return nil }
        return offers.last {
            $0.isNativePreview && $0.url == nil && $0.paneSessionName == scope.sessionName
                && $0.previewOwnerDeviceID == device
        }
    }

    static func collection(in offers: [RemoteOpenOffer], scope: TerminalBrowserRequest.Scope) -> [RemoteOpenOffer] {
        guard let latest = latest(in: offers, scope: scope) else { return [] }
        guard let group = latest.previewGroupID else { return [latest] }
        return offers.filter {
            $0.isNativePreview && $0.previewGroupID == group && $0.url == nil
                && $0.paneSessionName == scope.sessionName && $0.previewOwnerDeviceID == scope.ownerDeviceID
        }
    }

    /// The collection holding `offer` when the host has revised its content, whether or
    /// not it is still a pending delivery. Library entries carry no recipient.
    static func revisedCollection(of offer: RemoteOpenOffer, in offers: [RemoteOpenOffer]) -> [RemoteOpenOffer]? {
        let group = offer.previewGroupID ?? offer.id
        guard let collection = RemoteOpenOffer.previewCollections(in: offers).first(where: { $0.id == group }),
              collection.contentRevision != (offer.contentRevision ?? 0) else { return nil }
        return collection.offers
    }

    /// Retains the route selected by the user's tap across asynchronous downloads.
    struct Request: Equatable {
        let offer: RemoteOpenOffer
        let scope: TerminalBrowserRequest.Scope

        func isCurrent(latest: RemoteOpenOffer?, scope: TerminalBrowserRequest.Scope, isReady: Bool) -> Bool {
            // Compare identity: a revised offer is the same request with newer content.
            isReady && self.scope == scope && offer.id == latest?.id
        }
    }
}

/// Questions have no preview ID. Prefer explicit file references over a
/// general reference to Preview. Ignore other panes and later offers.
struct DecisionPreview: Equatable {
    let collection: WorktreePreviewCollection
    let index: Int
    let opensFirst: Bool

    /// Home can use this hint before the host has returned its worktree listing.
    static func hasReference(in context: SidebarWorktreeContext) -> Bool {
        guard context.questionIsStoppedTurn, context.questionPaneID != nil, let question = context.question else { return false }
        let text = question + "\n" + (context.questionCatchUp ?? "")
        return !context.questionFiles.isEmpty || mentionsPreview(text)
            || text.range(of: #"\w\.\w"#, options: .regularExpression) != nil
    }

    private static func mentionsPreview(_ text: String) -> Bool {
        text.range(of: #"(?<![\w.-])previews?(?![\w-]|\.\w)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func match(in offers: [RemoteOpenOffer], context: SidebarWorktreeContext, device: RemoteDeviceID?) -> Self? {
        guard context.questionIsStoppedTurn, let session = context.questionPaneID, let question = context.question,
              let stoppedAt = context.questionOccurrence?.timestamp else { return nil }
        return match(in: offers, session: session, device: device, stoppedAt: stoppedAt, question: question,
                     background: context.questionCatchUp, files: context.questionFiles)
    }

    static func match(in offers: [RemoteOpenOffer], session: String, device: RemoteDeviceID?,
                      stoppedAt: Date, question: String, background: String?, files: [String]) -> Self? {
        let collections = RemoteOpenOffer.previewCollections(in: offers).filter { collection in
            collection.offers.allSatisfy {
                $0.paneSessionName == session && ($0.previewOwnerDeviceID == nil || $0.previewOwnerDeviceID == device)
                    && ($0.createdAt ?? .distantFuture) <= stoppedAt
            }
        }
        guard let latest = collections.first else { return nil }
        let names = Set(files.map { ($0 as NSString).lastPathComponent.lowercased() })
        let text = (question + "\n" + (background ?? "")).lowercased()
        for collection in collections {
            if let index = collection.offers.firstIndex(where: { offer in
                let name = offer.filename.lowercased()
                return names.contains(name) || (text.contains(name) && text.range(
                    of: #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w-]|\.\w)"#,
                    options: .regularExpression) != nil)
            }) {
                return Self(collection: collection, index: index, opensFirst: true)
            }
        }
        return Self(collection: latest, index: 0, opensFirst: mentionsPreview(text))
    }
}
