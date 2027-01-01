// Sources/GrafttyKit/Ports/ProcessTreeWalker.swift
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public protocol ProcessTreeWalking: Sendable {
    /// All PIDs in the subtree rooted at `root`, inclusive. Returns
    /// `[root]` if no descendants. Returns `[]` if `root` is not a live PID.
    func descendants(of root: pid_t) -> [pid_t]

    /// Bulk variant: returns descendants for many roots at once. Concrete
    /// implementations should share the parent-table build across roots.
    func descendants(rootedAt roots: [pid_t]) -> [pid_t: [pid_t]]
}

public extension ProcessTreeWalking {
    /// Default: call `descendants(of:)` per root. Concrete walkers can
    /// override for shared-cost batching.
    func descendants(rootedAt roots: [pid_t]) -> [pid_t: [pid_t]] {
        var result: [pid_t: [pid_t]] = [:]
        for root in roots { result[root] = descendants(of: root) }
        return result
    }
}

public struct ProcessTreeWalker: ProcessTreeWalking, Sendable {
    public init() {}

    /// All PIDs in the subtree rooted at `root`, inclusive. Returns
    /// `[root]` if no descendants. Returns `[]` if `root` is not a live PID.
    public func descendants(of root: pid_t) -> [pid_t] {
        descendants(rootedAt: [root])[root] ?? []
    }

    public func descendants(rootedAt roots: [pid_t]) -> [pid_t: [pid_t]] {
        guard !roots.isEmpty else { return [:] }
        let children = children()
        let known = Set(children.values.joined())
        var result: [pid_t: [pid_t]] = [:]
        for root in roots {
            // proc_listpids samples in two passes (size, then fill); a PID
            // spawned between them misses the snapshot. Fall back to a
            // direct proc_pidinfo so a freshly-spawned root still resolves.
            guard known.contains(root) || isLive(pid: root) else {
                result[root] = []
                continue
            }
            result[root] = Self.subtree(of: root, children: children)
        }
        return result
    }

    /// Every live process's children, by parent.
    func children() -> [pid_t: [pid_t]] {
        var children: [pid_t: [pid_t]] = [:]
        for (pid, parent) in parentTable() { children[parent, default: []].append(pid) }
        return children
    }

    static func subtree(of root: pid_t, children: [pid_t: [pid_t]]) -> [pid_t] {
        var subtree: [pid_t] = [root]
        var visited: Set<pid_t> = [root]
        var queue: [pid_t] = [root]
        while let next = queue.popLast() {
            for child in children[next, default: []] where visited.insert(child).inserted {
                subtree.append(child)
                queue.append(child)
            }
        }
        return subtree
    }

    private func parentTable() -> [(pid_t, pid_t)] {
        #if os(Linux)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return names.compactMap { name in
            guard let pid = Int32(name), let entry = LinuxProcessStat.read(pid: pid) else { return nil }
            return (pid, entry.parentPID)
        }
        #else
        let nbytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard nbytes > 0 else { return [] }
        let count = Int(nbytes) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: count)
        let written = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buf.baseAddress, Int32(count * MemoryLayout<pid_t>.size))
        }
        guard written > 0 else { return [] }
        let liveCount = min(count, Int(written) / MemoryLayout<pid_t>.size)
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
        var table: [(pid_t, pid_t)] = []
        table.reserveCapacity(liveCount)
        for pid in pids.prefix(liveCount) where pid > 0 {
            var info = proc_bsdshortinfo()
            let r = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size)
            guard r == size else { continue }
            table.append((pid, pid_t(info.pbsi_ppid)))
        }
        return table
        #endif
    }

    private func isLive(pid: pid_t) -> Bool {
        #if os(Linux)
        return LinuxProcessStat.read(pid: pid) != nil
        #else
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
        return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size
        #endif
    }
}
