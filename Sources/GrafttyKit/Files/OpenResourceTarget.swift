import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum OpenResourceTarget: Sendable {
    case web(URL)
    case document(Document)

    public struct Document: Sendable {
        fileprivate let url: URL
        fileprivate let handle: FileHandle
        #if os(macOS)
        public let referenceURL: URL
        public let contentType: UTType
        #endif

        public func snapshot() throws -> FilePreviewLoader.Snapshot {
            try FilePreviewLoader.snapshot(handle, filename: url.lastPathComponent)
        }
    }

    private static let unsafeExtensions: Set<String> = [
        "app", "appex", "bundle", "plugin", "command", "tool", "workflow", "action", "scpt", "scptd",
        "applescript", "terminal", "inetloc", "webloc", "fileloc", "url", "pkg", "mpkg", "shortcut",
        "shortcuts", "sh", "bash", "zsh", "csh", "fish", "py", "rb", "pl", "js", "jxa", "dylib", "so",
        "mobileconfig", "prefpane", "xpc", "automator", "wflow", "itermcolors", "iterm2profile"
    ]

    public static func resolve(_ text: String) throws -> URL {
        switch try prepare(text) {
        case .web(let url): return url
        case .document(let document): return document.url
        }
    }

    public static func prepare(_ text: String) throws -> Self {
        if text.contains("://") {
            guard let url = URL(string: text),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil else {
                throw Failure.unsupportedURL
            }
            return .web(url)
        }
        guard !text.isEmpty, !text.contains("\0") else { throw Failure.unsafeFile }
        let url = URL(fileURLWithPath: (text as NSString).expandingTildeInPath, isDirectory: false)
        var before = stat()
        guard !unsafeExtensions.contains(url.pathExtension.lowercased()), lstat(url.path, &before) == 0,
              before.st_mode & S_IFMT == S_IFREG, before.st_mode & 0o111 == 0 else { throw Failure.unsafeFile }
        let fd = GrafttyPOSIX.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.unsafeFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == before.st_dev, info.st_ino == before.st_ino,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 == 0 else { throw Failure.unsafeFile }
        #if os(macOS)
        // Swift URL converts NSURL file references back to mutable paths. Darwin's
        // volume/inode path keeps Launch Services attached to this open file.
        let reference = URL(fileURLWithPath: "/.vol/\(UInt32(bitPattern: info.st_dev))/\(info.st_ino)", isDirectory: false)
        var pinned = stat()
        guard lstat(reference.path, &pinned) == 0, pinned.st_dev == info.st_dev, pinned.st_ino == info.st_ino else {
            throw Failure.unsafeFile
        }
        let values = try reference.resourceValues(forKeys: [.nameKey, .contentTypeKey, .isAliasFileKey, .isPackageKey])
        let excluded: [UTType] = [.executable, .application, .bundle, .package, .script, .resolvable, .internetLocation]
        guard let name = values.name, !unsafeExtensions.contains((name as NSString).pathExtension.lowercased()),
              values.isAliasFile == false, values.isPackage == false, let type = values.contentType,
              !excluded.contains(where: { type.conforms(to: $0) }) else { throw Failure.unsafeFile }
        return .document(Document(url: url, handle: handle, referenceURL: reference, contentType: type))
        #else
        return .document(Document(url: url, handle: handle))
        #endif
    }

    public enum Failure: LocalizedError {
        case unsupportedURL, unsafeFile
        public var errorDescription: String? {
            switch self {
            case .unsupportedURL: "Use a file path or an HTTP(S) URL without embedded credentials."
            case .unsafeFile: "Choose a regular, non-executable document."
            }
        }
    }
}
