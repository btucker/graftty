import Foundation
import GrafttyProtocol

/// The preview to read beside a question. Hosts link one to each question. For older hosts,
/// prefer explicit file references over a general reference to Preview, and ignore other
/// panes and later offers.
public struct QuestionDocument: Equatable {
    public let collection: WorktreePreviewCollection
    public let index: Int
    public let opensFirst: Bool

    /// Clients can use this hint before the host has returned its worktree listing.
    public static func hasReference(in context: SidebarWorktreeContext) -> Bool {
        guard context.questionIsStoppedTurn, context.questionPaneID != nil, let question = context.question else { return false }
        if context.questionPreviewID != nil { return true }
        let text = question + "\n" + (context.questionCatchUp ?? "")
        return !context.questionFiles.isEmpty || mentionsPreview(text)
            || text.range(of: #"\w\.\w"#, options: .regularExpression) != nil
    }

    private static func mentionsPreview(_ text: String) -> Bool {
        text.range(of: #"(?<![\w.-])previews?(?![\w-]|\.\w)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func match(in offers: [RemoteOpenOffer], context: SidebarWorktreeContext, device: RemoteDeviceID?) -> Self? {
        guard context.questionIsStoppedTurn, let session = context.questionPaneID, let question = context.question,
              let stoppedAt = context.questionOccurrence?.timestamp else { return nil }
        if let id = context.questionPreviewID,
           let linked = RemoteOpenOffer.previewCollections(in: offers).first(where: { $0.id == id }) {
            let names = Set(context.questionFiles.map(filename))
            let index = linked.offers.firstIndex { names.contains($0.filename.lowercased()) }
            return Self(collection: linked, index: index ?? 0, opensFirst: true)
        }
        return match(in: offers, session: session, device: device, stoppedAt: stoppedAt, question: question,
                     background: context.questionCatchUp, files: context.questionFiles)
    }

    /// Files the question names that `collection` lacks, such as one the host could not read.
    public static func missingFiles(in collection: WorktreePreviewCollection, context: SidebarWorktreeContext) -> [String] {
        let present = Set(collection.offers.map { $0.filename.lowercased() })
        return context.questionFiles.map { ($0 as NSString).lastPathComponent }.filter { !present.contains($0.lowercased()) }
    }

    private static func filename(_ path: String) -> String { (path as NSString).lastPathComponent.lowercased() }

    static func match(in offers: [RemoteOpenOffer], session: String, device: RemoteDeviceID?,
                      stoppedAt: Date, question: String, background: String?, files: [String]) -> Self? {
        let collections = RemoteOpenOffer.previewCollections(in: offers).filter { collection in
            collection.offers.allSatisfy {
                $0.paneSessionName == session && ($0.previewOwnerDeviceID == nil || $0.previewOwnerDeviceID == device)
                    && ($0.createdAt ?? .distantFuture) <= stoppedAt
            }
        }
        guard let latest = collections.first else { return nil }
        let names = Set(files.map(filename))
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
