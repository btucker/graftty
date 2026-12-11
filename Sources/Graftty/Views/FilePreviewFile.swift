import Darwin
import Foundation
import GrafttyKit
import GrafttyProtocol

/// Owns a local copy until the last tray using it is released. Revisions make a new
/// copy, so a file Quick Look is displaying never changes underneath it.
final class FilePreviewFile: Sendable {
    let url: URL
    let executableSource: Bool
    let sourceURL: URL?
    let webURL: URL?
    private let directory: URL?

    let pairedBrowser: PairedPreviewBrowser?
    let byteCount: Int

    init(_ snapshot: FilePreviewLoader.Snapshot, sourceURL: URL? = nil, pairedBrowser: PairedPreviewBrowser? = nil) throws {
        self.pairedBrowser = pairedBrowser
        byteCount = snapshot.bytes.count
        webURL = snapshot.webURL
        executableSource = snapshot.executable
        self.sourceURL = sourceURL
        guard !snapshot.filename.isEmpty, snapshot.filename != ".", snapshot.filename != "..",
              !snapshot.filename.contains("/"), !snapshot.filename.contains("\0") else {
            throw FilePreviewLoader.Failure.unreadable
        }
        if let webURL {
            directory = nil
            url = webURL
            return
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-preview-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        url = directory.appendingPathComponent(snapshot.filename)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try snapshot.bytes.write(to: url, options: .atomic)
            // External Open uses this immutable copy. Keep Gatekeeper checks even for local originals.
            let quarantine = "0083;" + String(Int(Date().timeIntervalSince1970), radix: 16) + ";Graftty;"
            guard setxattr(url.path, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
    }

    deinit { if let directory { try? FileManager.default.removeItem(at: directory) } }

    var title: String { webURL?.absoluteString ?? url.lastPathComponent }
}
