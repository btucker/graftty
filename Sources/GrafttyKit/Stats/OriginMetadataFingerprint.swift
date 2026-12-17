import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-subprocess metadata snapshots of a repository's local Git state used by
/// `WorktreeStatsStore` to invalidate cached default-branch results and
/// deduplicate fetch-induced origin-ref watcher notifications without spawning
/// `git` or triggering iCloud dataless file materialization.
enum OriginMetadataInspector {

    /// Maximum size of tiny Git pointer files (`HEAD`) read when already
    /// materialized on disk.
    private static let maxPointerFileBytes: Int64 = 4096

    /// Tighter upper bound on loose ref entries scanned under
    /// `refs/remotes/origin`. Repositories with more loose origin refs fail
    /// open (`nil`) rather than burning thousands of `fstatat`/`getdirentries`
    /// syscalls just to deduplicate a watcher notification.
    static let defaultMaxEnumeratedEntries = 512

    private static let zeroByte: [UInt8] = [0]
    private static let oneByte: [UInt8] = [1]

    /// Dedicated utility queue for recursive origin-ref metadata scans so they
    /// never block `@MainActor` or contend with `OffMainIO`'s serial inbox queue.
    private static let ioQueue = DispatchQueue(
        label: "com.graftty.origin-metadata",
        qos: .utility,
        attributes: .concurrent
    )

    /// A local remote edit changes the common config even when no refs change.
    static func configSignature(repoPath: String) async -> TeamFileSignature? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let directory = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath)
                continuation.resume(returning: directory.flatMap { TeamFileSignature(path: $0 + "/config") })
            }
        }
    }

    /// Captures metadata that can change the answer of
    /// `GitOriginDefaultBranch.resolveResult(repoPath:)`.
    ///
    /// Tracks only existence (not mtime/inode) for `origin/{main,master,develop}`
    /// when `refs/remotes/origin/HEAD` is absent or non-symbolic, so ordinary
    /// `git fetch` updates advancing an existing default ref do not spuriously
    /// invalidate the cache while adding/removing `origin`, changing
    /// `origin/HEAD`, or creating/deleting fallback refs always do.
    struct DefaultBranchFingerprint: Equatable, Sendable {
        let config: TeamFileSignature?
        let originHeadSignature: TeamFileSignature?
        let originHeadContents: String?
        let packedRefs: TeamFileSignature?
        let reftableList: TeamFileSignature?
        let hasOriginMain: Bool
        let hasOriginMaster: Bool
        let hasOriginDevelop: Bool

        static func capture(repoPath: String) -> Self? {
            guard let commonDir = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) else {
                return nil
            }
            let originDir = commonDir + "/refs/remotes/origin"
            let originHeadPath = originDir + "/HEAD"
            let (headSignature, headContents) = statAndReadSmallFile(path: originHeadPath)
            // When `refs/remotes/origin/HEAD` is a symbolic origin ref,
            // `GitOriginDefaultBranch` resolves directly from it and never
            // probes fallback refs. Skipping fallback existence flags avoids a
            // spurious one-time invalidation when the first `git fetch`
            // materializes a previously packed `origin/main` as a loose ref.
            let checkFallbacks = headContents?.hasPrefix("ref: refs/remotes/origin/") != true
            return Self(
                config: TeamFileSignature(path: commonDir + "/config"),
                originHeadSignature: headSignature,
                originHeadContents: headContents,
                packedRefs: TeamFileSignature(path: commonDir + "/packed-refs"),
                reftableList: TeamFileSignature(path: commonDir + "/reftable/tables.list"),
                hasOriginMain: checkFallbacks && pathExists(originDir + "/main"),
                hasOriginMaster: checkFallbacks && pathExists(originDir + "/master"),
                hasOriginDevelop: checkFallbacks && pathExists(originDir + "/develop")
            )
        }
    }

    /// Compact 32-byte digest of a repository's on-disk `origin` remote-tracking
    /// refs (`refs/remotes/origin`, `packed-refs`, and `reftable/tables.list`).
    /// Used to recognize delayed watcher events (macOS FSEvents or Linux
    /// metadata polling) caused by Graftty's own `performRepoFetch`, while
    /// ensuring any ref update after fetch (including during an in-flight stats
    /// compute) produces a different digest and runs a trailing refresh.
    ///
    /// Deliberately skips `logs/refs/remotes/origin`: every remote-tracking ref
    /// change updates either a loose ref under `refs/remotes/origin`,
    /// `packed-refs`, or `reftable/tables.list`, so walking the parallel reflog
    /// tree only doubled directory/stat syscalls.
    struct OriginRefStateFingerprint: Equatable, Sendable {
        let digest: Data

        static func captureOffMain(
            repoPath: String,
            maxEnumeratedEntries: Int = OriginMetadataInspector.defaultMaxEnumeratedEntries
        ) async -> Self? {
            await withCheckedContinuation { continuation in
                ioQueue.async {
                    continuation.resume(returning: capture(repoPath: repoPath, maxEnumeratedEntries: maxEnumeratedEntries))
                }
            }
        }

        static func capture(
            repoPath: String,
            maxEnumeratedEntries: Int = OriginMetadataInspector.defaultMaxEnumeratedEntries
        ) -> Self? {
            guard let commonDir = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) else {
                return nil
            }
            let originRefsDir = commonDir + "/refs/remotes/origin"
            guard let refs = enumerateSignatures(under: originRefsDir, maxEntries: maxEnumeratedEntries) else {
                return nil
            }
            let headEntry = refs.first { $0.relativePath == "HEAD" }
            let headSignature: TeamFileSignature?
            let headContents: String?
            if let headEntry {
                headSignature = headEntry.signature
                headContents = readSmallFileIfMaterialized(path: originRefsDir + "/HEAD")
            } else {
                headSignature = nil
                headContents = nil
            }
            var hasher = SHA256()
            updateHash(&hasher, tag: "packed", signature: TeamFileSignature(path: commonDir + "/packed-refs"))
            updateHash(&hasher, tag: "reftable", signature: TeamFileSignature(path: commonDir + "/reftable/tables.list"))
            updateHash(&hasher, tag: "headSig", signature: headSignature)
            updateHash(&hasher, tag: "headBody", string: headContents)
            updateHash(&hasher, tag: "refs", entries: refs)
            return Self(digest: Data(hasher.finalize()))
        }
    }

    /// Zero-subprocess check for whether a repository is shallow, matching
    /// `git rev-parse --is-shallow-repository` by inspecting
    /// `<gitCommonDir>/shallow` via `stat(2)`.
    ///
    /// Returns `nil` (deferring to Git) when `GIT_SHALLOW_FILE` is set in the
    /// environment, the repository's common Git directory cannot be resolved
    /// safely without materializing iCloud placeholders, or `shallow` cannot
    /// be stated as a materialized regular file.
    static func isShallowRepository(repoPath: String) -> Bool? {
        guard ProcessInfo.processInfo.environment["GIT_SHALLOW_FILE"] == nil else {
            return nil
        }
        guard let commonDir = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) else {
            return nil
        }
        var st = stat()
        if stat(commonDir + "/shallow", &st) != 0 {
            return errno == ENOENT ? false : nil
        }
        guard MaterializedFilesystemEntry.isRegularFile(st) else {
            return nil
        }
        return st.st_size > 0
    }

    private struct Entry {
        let relativePath: String
        let signature: TeamFileSignature
    }

    private static func pathExists(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0
    }

    private static func statAndReadSmallFile(path: String) -> (TeamFileSignature?, String?) {
        var st = stat()
        guard stat(path, &st) == 0 else { return (nil, nil) }
        let signature = TeamFileSignature(st)
        guard MaterializedFilesystemEntry.isRegularFile(st),
              Int64(st.st_size) <= maxPointerFileBytes,
              let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return (signature, nil)
        }
        return (signature, contents)
    }

    private static func readSmallFileIfMaterialized(path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0,
              MaterializedFilesystemEntry.isRegularFile(st),
              Int64(st.st_size) <= maxPointerFileBytes else {
            return nil
        }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// Bounded POSIX directory walk using `dirfd` + `fstatat` + `openat` + `d_type`
    /// that never descends into iCloud `SF_DATALESS` directories and fails open
    /// (`nil`) on any non-`ENOENT` error, transient `.lock` file, or entry-count
    /// overflow.
    private static func enumerateSignatures(under directory: String, maxEntries: Int) -> [Entry]? {
        var dirStat = stat()
        if lstat(directory, &dirStat) != 0 {
            return (errno == ENOENT || errno == ENOTDIR) ? [] : nil
        }
        if (dirStat.st_mode & S_IFMT) == S_IFLNK {
            if stat(directory, &dirStat) != 0 {
                return (errno == ENOENT || errno == ENOTDIR) ? [] : nil
            }
        }
        // Check SF_DATALESS before open(2) so we never trigger iCloud materialization.
        guard MaterializedFilesystemEntry.isDirectory(dirStat) else {
            return nil
        }
        let rootFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? [] : nil
        }
        var entries: [Entry] = []
        guard walkDirectory(dirFD: rootFD, relativePrefix: "", maxEntries: maxEntries, into: &entries) else {
            return nil
        }
        entries.sort { $0.relativePath < $1.relativePath }
        return entries
    }

    /// Takes ownership of `dirFD` and closes it before returning.
    private static func walkDirectory(
        dirFD: Int32,
        relativePrefix: String,
        maxEntries: Int,
        into entries: inout [Entry]
    ) -> Bool {
        guard let dir = fdopendir(dirFD) else {
            close(dirFD)
            return false
        }
        defer { closedir(dir) }

        let parentFD = dirfd(dir)
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { return false }

        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                return errno == 0
            }
            let namePtr = UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
            // Skip "." and ".." without allocating a Swift String.
            if namePtr[0] == 0x2E { // '.'
                if namePtr[1] == 0 { continue }
                if namePtr[1] == 0x2E && namePtr[2] == 0 { continue }
            }
            if entries.count >= maxEntries {
                return false
            }
            let nameLength = strlen(namePtr)
            if nameLength >= 5 && memcmp(namePtr.advanced(by: nameLength - 5), ".lock", 5) == 0 {
                return false
            }

            var st = stat()
            guard fstatat(parentFD, namePtr, &st, 0) == 0 else { return false }
            let name = String(cString: namePtr)
            let relativePath = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            entries.append(Entry(relativePath: relativePath, signature: TeamFileSignature(st)))

            let dType = Int32(entry.pointee.d_type)
            let isDir: Bool
            if dType == Int32(DT_REG) {
                isDir = false
            } else if dType == Int32(DT_DIR) {
                isDir = true
            } else {
                isDir = (st.st_mode & S_IFMT) == S_IFDIR
            }

            if isDir {
                // Fail open on dataless subdirectories rather than opening them
                // and triggering iCloud materialization.
                guard MaterializedFilesystemEntry.isDirectory(st) else { return false }
                let childFD = openat(parentFD, namePtr, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard childFD >= 0 else { return false }
                guard walkDirectory(dirFD: childFD, relativePrefix: relativePath, maxEntries: maxEntries, into: &entries) else {
                    return false
                }
            }
        }
    }

    private static func updateHash(_ hasher: inout SHA256, tag: String, string: String?) {
        updateString(&hasher, tag)
        hasher.update(data: zeroByte)
        if let string {
            hasher.update(data: oneByte)
            updateString(&hasher, string)
        } else {
            hasher.update(data: zeroByte)
        }
        hasher.update(data: zeroByte)
    }

    private static func updateHash(_ hasher: inout SHA256, tag: String, signature: TeamFileSignature?) {
        updateString(&hasher, tag)
        hasher.update(data: zeroByte)
        if let sig = signature {
            hasher.update(data: oneByte)
            updateSignature(&hasher, sig)
        } else {
            hasher.update(data: zeroByte)
        }
        hasher.update(data: zeroByte)
    }

    private static func updateHash(_ hasher: inout SHA256, tag: String, entries: [Entry]) {
        updateString(&hasher, tag)
        hasher.update(data: zeroByte)
        for entry in entries {
            updateString(&hasher, entry.relativePath)
            hasher.update(data: zeroByte)
            updateSignature(&hasher, entry.signature)
            hasher.update(data: zeroByte)
        }
        hasher.update(data: zeroByte)
    }

    private static func updateString(_ hasher: inout SHA256, _ string: String) {
        var copy = string
        copy.withUTF8 { buffer in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buffer))
        }
    }

    private static func updateSignature(_ hasher: inout SHA256, _ sig: TeamFileSignature) {
        withUnsafeBytes(of: sig.device.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.fileNumber.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.size.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.modificationSeconds.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.modificationNanoseconds.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.changeSeconds.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.changeNanoseconds.littleEndian) { hasher.update(bufferPointer: $0) }
    }
}
