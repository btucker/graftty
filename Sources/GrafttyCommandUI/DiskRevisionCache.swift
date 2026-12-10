#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Bounded, content-addressed disk cache keyed by hex revision hashes (SHA-256).
/// Persists decoded project icons and worktree drawings across app cold launches
/// so clients avoid re-fetching megabytes of static assets on every start.
public struct DiskRevisionCache: Sendable {
    public let directory: URL
    public let maxEntries: Int
    public let maxEntryBytes: Int

    public init(directory: URL, maxEntries: Int = 256, maxEntryBytes: Int = 262_144) {
        self.directory = directory
        self.maxEntries = maxEntries
        self.maxEntryBytes = maxEntryBytes
    }

    public static var defaultIconsDirectory: URL {
        cachesRoot.appendingPathComponent("ProjectIcons", isDirectory: true)
    }

    public static var defaultDrawingsDirectory: URL {
        cachesRoot.appendingPathComponent("WorktreeDrawings", isDirectory: true)
    }

    private static var cachesRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Graftty", isDirectory: true)
    }

    public func read(revision: String) -> Data? {
        guard let url = fileURL(for: revision),
              let data = try? Data(contentsOf: url),
              !data.isEmpty, data.count <= maxEntryBytes else { return nil }
        return data
    }

    public func write(_ data: Data, revision: String) {
        guard !data.isEmpty, data.count <= maxEntryBytes, let url = fileURL(for: revision) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        pruneIfNeeded(fileManager: fm)
    }

    private func fileURL(for revision: String) -> URL? {
        guard !revision.isEmpty, revision.count <= 128,
              revision.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ":") }) else {
            return nil
        }
        // Hash the revision to a fixed-length lowercase hex filename so `:` vs `_`
        // and case-insensitive APFS filenames can never collide.
        let digest = SHA256.hash(data: Data(revision.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".png", isDirectory: false)
    }

    private func pruneIfNeeded(fileManager fm: FileManager) {
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxEntries else { return }
        let sorted = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        for stale in sorted.prefix(urls.count - maxEntries) {
            try? fm.removeItem(at: stale)
        }
    }
}
