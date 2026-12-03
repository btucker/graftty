import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Identifies an unchanged inbox log or provider registration with one stat.
struct TeamFileSignature: Equatable, Sendable {
    let device: UInt64
    let fileNumber: UInt64
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let changeSeconds: Int64
    let changeNanoseconds: Int64

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    init(_ info: stat) {
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        #else
        let modified = info.st_mtim
        let changed = info.st_ctim
        #endif
        device = UInt64(truncatingIfNeeded: info.st_dev)
        fileNumber = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modificationSeconds = Int64(modified.tv_sec)
        modificationNanoseconds = Int64(modified.tv_nsec)
        changeSeconds = Int64(changed.tv_sec)
        changeNanoseconds = Int64(changed.tv_nsec)
    }
}
