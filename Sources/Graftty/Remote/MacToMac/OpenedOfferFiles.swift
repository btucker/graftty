import Foundation

/// Files from other Macs that are open in their default apps. Dropping one deletes its private copy.
struct OpenedOfferFiles {
    static let limit = 20
    /// An app may still be reading a file that was opened more recently than this.
    static let minimumAge: Duration = .seconds(600)
    static let folderPrefix = "graftty-offer-"

    private var files: [(file: FilePreviewFile, opened: ContinuousClock.Instant)] = []

    var count: Int { files.count }

    mutating func add(_ file: FilePreviewFile, now: ContinuousClock.Instant = .now) {
        files.append((file, now))
        let excess = files.count - Self.limit
        guard excess > 0 else { return }
        let removable = files.prefix(excess).prefix { $0.opened.duration(to: now) >= Self.minimumAge }.count
        files.removeFirst(removable)
    }

    /// Deletes copies that an earlier launch left behind, except recent ones, which an app may still have open.
    static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory, now: Date = Date()) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders where folder.lastPathComponent.hasPrefix(folderPrefix) {
            guard let modified = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) > 86_400 else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
