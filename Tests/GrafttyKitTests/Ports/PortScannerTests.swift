// Tests/GrafttyKitTests/Ports/PortScannerTests.swift
import Testing
import Foundation
import GrafttyProtocol
@testable import GrafttyKit

actor StubLsofRunner: LsofRunner {
    var output: String?
    var calls: [String] = []
    init(output: String? = "") { self.output = output }
    func run(pids: String) async -> String? {
        calls.append(pids)
        return output
    }
    func setOutput(_ value: String?) { self.output = value }
}

struct StubProcessTreeWalker: ProcessTreeWalking {
    let result: [pid_t]
    func descendants(of root: pid_t) -> [pid_t] { [root] + result }
}

@Suite("PortScanner")
struct PortScannerTests {
    @Test("@spec PORTS-1.7: When no registered pane has a resolved shell PID, the scanner shall skip process and socket enumeration.")
    func unresolvedRootsSkipEnumeration() async {
        struct UnusedWalker: ProcessTreeWalking {
            func descendants(of root: pid_t) -> [pid_t] { Issue.record("unexpected shell scan"); return [] }
            func descendants(rootedAt roots: [pid_t]) -> [pid_t: [pid_t]] { Issue.record("unexpected census"); return [:] }
        }
        let runner = StubLsofRunner()
        let scanner = PortScanner(runner: runner, walker: UnusedWalker())
        await scanner.registerPanePending(PaneSlotID())
        await scanner.tick()
        #expect(await runner.calls.isEmpty)
    }

    @Test func authenticationRetainsBothListenerAddresses() async throws {
        let runner = StubLsofRunner(output: """
        codex 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:43210 (LISTEN)
        codex 1234 alice 24u IPv6 0x2 0t0 TCP [::1]:43210 (LISTEN)
        """)
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        let bindings = await scanner.refreshedBindings(for: [id])
        #expect(Set(bindings.map(\.host)) == ["127.0.0.1", "::1"])
        #expect(await scanner.bindings(for: id).count == 1)
        let authorization = URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2F%5B0%3A0%3A0%3A0%3A0%3A0%3A0%3A1%5D%3A43210%2Fcallback")!
        let authentication = try #require(WorktreeAuthenticationURL(url: authorization))
        #expect(authentication.callbackHost == "::1")
        let listeners = bindings.map { WorktreePort(port: $0.port, scope: .loopback, processName: $0.processName, host: $0.host) }
        #expect(authentication.resolveCallbackHost(in: listeners) == "::1")
        await scanner.unregisterPane(id)
        #expect(await scanner.refreshedBindings(for: [id]).isEmpty)
    }

    @Test func freshBindingsNeverAnswerFromAnEarlierScan() async {
        actor Runner: LsofRunner {
            private(set) var scans = 0
            private var held: CheckedContinuation<Void, Never>?
            var isHolding: Bool { held != nil }
            func run(pids: String) async -> String? {
                scans += 1
                let port = scans == 1 ? 3000 : 4000
                if scans == 1 { await withCheckedContinuation { held = $0 } }
                return "node 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:\(port) (LISTEN)"
            }
            func release() { held?.resume(); held = nil }
        }
        let runner = Runner()
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        let earlier = Task { await scanner.tick() }
        while !(await runner.isHolding) { await Task.yield() }
        let waiting = (0..<40).map { _ in Task { await scanner.freshBindings(for: [id]).map(\.port) } }
        for _ in 0..<100 { await Task.yield() }
        await runner.release()
        for call in waiting { #expect(await call.value == [4000]) }
        await earlier.value
        #expect(await runner.scans <= 3)
    }

    @Test("@spec PORTS-4.6: If a pane is unregistered or its shell is replaced during a port scan, then the application shall discard that scan's obsolete bindings and shall not restore the removed registration.")
    func unregistrationDuringScanDoesNotRestorePorts() async {
        actor SuspendedRunner: LsofRunner {
            var started = false
            var suspended = false
            var continuation: CheckedContinuation<String?, Never>?
            func run(pids: String) async -> String? {
                if !suspended { return "node 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)" }
                started = true
                return await withCheckedContinuation { continuation = $0 }
            }
            func suspend() { suspended = true }
            func finish() {
                continuation?.resume(returning: "node 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)")
                continuation = nil
            }
        }
        for replacement in [0, 1, 2] {
            let runner = SuspendedRunner()
            let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
            let id = PaneSlotID()
            await scanner.registerPane(id, shellPID: 1234)
            await scanner.tick()
            #expect(await scanner.bindings(for: id).count == 1)
            await runner.suspend()
            let scan = Task { await scanner.tick() }
            while !(await runner.started) { await Task.yield() }
            if replacement == 1 { await scanner.registerPane(id, shellPID: 2345) }
            else if replacement == 2 {
                await scanner.unregisterPane(id)
                await scanner.registerPane(id, shellPID: 1234)
            }
            else { await scanner.unregisterPane(id) }
            #expect(await scanner.bindings(for: id).isEmpty)
            await runner.finish()
            await scan.value
            #expect(await scanner.bindings(for: id).isEmpty)
        }
    }

    @Test("@spec PORTS-4.7: If a pending pane is unregistered and registered again while its PID is resolving, then the application shall discard the old resolution and resolve the new registration independently.")
    func replacedPendingRegistrationDiscardsOldResolution() async {
        actor Resolver {
            var started = false
            var continuation: CheckedContinuation<pid_t?, Never>?
            func resolve() async -> pid_t? {
                if started { return 2345 }
                started = true
                return await withCheckedContinuation { continuation = $0 }
            }
            func finish() { continuation?.resume(returning: 1234); continuation = nil }
        }
        let resolver = Resolver()
        let runner = StubLsofRunner(output: """
            node 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
            vite 2345 alice 23u IPv4 0x2 0t0 TCP 127.0.0.1:4000 (LISTEN)
            """)
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        await scanner.setPIDResolver { _ in await resolver.resolve() }
        let id = PaneSlotID()
        await scanner.registerPanePending(id)
        let scan = Task { await scanner.tick() }
        while !(await resolver.started) { await Task.yield() }
        await scanner.unregisterPane(id)
        await scanner.registerPanePending(id)
        await resolver.finish()
        await scan.value
        #expect(await scanner.bindings(for: id).isEmpty)
        await scanner.tick()
        #expect(await scanner.bindings(for: id).map(\.port) == [4000])
    }

    @Test("@spec PORTS-5.7: When opening a worktree port, the application shall refresh discovery before resolving the listener and reject ports whose processes stopped after the last published snapshot.")
    func refreshBeforeOpeningDropsStoppedListener() async {
        let runner = StubLsofRunner(output: "node 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)")
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        #expect(await scanner.bindings(for: id).count == 1)
        await runner.setOutput("")
        #expect(await scanner.refreshedPorts(for: [id]).isEmpty)
        #expect(await runner.calls.count == 2)
    }

    @Test("@spec PORTS-5.8: When different worktrees listen on the same port on separate IPv4 and IPv6 addresses, the application shall preserve each listener's exact address so opening one worktree cannot resolve to the other.")
    func loopbackFamiliesStayDistinct() async {
        let scanner = PortScanner(runner: StubLsofRunner(output: """
            node 1234 alice 23u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
            node 2345 alice 23u IPv6 0x2 0t0 TCP [::1]:3000 (LISTEN)
            node 3456 alice 23u IPv6 0x3 0t0 TCP *:8080 (LISTEN)
            """), walker: StubProcessTreeWalker(result: []))
        let first = PaneSlotID(), second = PaneSlotID(), wildcard = PaneSlotID()
        await scanner.registerPane(first, shellPID: 1234)
        await scanner.registerPane(second, shellPID: 2345)
        await scanner.registerPane(wildcard, shellPID: 3456)
        await scanner.tick()
        #expect(await scanner.bindings(for: first).first?.host == "127.0.0.1")
        #expect(await scanner.bindings(for: second).first?.host == "::1")
        #expect(await scanner.bindings(for: wildcard).first?.host == "::1")
    }

    @Test("@spec PORTS-5.6: When a worktree process listens only on a specific host interface, the application shall retain that listener's address for opening the port rather than assume localhost.")
    func preservesSpecificListenerAddress() async {
        let scanner = PortScanner(runner: StubLsofRunner(output:
            "node 1234 alice 23u IPv4 0x1 0t0 TCP 192.168.1.5:3000 (LISTEN)"), walker: StubProcessTreeWalker(result: []))
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        #expect(await scanner.bindings(for: id).first?.host == "192.168.1.5")
    }

    @Test("""
@spec PORTS-4.1: Registered pane with no listeners produces empty bindings
""")
    func noListenersEmptyBindings() async {
        let runner = StubLsofRunner(output: "")
        let walker = StubProcessTreeWalker(result: [])
        let scanner = PortScanner(runner: runner, walker: walker)
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        let bindings = await scanner.bindings(for: id)
        #expect(bindings.isEmpty)
    }

    @Test("""
@spec PORTS-2.2: Single IPv4 loopback listener becomes one .loopback binding
""")
    func loopbackBinding() async {
        let raw = """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        node    1234 a       23u  IPv4 0x1           0t0   TCP 127.0.0.1:3000 (LISTEN)
        """
        let scanner = PortScanner(
            runner: StubLsofRunner(output: raw),
            walker: StubProcessTreeWalker(result: [])
        )
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        let bindings = await scanner.bindings(for: id)
        #expect(bindings.count == 1)
        #expect(bindings[0].port == 3000)
        #expect(bindings[0].scope == .loopback)
    }

    @Test("""
@spec PORTS-2.1: Same PID with IPv4 + IPv6 binds on same port collapses to one binding
""")
    func dualStackCollapsesToLan() async {
        let raw = """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        node    1234 a       23u  IPv4 0x1           0t0   TCP 0.0.0.0:3000 (LISTEN)
        node    1234 a       24u  IPv6 0x2           0t0   TCP *:3000 (LISTEN)
        """
        let scanner = PortScanner(
            runner: StubLsofRunner(output: raw),
            walker: StubProcessTreeWalker(result: [])
        )
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        let bindings = await scanner.bindings(for: id)
        #expect(bindings.count == 1)
        #expect(bindings[0].port == 3000)
        #expect(bindings[0].scope == .lan)
    }

    @Test("""
@spec PORTS-2.3: Forked workers collapse to one binding with lowest PID
""")
    func forkedWorkersCollapseToLowestPID() async {
        let raw = """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        gunicorn 5000 a       3u   IPv4 0x1           0t0   TCP 127.0.0.1:8000 (LISTEN)
        gunicorn 5001 a       3u   IPv4 0x2           0t0   TCP 127.0.0.1:8000 (LISTEN)
        gunicorn 4999 a       3u   IPv4 0x3           0t0   TCP 127.0.0.1:8000 (LISTEN)
        """
        let scanner = PortScanner(
            runner: StubLsofRunner(output: raw),
            walker: StubProcessTreeWalker(result: [4999, 5000, 5001])
        )
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        let bindings = await scanner.bindings(for: id)
        #expect(bindings.count == 1)
        #expect(bindings[0].pid == 4999)
    }

    @Test("""
@spec PORTS-4.2: Unregister drops the snapshot
""")
    func unregisterDropsSnapshot() async {
        let raw = """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        node    1234 a       23u  IPv4 0x1           0t0   TCP 127.0.0.1:3000 (LISTEN)
        """
        let scanner = PortScanner(
            runner: StubLsofRunner(output: raw),
            walker: StubProcessTreeWalker(result: [])
        )
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        #expect(await scanner.bindings(for: id).count == 1)
        await scanner.unregisterPane(id)
        #expect(await scanner.bindings(for: id).isEmpty)
    }

    @Test("""
@spec PORTS-1.4: Lsof failure leaves snapshot empty
""")
    func lsofFailureEmpty() async {
        let scanner = PortScanner(
            runner: StubLsofRunner(output: nil),
            walker: StubProcessTreeWalker(result: [])
        )
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        #expect(await scanner.bindings(for: id).isEmpty)
    }

    @Test("""
@spec PORTS-1.3: Tick during in-flight scan is dropped (single-flight invariant)
""")
    func ports_1_3_singleFlight() async {
        actor SlowRunner: LsofRunner {
            var calls = 0
            func run(pids: String) async -> String? {
                calls += 1
                try? await Task.sleep(for: .milliseconds(50))
                return ""
            }
        }
        let runner = SlowRunner()
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        await scanner.registerPane(PaneSlotID(), shellPID: 1)
        async let a: () = scanner.tick()
        async let b: () = scanner.tick()
        _ = await (a, b)
        #expect(await runner.calls == 1)
    }

    @Test("""
@spec PORTS-4.5: When a pane is registered before its shell PID can be resolved (e.g., the zmx daemon log has not yet written the `pty spawned` line), the application shall record the pane as pending and re-attempt resolution on scan ticks with bounded backoff for persistently absent sessions until it succeeds; once resolved, the pane shall begin participating in scans.
""")
    func resolvesPendingPaneOnLaterTick() async {
        actor PIDBox {
            var calls = 0
            var pid: pid_t? = nil
            func resolve(_: PaneSlotID) async -> pid_t? {
                calls += 1
                return pid
            }
            func setPID(_ p: pid_t?) { self.pid = p }
        }
        let box = PIDBox()
        let runner = StubLsofRunner(output: """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        node    1234 a       23u  IPv4 0x1           0t0   TCP 127.0.0.1:3000 (LISTEN)
        """)
        let scanner = PortScanner(
            runner: runner,
            walker: StubProcessTreeWalker(result: [])
        )
        await scanner.setPIDResolver { id in await box.resolve(id) }
        let id = PaneSlotID()
        await scanner.registerPanePending(id)

        // Tick 1: resolver returns nil, pane stays pending, no scan output.
        await scanner.tick()
        #expect(await scanner.bindings(for: id).isEmpty)
        #expect(await box.calls == 1)
        #expect(await runner.calls.isEmpty)

        // Resolver now returns a real PID.
        await box.setPID(1234)
        await scanner.tick()

        let bindings = await scanner.bindings(for: id)
        #expect(bindings.count == 1)
        #expect(bindings.first?.port == 3000)
        // Tick 3: pane is resolved, resolver shouldn't be re-queried.
        await scanner.tick()
        #expect(await box.calls == 2)
    }

    @Test("@spec PORTS-1.9: While multiple panes await shell PID resolution, the application shall batch their live-session lookup into one pass per tick and apply bounded backoff to persistently unresolved panes while immediately retrying on re-registration or on-demand port refresh.")
    func batchesPendingPIDResolutionAndAppliesBoundedBackoff() async {
        actor BatchBox {
            var batches: [[PaneSlotID]] = []
            var resolved: [PaneSlotID: pid_t] = [:]
            func resolve(_ ids: [PaneSlotID]) -> [PaneSlotID: pid_t] {
                batches.append(ids)
                var out: [PaneSlotID: pid_t] = [:]
                for id in ids {
                    if let pid = resolved[id] { out[id] = pid }
                }
                return out
            }
            func set(_ id: PaneSlotID, pid: pid_t) { resolved[id] = pid }
        }
        let box = BatchBox()
        let runner = StubLsofRunner(output: """
        node 1111 a 3u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
        vite 2222 a 3u IPv4 0x2 0t0 TCP 127.0.0.1:4000 (LISTEN)
        """)
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        await scanner.setBatchPIDResolver { ids in await box.resolve(ids) }
        let first = PaneSlotID(), second = PaneSlotID()
        await scanner.registerPanePending(first)
        await scanner.registerPanePending(second)

        // Ticks 1..3: fast initial retries, batched into 1 call per tick covering both panes.
        for _ in 0..<3 { await scanner.tick() }
        let firstThree = await box.batches
        #expect(firstThree.count == 3)
        #expect(firstThree.allSatisfy { Set($0) == [first, second] })

        // Tick 4: backed off (skip 1 tick), so no batch call occurs.
        await scanner.tick()
        #expect(await box.batches.count == 3)

        // Tick 5: backoff expires -> 4th batch call; still nil -> skips next 3 ticks.
        await scanner.tick()
        #expect(await box.batches.count == 4)
        await scanner.tick() // Skip 1 of 3
        #expect(await box.batches.count == 4)

        // Re-registering `first` as pending resets its backoff immediately while `second` still has 2 ticks left (1 left after this tick).
        await box.set(first, pid: 1111)
        await scanner.registerPanePending(first)
        await scanner.tick()
        #expect(await box.batches.count == 5)
        #expect(await box.batches.last == [first])
        #expect(await scanner.bindings(for: first).map(\.port) == [3000])

        // On-demand `refreshedBindings` bypasses `second`'s remaining backoff (ticksRemaining == 1) and resolves it immediately.
        await box.set(second, pid: 2222)
        let refreshed = await scanner.refreshedBindings(for: [second])
        #expect(refreshed.map(\.port) == [4000])
        #expect(await scanner.bindings(for: second).map(\.port) == [4000])
    }

    @Test("Concurrent refreshedBindings during an in-flight scan coalesce backed-off pending panes and refreshAll delivers onChange before returning")
    func concurrentRefreshedBindingsCoalesceForcedPendingPanes() async {
        actor GateRunner: LsofRunner {
            var holdFirst = false
            var started = false
            var continuation: CheckedContinuation<String?, Never>?
            var output = """
            node 1111 a 3u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
            vite 2222 a 3u IPv4 0x2 0t0 TCP 127.0.0.1:4000 (LISTEN)
            """
            func holdNext() { holdFirst = true; started = false }
            func run(pids: String) async -> String? {
                if holdFirst {
                    holdFirst = false
                    started = true
                    return await withCheckedContinuation { continuation = $0 }
                }
                return output
            }
            func release() {
                continuation?.resume(returning: output)
                continuation = nil
            }
        }
        actor PIDMap {
            var map: [PaneSlotID: pid_t] = [:]
            func set(_ id: PaneSlotID, pid: pid_t) { map[id] = pid }
            func resolve(_ ids: [PaneSlotID]) -> [PaneSlotID: pid_t] {
                var out: [PaneSlotID: pid_t] = [:]
                for id in ids { if let pid = map[id] { out[id] = pid } }
                return out
            }
        }
        @MainActor final class DeliveredBindings {
            var map: [PaneSlotID: [PortBinding]] = [:]
        }
        let runner = GateRunner()
        let pids = PIDMap()
        let scanner = PortScanner(runner: runner, walker: StubProcessTreeWalker(result: []))
        await scanner.setBatchPIDResolver { ids in await pids.resolve(ids) }
        let delivered = await MainActor.run { DeliveredBindings() }
        await scanner.setOnChange { id, list in delivered.map[id] = list }

        let active = PaneSlotID(), p1 = PaneSlotID(), p2 = PaneSlotID()
        await scanner.registerPane(active, shellPID: 999)
        await scanner.registerPanePending(p1)
        await scanner.registerPanePending(p2)
        // Drive p1 and p2 into backoff (3 misses -> ticksRemaining = 1).
        for _ in 0..<3 { await scanner.tick() }

        // Start a background scan that skips backed-off p1 & p2 and pauses in socket scan.
        await pids.set(p1, pid: 1111)
        await pids.set(p2, pid: 2222)
        await runner.holdNext()
        let bgTick = Task { await scanner.tick() }
        while !(await runner.started) { await Task.yield() }

        // Two concurrent on-demand refreshes arrive while bgTick is in flight.
        async let r1 = scanner.refreshedBindings(for: [p1])
        async let r2 = scanner.refreshedBindings(for: [p2])
        for _ in 0..<10 { await Task.yield() }
        await runner.release()

        let (b1, b2) = await (r1, r2)
        await bgTick.value
        #expect(b1.map(\.port) == [3000])
        #expect(b2.map(\.port) == [4000])

        // `refreshAll()` guarantees `onChange` has already populated the main-actor sink before returning.
        let p3 = PaneSlotID()
        await scanner.registerPane(p3, shellPID: 1111)
        await scanner.refreshAll()
        let published = await MainActor.run { delivered.map[p3]?.map(\.port) ?? [] }
        #expect(published == [3000])
    }

    @Test("""
@spec PORTS-4.4: Tick clears bindings when previous scan had them but new scan has none
""")
    func clearOnDisappearance() async {
        let runner = StubLsofRunner(output: """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        node    1234 a       23u  IPv4 0x1           0t0   TCP 127.0.0.1:3000 (LISTEN)
        """)
        let scanner = PortScanner(
            runner: runner,
            walker: StubProcessTreeWalker(result: [])
        )
        let id = PaneSlotID()
        await scanner.registerPane(id, shellPID: 1234)
        await scanner.tick()
        #expect(await scanner.bindings(for: id).count == 1)
        await runner.setOutput("")
        await scanner.tick()
        #expect(await scanner.bindings(for: id).isEmpty)
    }
}
