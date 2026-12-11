import AppKit
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import Testing
@testable import Graftty

@MainActor
struct SurfaceScrollbackTests {
    @Test("@spec CONTEXT-33: When the application jumps a Mac terminal to a timeline message, it shall read each loaded scrollback row by absolute screen row, keeping soft-wrapped rows separate, and scroll so the message's row is at the top of the viewport.")
    func readsAbsoluteRowsAndScrollsToTheMessage() async throws {
        _ = NSApplication.shared
        #expect(ghosttyInitWithoutArguments() == 0)
        final class Scrollbar: @unchecked Sendable { var value = ghostty_action_scrollbar_s() }
        let scrollbar = Scrollbar()
        let app = GhosttyApp(config: GhosttyConfig()) { _, action in
            if action.tag == GHOSTTY_ACTION_SCROLLBAR { scrollbar.value = action.action.scrollbar }
            return true
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let view = NSView(frame: window.contentView!.bounds)
        window.contentView = view
        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform.macos.nsview = Unmanaged.passUnretained(view).toOpaque()
        config.scale_factor = 2
        config.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        config.receive_buffer = { _, _, _ in }
        config.receive_resize = { _, _, _, _, _ in }
        let surface = try #require(ghostty_surface_new(app.app, &config))
        window.orderBack(nil)
        defer { window.orderOut(nil); ghostty_surface_free(surface); withExtendedLifetime(app) {} }
        let columns = Int(ghostty_surface_size(surface).columns)
        try #require(columns > 10)
        let wrapped = String(repeating: "w", count: columns * 2 + 3)
        var lines = (0..<40).map { String(format: "filler-%02d", $0) }
        // Styled text checks that every build reads plain row text.
        lines += [wrapped, "> \u{1B}[1;32mPlease fix\u{1B}[0m the sidebar layout", "⏺ Looking now."]
        lines += (40..<80).map { String(format: "filler-%02d", $0) }
        let data = Data(lines.joined(separator: "\r\n").utf8)
        data.withUnsafeBytes { ghostty_surface_write_buffer(surface, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), UInt($0.count)) }
        for _ in 0..<100 where scrollbar.value.total < UInt64(lines.count + 2) {
            app.tick()
            try await Task.sleep(for: .milliseconds(10))
        }
        let total = Int(scrollbar.value.total)
        let reader = MacPagedSurface(surface)
        defer { reader.close() }
        let decode = SurfaceHandle.captureScrollback(surface, reader: reader, total: total, limit: ScrollbackMap.readLimit)
        let snapshot = try #require(await Task.detached { decode() }.value)
        #expect(snapshot.rows.count == total && snapshot.firstRow == 0)
        // The wrapped line occupies three rows, so the prompt is row 43, not 41.
        #expect(snapshot.rows[43] == "> Please fix the sidebar layout")
        let decodeTail = SurfaceHandle.captureScrollback(surface, reader: reader, total: total, limit: 10)
        let tail = try #require(decodeTail())
        #expect(tail.firstRow == total - 10 && tail.rows == Array(snapshot.rows.suffix(10)))
        let decodeFrom = SurfaceHandle.captureScrollback(surface, reader: reader, total: total, fromRow: 40, limit: ScrollbackMap.readLimit)
        let slice = try #require(await Task.detached { decodeFrom() }.value)
        #expect(slice.firstRow == 40 && slice.rows == Array(snapshot.rows[40...]))
        #expect(slice.rows[3] == "> Please fix the sidebar layout")
        #if GRAFTTY_PAGED_HISTORY
        let initialState = try #require(SurfaceHandle.scrollbackState(surface))
        #expect(initialState.totalRows == total)
        #expect(initialState.columns == columns)
        #expect(initialState.historyDiscardGeneration != nil)
        #expect(initialState.historyReflowGeneration != nil)
        #expect(initialState.historyPrependGeneration != nil)
        #expect(initialState.screenGeneration != nil)
        #endif
        let map = ScrollbackMap.locate([.init(eventID: "a", kind: .input, text: "Please fix the sidebar layout")], in: snapshot)
        let row = try #require(map.row(for: "a"))
        #expect(row == 43)
        SurfaceHandle.scroll(surface, toRow: row)
        var text = ghostty_text_s()
        let top = ghostty_selection_s(
            top_left: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: 0),
            bottom_right: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(columns - 1), y: 0),
            rectangle: false)
        try #require(ghostty_surface_read_text(surface, top, &text))
        defer { ghostty_surface_free_text(surface, &text) }
        let topRow = text.text.map { String(decoding: Data(bytes: $0, count: Int(text.text_len)), as: UTF8.self) }
        #expect(topRow == "> Please fix the sidebar layout")
        #if GRAFTTY_PAGED_HISTORY
        // Verify multi-chunk plain-history assembly (> 1 chunk) preserves ascending row order.
        let chunkSize = ScrollbackRows.plainRowChunkSize(columns: columns)
        let multiLines = (0..<(chunkSize + 120)).map { String(format: "multi-%04d", $0) }
        let multiData = Data(("\r\n" + multiLines.joined(separator: "\r\n")).utf8)
        multiData.withUnsafeBytes { ghostty_surface_write_buffer(surface, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), UInt($0.count)) }
        let expectedMinTotal = total + multiLines.count
        var multiState = try #require(SurfaceHandle.scrollbackState(surface))
        for _ in 0..<100 where multiState.totalRows < expectedMinTotal {
            app.tick()
            try await Task.sleep(for: .milliseconds(10))
            if let current = SurfaceHandle.scrollbackState(surface) { multiState = current }
        }
        try #require(multiState.totalRows >= expectedMinTotal)
        let multiDecode = SurfaceHandle.captureScrollback(surface, reader: reader, total: nil, fromRow: 0, limit: ScrollbackMap.readLimit)
        let multiSnap = try #require(await Task.detached { multiDecode() }.value)
        #expect(multiSnap.rows.count == multiState.totalRows)
        #expect(multiSnap.rows[43] == "> Please fix the sidebar layout")
        #expect(multiSnap.rows.contains("multi-0000"))
        #expect(multiSnap.rows.contains(String(format: "multi-%04d", chunkSize + 119)))
        // Verify explicit total > stamp.totalRows returns nil instead of blank rows.
        let invalidDecode = SurfaceHandle.captureScrollback(surface, reader: reader, total: multiState.totalRows + 50, fromRow: 0, limit: 100)
        #expect(invalidDecode() == nil)
        let extra = Data("\r\nnew output".utf8)
        extra.withUnsafeBytes { ghostty_surface_write_buffer(surface, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), UInt($0.count)) }
        #expect(decode() == nil, "discard the old physical row map when output moves the grid")
        // Verify reflow generation increments on width resize and discard generation increments on ED 3.
        let beforeResize = try #require(SurfaceHandle.scrollbackState(surface))
        let narrowWidth = UInt32(max(200, Int(ghostty_surface_size(surface).width_px) - 200))
        ghostty_surface_set_size(surface, narrowWidth, ghostty_surface_size(surface).height_px)
        var afterResize = beforeResize
        for _ in 0..<100 where afterResize.columns == beforeResize.columns {
            app.tick()
            try await Task.sleep(for: .milliseconds(10))
            if let current = SurfaceHandle.scrollbackState(surface) { afterResize = current }
        }
        #expect(afterResize.columns != beforeResize.columns)
        #expect(afterResize.historyReflowGeneration != beforeResize.historyReflowGeneration)
        let eraseScrollback = Data("\u{1b}[3J".utf8)
        eraseScrollback.withUnsafeBytes { ghostty_surface_write_buffer(surface, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), UInt($0.count)) }
        let afterErase = try #require(SurfaceHandle.scrollbackState(surface))
        #expect(afterErase.historyDiscardGeneration != afterResize.historyDiscardGeneration)
        reader.close()
        #expect(decode() == nil, "a retired surface rejects a queued history scan")
        #endif
    }
}
