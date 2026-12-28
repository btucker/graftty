import Foundation
import GrafttyKit
import GrafttyProtocol

/// The same file menu serves a detached window and a terminal tray.
@MainActor
struct FilePreviewNavigation {
    var worktreePath: String
    var worktreePaths: [String] = []
    var entries: [FilePreviewHistory.Entry] = []
    var catalog: [WorktreePreviewCollection] = []
    var canShowInTerminal = false
    var canGoToWorktree = false
    var onSelectEntry: (FilePreviewHistory.Entry) -> Void = { _ in }
    var onOpenCollection: (WorktreePreviewCollection) -> Void = { _ in }
    var onSelectWorktree: (String) -> Void = { _ in }
    var onShowInTerminal: () -> Void = {}
    var onGoToWorktree: () -> Void = {}

    var choices: [Choice] {
        let localIDs = Set(entries.map(\.id))
        let combined = entries.map(Choice.session) + catalog.filter { !localIDs.contains($0.id) }.map(Choice.stored)
        // Old hosts supply no timestamp. Keep their library order stable.
        return combined.enumerated().sorted {
            let lhs = $0.element.createdAt ?? .distantPast
            let rhs = $1.element.createdAt ?? .distantPast
            return lhs == rhs ? $0.offset < $1.offset : lhs > rhs
        }.map(\.element)
    }

    enum Choice: Identifiable {
        case session(FilePreviewHistory.Entry)
        case stored(WorktreePreviewCollection)
        var id: UUID { switch self { case .session(let entry): entry.id; case .stored(let collection): collection.id } }
        var createdAt: Date? { switch self { case .session(let entry): entry.createdAt; case .stored(let collection): collection.createdAt } }
        var title: String { switch self { case .session(let entry): entry.menuTitle; case .stored(let collection): collection.menuTitle } }
    }
}

extension RemoteOpenStore {
    /// Lists and reads this Mac's own previews, like the management request to a paired host.
    static func previewRequest(worktree: String) -> (RemoteOpenRequest) async throws -> RemoteOpenResponse {
        { request in
            switch request {
            case .list: return .offers(await shared.list(worktree: worktree))
            case let .read(id, offset): return .chunk(try await shared.read(id: id, worktree: worktree, offset: offset))
            default: throw Failure.invalidFile
            }
        }
    }
}

@MainActor
enum FilePreviewCollectionLoader {
    static func load(_ collection: WorktreePreviewCollection, sourceURLs: [URL?] = [],
                     request: (RemoteOpenRequest) async throws -> RemoteOpenResponse) async throws -> [FilePreviewFile] {
        guard (1...20).contains(collection.offers.count),
              collection.offers.allSatisfy({ (0...RemoteOpenOffer.maxBytes).contains($0.byteCount) }),
              collection.offers.reduce(0, { $0 + $1.byteCount }) <= FilePreviewLoader.maximumTotalBytes else {
            throw FilePreviewLoader.Failure.tooLarge
        }
        var files: [FilePreviewFile] = []
        for (index, offer) in collection.offers.enumerated() {
            let source = sourceURLs.indices.contains(index) ? sourceURLs[index] : nil
            files.append(try await load(offer, named: offer.filename, sourceURL: source) { offset in
                guard case .chunk(let chunk) = try await request(.read(id: offer.id, offset: offset)) else {
                    throw RemoteOpenStore.Failure.invalidFile
                }
                return chunk
            })
        }
        try Task.checkCancellation()
        return files
    }

    /// Downloads one offered file to a private copy that is quarantined like any other download.
    static func load(_ offer: RemoteOpenOffer, named filename: String, sourceURL: URL? = nil, folderPrefix: String = "graftty-preview-",
                     read: (Int) async throws -> Data) async throws -> FilePreviewFile {
        guard (0...RemoteOpenOffer.maxBytes).contains(offer.byteCount) else { throw FilePreviewLoader.Failure.tooLarge }
        var bytes = Data()
        while bytes.count < offer.byteCount {
            try Task.checkCancellation()
            let chunk = try await read(bytes.count)
            guard !chunk.isEmpty, chunk.count <= RemoteOpenOffer.chunkBytes,
                  chunk.count <= offer.byteCount - bytes.count else { throw RemoteOpenStore.Failure.invalidFile }
            bytes.append(chunk)
        }
        let snapshot = FilePreviewLoader.Snapshot(filename: filename, bytes: bytes)
        return try await Task.detached { try FilePreviewFile(snapshot, sourceURL: sourceURL, folderPrefix: folderPrefix) }.value
    }
}
