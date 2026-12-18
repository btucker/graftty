#if os(macOS)
import Foundation
import GrafttyProtocol

/// One bounded transfer per live Chat connection. Never publish these files
/// into the worktree catalog, whose audience can include other devices.
@MainActor
final class CloudPreviewTransfer {
    private var snapshots: [UUID: Data] = [:]
    private var preparing = false
    private var sourceProfile: String?
    private var expires = ContinuousClock.now

    func respond(_ request: CloudPreviewRequest, profile: String? = nil, allowed: () -> Bool,
                 load: (String) async throws -> [FilePreviewLoader.Snapshot]) async -> CloudPreviewResponse {
        guard allowed(), !Task.isCancelled else {
            snapshots.removeAll()
            return .unavailable
        }
        switch request {
        case .prepare(let itemID):
            guard !preparing else { return .failure("Another preview is loading.") }
            preparing = true
            sourceProfile = profile
            defer { preparing = false }
            snapshots.removeAll()
            do {
                let files = try await load(itemID)
                guard allowed(), !Task.isCancelled, (1...FilePreviewLoader.maximumFiles).contains(files.count),
                      files.allSatisfy({ $0.bytes.count <= RemoteOpenOffer.maxBytes }),
                      files.reduce(0, { $0 + $1.bytes.count }) <= FilePreviewLoader.maximumTotalBytes else { return .unavailable }
                let group = UUID()
                let offers = files.map { file in
                    let id = UUID()
                    snapshots[id] = file.bytes
                    return RemoteOpenOffer(id: id, filename: file.filename, byteCount: file.bytes.count,
                                           previewKind: "file", previewGroupID: group)
                }
                expires = .now + .seconds(300)
                return .offers(offers)
            } catch {
                guard allowed(), !Task.isCancelled else { return .unavailable }
                return .failure((error as? ProviderError)?.description ?? "Couldn’t download this preview. Try again.")
            }
        case .read(let id, let offset):
            guard sourceProfile == profile, .now < expires, let data = snapshots[id], (0..<data.count).contains(offset) else { return .unavailable }
            let end = min(offset + RemoteOpenOffer.chunkBytes, data.count)
            if end == data.count { snapshots.removeValue(forKey: id) }
            return .chunk(data.subdata(in: offset..<end))
        }
    }
}
#endif
