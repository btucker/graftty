import SwiftUI
import QuartzCore

struct PhaseResult: Codable {
    var phase: String
    var stallWall = 0.0, stallCPU = 0.0
    var over50CPU = 0
    var rowsKept = 0
    var redrawsPerUpdate: Double?
    var movement: Double?
    var endGap: Double?
    var stepsSeen: Int?
}

@MainActor final class Harness {
    private let list: TrialList
    private var data: TrialData
    private var rows: [TrialRow]
    private var results: [PhaseResult] = []
    private var current = PhaseResult(phase: "")
    private var startWall = 0.0, startCPU = 0.0, isOpen = false
    private var observers: [CFRunLoopObserver] = []

    init(list: TrialList, split: Bool) {
        self.list = list
        data = TrialData(split: split)
        rows = data.rows
        observe(.afterWaiting, CFIndex.min) { $0.begin() }
        observe(.beforeTimers, CFIndex.min) { $0.end(); $0.begin() }
        observe(.beforeWaiting, CFIndex.max) { $0.end() }
    }

    private func observe(_ activity: CFRunLoopActivity, _ order: CFIndex, _ action: @escaping @MainActor (Harness) -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [unowned self] _, _ in MainActor.assumeIsolated { action(self) } }!
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        observers.append(observer)
    }

    private static var cpu: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
    private func begin() { isOpen = true; startWall = CACurrentMediaTime() * 1000; startCPU = Self.cpu }
    private func end() {
        guard isOpen else { return }
        isOpen = false
        let cpu = Self.cpu - startCPU
        current.stallWall = max(current.stallWall, CACurrentMediaTime() * 1000 - startWall)
        current.stallCPU = max(current.stallCPU, cpu)
        if cpu > 50 { current.over50CPU += 1 }
        current.rowsKept = max(current.rowsKept, Tally.probes.allObjects.count)
    }

    /// Prints how far a row moved in each frame while someone else flicks the list.
    func watchFlicks() async -> [PhaseResult] {
        list.show(rows)
        await wait(1)
        list.jump(to: "r200-you")
        print("READY"); fflush(stdout)
        for _ in 0 ..< 700 {
            let before = list.scrollView.map { _ in offset } ?? 0
            noteStepQuietly()
            await wait(1.0 / 60)
            if let tracked, let now = tracked.probe.top, tracked.probe.rowID == tracked.id, abs(now - tracked.top) > 0.01 {
                print(String(format: "FLICK row %.1f offset %.1f", now - tracked.top, offset - before))
            }
        }
        return []
    }

    private func noteStepQuietly() { let phase = current; let seen = steps; tracked = nil; noteStep(0); current = phase; steps = seen }

    func runHard() async -> [PhaseResult] {
        list.show(rows)
        await wait(1)
        await phase("20 jumps") {
            var missed = 0.0, worst = 0.0
            for index in 0 ..< 20 {
                let id = "r\((index * 137 + 41) % 290)-you"
                self.list.jump(to: id)
                await self.wait(0.25)
                let error = self.top(id).map { abs($0 - self.viewportTop) }
                if (error ?? 9_999) > 1 { missed += 1; print("MISSED \(id) by \(error.map { "\($0)" } ?? "not on screen") at \(self.offset), showing \(self.onScreenProbe?.rowID ?? "nothing")") }
                worst = max(worst, error ?? 9_999)
            }
            self.current.movement = worst
            self.current.endGap = missed
        }
        await phase("read: rows just above grow") {
            self.list.jump(to: "r200-you")
            await self.wait(0.5)
            await self.scroll(ticks: 10, by: 20)
            self.current.movement = nil
            await self.reading {
                let top = self.rows.firstIndex { $0.id == "r200-you" }!
                for index in 0 ..< 12 {
                    let target = top - index % 4
                    guard self.rows[target].id != "r200-you" else { continue }
                    self.rows[target].version += 1
                    self.rows[target].kind = .answer([.paragraph(self.data.text(300 + index * 60, seed: index))])
                    self.list.show(self.rows)
                    await self.wait(0.1)
                }
            }
        }
        await phase("read: scroll up through changed rows") { await self.scroll(ticks: 60, by: -40) }
        await phase("read: side panel opens") {
            await self.reading {
                let frame = self.list.view.frame
                for step in 1 ... 12 {
                    self.list.view.frame.size.width = frame.width * (1 - CGFloat(step) * 0.03)
                    self.list.show(self.rows)
                    await self.wait(0.016)
                }
                await self.wait(0.3)
            }
        }
        await phase("read: scroll while text arrives") {
            let arriving = Task { @MainActor in await self.stream(60, every: 0.03, characters: 60) }
            await self.scroll(ticks: 120, by: -40)
            arriving.cancel()
        }
        return results
    }

    func run() async -> [PhaseResult] {
        await phase("open") { self.list.show(self.rows); await self.wait(2) }
        await phase("scroll up 24,000 pt") { self.list.following = false; await self.scroll(ticks: 300, by: -80) }
        if CommandLine.arguments.contains("brief") { return results }
        await phase("scroll down 24,000 pt") { await self.scroll(ticks: 300, by: 80) }
        await phase("jump to the middle") {
            self.list.jump(to: "r150-you")
            await self.wait(1)
            self.current.movement = self.top("r150-you").map { abs($0 - self.viewportTop) }
            print("LANDED \(self.onScreenProbe?.rowID ?? "nowhere"), wanted r150-you; off by \(self.current.movement ?? -1)")
        }
        await phase("jump to the start") {
            self.list.jump(to: "r0-you")
            await self.wait(1)
            self.current.movement = self.top("r0-you").map { abs($0 - self.viewportTop) }
        }
        await phase("follow 100 updates") { await self.follow(); await self.stream(100, every: 0.1, characters: 60) }
        await phase("follow a 20,000 character answer") {
            let text = self.data.answer(id: "long", blocks: self.data.paragraphs(characters: 20_000))
            self.rows += text
            self.list.show(self.rows)
            await self.stream(50, every: 0.05, characters: 20)
        }
        await phase("read: jump back") { self.list.jump(to: "r200-you"); await self.wait(1); await self.scroll(ticks: 20, by: 7) }
        await phase("read: 200 updates below") { await self.reading { await self.stream(200, every: 0.03, characters: 60) } }
        await phase("read: 20 rows above change") {
            await self.reading {
                for index in 0 ..< 20 {
                    let target = self.rows.firstIndex { $0.id == "r\(199 - index)-steps" }!
                    self.rows[target].version += 1
                    self.rows[target].kind = .steps((0 ..< 30).map { "step \($0)" }, open: true)
                    self.list.show(self.rows)
                    await self.wait(0.1)
                }
            }
        }
        await phase("read: 50 earlier rows load") {
            await self.reading { self.rows = self.data.earlier(50) + self.rows; self.list.show(self.rows); await self.wait(1) }
        }
        await phase("open 2,000 steps") {
            self.list.jump(to: TrialData.longStepsID)
            await self.wait(1)
            let target = self.rows.firstIndex { $0.id == TrialData.longStepsID }!
            self.rows.replaceSubrange(target ... target, with: self.data.longSteps(open: true))
            self.list.show(self.rows)
            await self.wait(2)
        }
        return results
    }

    private func phase(_ name: String, _ work: () async -> Void) async {
        await wait(0.3)
        current = PhaseResult(phase: name)
        steps = 0
        await work()
        results.append(current)
    }

    private func follow() async { list.following = true; list.show(rows); await wait(1); current = PhaseResult(phase: current.phase) }

    private func stream(_ count: Int, every seconds: Double, characters: Int) async {
        let bodies = Tally.total
        var gap = 0.0
        for index in 0 ..< count {
            let last = rows.count - 1
            guard case .answer(var blocks) = rows[last].kind, case .paragraph(let text) = blocks.last else { return }
            blocks[blocks.count - 1] = .paragraph(text + data.text(characters, seed: index))
            rows[last].kind = .answer(blocks)
            rows[last].version += 1
            list.show(rows)
            await wait(seconds)
            if list.following { gap = max(gap, distanceToEnd) }
        }
        current.redrawsPerUpdate = Double(Tally.total - bodies) / Double(count)
        if list.following { current.endGap = gap }
    }

    private func reading(_ work: @escaping () async -> Void) async {
        guard let probe = onScreenProbe, let start = probe.top else { current.movement = -1; return }
        let id = probe.rowID
        var worst = 0.0
        let watch = Task { @MainActor in
            while !Task.isCancelled {
                worst = max(worst, top(id).map { abs($0 - start) } ?? 9_999)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        await work()
        watch.cancel()
        current.movement = worst
    }

    private var tracked: (probe: ProbeView, id: String, top: CGFloat, offset: CGFloat)?

    /// A row on screen has to move by exactly the distance scrolled, whatever the heights above it turn out to be.
    private func noteStep(_ points: CGFloat) {
        if let tracked, tracked.probe.rowID == tracked.id, let now = tracked.probe.top, !tracked.probe.isHiddenOrHasHiddenAncestorCompat {
            let moved = tracked.top - now
            if abs(abs(moved) - abs(points)) > 1, abs(moved) > 0.5 { print("JUMPED \(tracked.id) from \(tracked.top) to \(now); offset \(tracked.offset) to \(offset); other copies at \(Tally.probes.allObjects.filter { $0.rowID == tracked.id && $0 !== tracked.probe }.map { $0.top ?? -1 })") }
            if abs(moved) > 0.5 { steps += 1; current.movement = max(current.movement ?? 0, abs(moved - points)) }
        }
        current.stepsSeen = steps
        let middle = viewportTop + list.view.bounds.height / 2
        tracked = Tally.probes.allObjects.filter { $0.top != nil && !$0.isHiddenOrHasHiddenAncestorCompat }
            .min { abs($0.top! - middle) < abs($1.top! - middle) }.map { ($0, $0.rowID, $0.top!, offset) }
    }

    private var steps = 0
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
    private func top(_ id: String) -> CGFloat? { Tally.probes.allObjects.first { $0.rowID == id && $0.top != nil && !$0.isHiddenOrHasHiddenAncestorCompat }?.top }

    private var onScreenProbe: ProbeView? {
        Tally.probes.allObjects.filter { ($0.top ?? -1) > viewportTop + 20 && !$0.isHiddenOrHasHiddenAncestorCompat }.min { $0.top! < $1.top! }
    }

    #if os(macOS)
    private var offset: CGFloat { list.scrollView?.contentView.bounds.minY ?? -1 }
    private var viewportTop: CGFloat { list.view.window!.frame.height - list.view.convert(list.view.bounds, to: nil).maxY }
    private var distanceToEnd: Double {
        guard let scroll = list.scrollView, let document = scroll.documentView else { return -1 }
        return abs(document.frame.height - scroll.contentView.bounds.maxY)
    }
    private func scroll(ticks: Int, by points: CGFloat) async {
        tracked = nil
        for _ in 0 ..< ticks {
            if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-points), wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)) {
                list.scrollView?.scrollWheel(with: event)
            }
            await wait(1.0 / 60)
            noteStep(points)
        }
    }
    #else
    private var offset: CGFloat { list.scrollView?.contentOffset.y ?? -1 }
    private var viewportTop: CGFloat { list.view.convert(list.view.bounds, to: nil).minY }
    private var distanceToEnd: Double {
        guard let scroll = list.scrollView else { return -1 }
        return abs(scroll.contentSize.height - scroll.contentOffset.y - scroll.bounds.height)
    }
    private func scroll(ticks: Int, by points: CGFloat) async {
        tracked = nil
        for _ in 0 ..< ticks {
            if let scroll = list.scrollView {
                let limit = max(0, scroll.contentSize.height - scroll.bounds.height)
                scroll.contentOffset.y = min(max(0, scroll.contentOffset.y + points), limit)
            }
            await wait(1.0 / 60)
            noteStep(points)
        }
    }
    #endif
}

extension ProbeView {
    /// Reused cells stay in the window, hidden.
    var isHiddenOrHasHiddenAncestorCompat: Bool {
        var view: PlatformView? = self
        while let current = view { if current.isHidden { return true }; view = current.superview }
        return false
    }
}
