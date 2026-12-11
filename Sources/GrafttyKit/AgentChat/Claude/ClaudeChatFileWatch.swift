#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation

/// The session owns one watch per path. An atomic replacement needs a watch on the new inode.
final class ClaudeChatFileWatch {
    private let source: DispatchSourceFileSystemObject
    private let descriptor: Int32

    init?(url: URL, changed: @escaping @Sendable () -> Void) {
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        descriptor = fd
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke], queue: .global(qos: .utility))
        source.setEventHandler(handler: changed)
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    func follows(_ url: URL) -> Bool {
        var opened = stat(), current = stat()
        return fstat(descriptor, &opened) == 0 && stat(url.path, &current) == 0
            && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
    }

    deinit { source.cancel() }
}
#endif
