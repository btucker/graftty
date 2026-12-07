import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Where the host writes a file a phone pasted or dropped, so the pane's
/// shell gets a path it can open. Each upload gets its own folder named for
/// its upload ID, so the file keeps its own name and two uploads never
/// collide. Folders are private to the host's user (0700, files 0600): the
/// shell runs as that user, and on Linux the temporary directory is shared.
///
/// Lifetime: a staged file belongs to the shell that received its path,
/// and the host cannot know when that shell is done with it, so an upload
/// stays for ``staleAge`` and is swept when a later upload is staged
/// (IOS-11.32), the rule `TerminalFileStaging` applies on the phone.
public struct HostFileStaging: Sendable {
    public let root: URL
    public let staleAge: TimeInterval

    /// A per-user `graftty-paste` folder in the host's temporary directory.
    public static var defaultRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-paste-\(getuid())", isDirectory: true)
    }

    public init(root: URL = HostFileStaging.defaultRoot, staleAge: TimeInterval = 24 * 60 * 60) {
        self.root = root
        self.staleAge = staleAge
    }

    public enum StagingError: Error { case untrustedRoot }

    /// Writes `data` as `<root>/<id>/<safe name>` and returns its URL.
    public func stage(_ data: Data, named name: String, id: UUID) throws -> URL {
        try prepareRoot()
        sweep()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(Self.safeName(name))
        guard FileManager.default.createFile(atPath: file.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            try? FileManager.default.removeItem(at: folder)
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    /// IOS-11.31: one path component that cannot leave its folder: the last component
    /// of whatever the phone sent, control characters (C0, DEL, C1, and the
    /// bidi overrides that make a typed path read as another) replaced, a
    /// leading dot replaced so the file is not hidden, and the name cut to
    /// fit a file system's 255-byte limit with its extension kept.
    public static func safeName(_ name: String) -> String {
        let last = name.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        var cleaned = String(last.unicodeScalars.map { scalar -> Character in
            switch scalar.value {
            case 0..<0x20, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: "_"
            default: Character(scalar)
            }
        })
        if cleaned.allSatisfy({ $0 == "." }) { return "file" }
        if cleaned.hasPrefix(".") { cleaned = "_" + cleaned.dropFirst() }
        let limit = 255
        guard cleaned.utf8.count > limit else { return cleaned }
        let ext = (cleaned as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var stem = suffix.isEmpty ? cleaned : String(cleaned.dropLast(suffix.count))
        while stem.utf8.count + suffix.utf8.count > limit { stem.removeLast() }
        return stem + suffix
    }

    /// Creates the root as a private folder, or refuses one another user
    /// created or opened up, since its contents are handed to a shell.
    private func prepareRoot() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: root.path)
        guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw StagingError.untrustedRoot
        }
        if let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 != 0 {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
    }

    /// Removes upload folders last modified more than ``staleAge`` ago.
    private func sweep() {
        let manager = FileManager.default
        let cutoff = Date().addingTimeInterval(-staleAge)
        let folders = (try? manager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if modified < cutoff { try? manager.removeItem(at: folder) }
        }
    }
}
