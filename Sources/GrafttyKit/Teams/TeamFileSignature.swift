import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Identifies an unchanged inbox log or provider registration with one stat.
struct TeamFileSignature: Equatable, Sendable {
    let fileNumber: UInt64
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        fileNumber = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modificationSeconds = Int64(modified.tv_sec)
        modificationNanoseconds = Int64(modified.tv_nsec)
    }
}
