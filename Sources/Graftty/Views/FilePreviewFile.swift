import Darwin
import Foundation
import GrafttyKit

/// Owns a local copy until the last tray using it is released. Revisions make a new
/// copy, so a file Quick Look is displaying never changes underneath it.
final class FilePreviewFile: Sendable {
    let url: URL
    let executableSource: Bool
    let sourceURL: URL?
    private let directory: URL

    init(_ snapshot: FilePreviewLoader.Snapshot, sourceURL: URL? = nil, folderPrefix: String = "graftty-preview-") throws {
        executableSource = snapshot.executable
        self.sourceURL = sourceURL
        guard !snapshot.filename.isEmpty, snapshot.filename != ".", snapshot.filename != "..",
              !snapshot.filename.contains("/"), !snapshot.filename.contains("\0") else {
            throw FilePreviewLoader.Failure.unreadable
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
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

    deinit { try? FileManager.default.removeItem(at: directory) }
}
