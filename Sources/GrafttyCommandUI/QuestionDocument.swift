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
        guard context.questionIsStoppedTurn, let question = context.question else { return false }
        if context.questionPreviewID != nil { return true }
        guard context.questionPaneID != nil else { return false }
        let text = question + "\n" + (context.questionCatchUp ?? "")
        return !context.questionFiles.isEmpty || mentionsPreview(text)
            || text.range(of: #"\w\.\w"#, options: .regularExpression) != nil
    }

    private static func mentionsPreview(_ text: String) -> Bool {
        text.range(of: #"(?<![\w.-])previews?(?![\w-]|\.\w)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func match(in offers: [RemoteOpenOffer], context: SidebarWorktreeContext, device: RemoteDeviceID?) -> Self? {
        guard context.questionIsStoppedTurn, let question = context.question,
              let stoppedAt = context.questionOccurrence?.timestamp else { return nil }
        // The link needs no pane route, which a reconnecting host or a closed pane lacks.
        if let id = context.questionPreviewID,
           let linked = RemoteOpenOffer.previewCollections(in: offers).first(where: { $0.id == id }) {
            let names = Set(context.questionFiles.map(filename))
            let index = linked.offers.firstIndex { names.contains($0.filename.lowercased()) }
            return Self(collection: linked, index: index ?? 0, opensFirst: true)
        }
        guard let session = context.questionPaneID else { return nil }
        return match(in: offers, session: session, device: device, stoppedAt: stoppedAt, question: question,
                     background: context.questionCatchUp, files: context.questionFiles)
    }

    /// Whether this document should take the place of the one already open for the question.
    public func replaces(_ shown: RemoteOpenOffer, for context: SidebarWorktreeContext) -> Bool {
        guard let offer = collection.offers.last else { return false }
        if shown.id == offer.id { return shown.contentRevision != offer.contentRevision }
        return collection.id == context.questionPreviewID
    }

    /// The downloaded files that this device can show, and which one to open first. Nil when it can show none.
    public func showable(_ files: [URL], canPreview: (URL) -> Bool) -> (files: [URL], index: Int)? {
        let shown = files.indices.filter { canPreview(files[$0]) }
        return shown.isEmpty ? nil : (shown.map { files[$0] }, shown.firstIndex(of: index) ?? 0)
    }

    /// Files the question names that a document with these files lacks, such as one the host could not read.
    public static func missingFiles(in filenames: [String], context: SidebarWorktreeContext) -> [String] {
        var present = filenames.map { $0.lowercased() }
        return context.questionFiles.map { ($0 as NSString).lastPathComponent }.filter { name in
            // Files from different folders can share a name, so each one accounts for a single file.
            guard let index = present.firstIndex(of: name.lowercased()) else { return true }
            present.remove(at: index)
            return false
        }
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
