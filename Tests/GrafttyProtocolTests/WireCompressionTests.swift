import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("WireCompression")
struct WireCompressionTests {
    @Test("@spec REMOTE-36.1: When wire compression encodes JSON, terminal, or snapshot payloads, it shall round-trip losslessly, avoid expanding incompressible payloads, and reject decompressed outputs exceeding the caller's maximum byte limit.")
    func roundTripBoundsAndIncompressibleBehavior() throws {
        let entries = (0..<60).map { index in
            #"{"path":"/Users/dev/project/worktree-\#(index)","displayName":"worktree-\#(index)","displayBranch":"feat/opt-\#(index)","state":"running","isMainCheckout":false,"prBadge":{"number":\#(100 + index),"state":"open","checks":"passing"}}"#
        }.joined(separator: ",")
        let json = Data("{\"type\":\"snapshot\",\"worktrees\":[\(entries)]}".utf8)

        let deflated = try WireCompression.deflate(json)
        #expect(deflated.count * 4 < json.count) // >75% reduction
        #expect(try WireCompression.inflate(deflated) == json)

        let gzipped = try WireCompression.gzip(json)
        #expect(gzipped.prefix(2) == Data([0x1f, 0x8b]))
        #expect(gzipped.count * 4 < json.count)
        #expect(try WireCompression.gunzip(gzipped) == json)

        let framedLarge = WireCompressedFrame.encode(json)
        #expect(framedLarge.first == WireCompressedFrame.deflateFlag)
        #expect(framedLarge.count * 4 < json.count)
        #expect(try WireCompressedFrame.decode(framedLarge) == json)

        let tiny = Data(#"{"type":"pong"}"#.utf8)
        let framedTiny = WireCompressedFrame.encode(tiny)
        #expect(framedTiny.first == WireCompressedFrame.rawFlag)
        #expect(framedTiny.count == tiny.count + 1)
        #expect(try WireCompressedFrame.decode(framedTiny) == tiny)

        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var random = Data(capacity: 2048)
        for _ in 0..<2048 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            random.append(UInt8(truncatingIfNeeded: state >> 56))
        }
        let framedRandom = WireCompressedFrame.encode(random)
        #expect(framedRandom.first == WireCompressedFrame.rawFlag)
        #expect(try WireCompressedFrame.decode(framedRandom) == random)

        let zeros = Data(repeating: 0x41, count: 64 * 1024)
        let bomb = WireCompressedFrame.encode(zeros)
        #expect(bomb.count < 512)
        #expect(throws: WireCompressionError.outputLimitExceeded) {
            _ = try WireCompressedFrame.decode(bomb, maxOutputBytes: 4096)
        }
        #expect(throws: WireCompressionError.invalidFrame) {
            _ = try WireCompressedFrame.decode(Data([0xFF, 0x01]))
        }
    }

    @Test("@spec REMOTE-36.2: When streaming terminal output uses persistent deflate compression, each flushed chunk shall decompress immediately in order while retaining the sliding dictionary across chunks.")
    func streamingDeflateRetainsDictionaryAcrossChunks() throws {
        let encoder = try WireDeflateStream()
        let decoder = try WireInflateStream()

        let repeatedLine = Data("\u{1b}[38;5;75mBuilding target GrafttyProtocol (swiftc -O -warnings-as-errors)\u{1b}[0m\r\n".utf8)
        var totalRaw = 0
        var totalWire = 0
        for i in 0..<40 {
            let chunk = repeatedLine + Data("step \(i): compiling Sources/GrafttyProtocol/WireCompression.swift\r\n".utf8)
            totalRaw += chunk.count
            let compressed = try encoder.compress(chunk)
            totalWire += compressed.count
            let restored = try decoder.decompress(compressed)
            #expect(restored == chunk)
        }
        #expect(totalWire * 5 < totalRaw) // >80% reduction
    }

    @Test("@spec REMOTE-36.3: When TeamRPCEnvelope encodes in binary mode, the wire frame shall avoid base64 JSON expansion while decodeAuto accepts both binary and legacy JSON envelopes, and shared JSON encoding shall omit slash escaping.")
    func binaryTeamEnvelopeAndUnescapedSlashes() throws {
        let payload = Data(repeating: 0x2F, count: 4096) // slashes in raw/base64 payloads
        let envelope = TeamRPCEnvelope(kind: .request, requestID: UUID(), payload: payload)
        let binary = envelope.encodeBinary()
        let json = try JSONEncoder.shared.encode(envelope)
        #expect(binary.count == payload.count + 21)
        #expect(binary.count * 4 < json.count * 3 + 256) // >25% smaller than base64 JSON
        #expect(try TeamRPCEnvelope.decodeAuto(binary) == envelope)
        #expect(try TeamRPCEnvelope.decodeAuto(json) == envelope)
        #expect(!String(decoding: json, as: UTF8.self).contains(#"\/"#))

        let imageMsg = WebControlEnvelope.imagePaste(.chunk(id: UUID(), offset: 0, data: Data(repeating: 0xFF, count: 128)))
        let encodedControl = imageMsg.encoded()
        #expect(!encodedControl.contains(#"\/"#))
    }

    @Test("@spec REMOTE-36.4: When panes-state carries lightweight host resource telemetry or keepalive probes on v2z channels, PanesStateMessage shall round-trip resources, ping, and pong frames independently of full snapshots.")
    func panesStateResourcesAndKeepaliveRoundTrip() throws {
        let sample = HostResourceSnapshot(sampledAt: 1_750_000_000, cpuCount: 8, cpuUtilization: 0.35,
                                          memoryTotalBytes: 16_000_000_000, memoryAvailableBytes: 8_000_000_000,
                                          diskPath: "/work", diskAvailableBytes: 50_000_000_000, activeWorktrees: 3)
        for msg in [PanesStateMessage.resources(sample), .ping, .pong] {
            let encoded = try JSONEncoder.shared.encode(msg)
            #expect(encoded.count < 320)
            #expect(try JSONDecoder.shared.decode(PanesStateMessage.self, from: encoded) == msg)
        }
    }

    @Test("@spec CHROME-3.9: When Chrome frames cross chrome-tabs-v2, binary encoding shall transmit raw JPEG bytes without base64 expansion, decodeAuto shall accept both binary and legacy JSON responses, and frame polls with matching lastSequence shall preserve frameUnchanged compatibility.")
    func chromeBinaryAndLastSequenceCompatibility() throws {
        let jpeg = Data((0..<(128 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 13) })
        let response = ChromeTabResponse(state: ChromeTabState(
            tabs: [ChromeTab(id: "t1", title: "Login", url: "https://example.com/auth")],
            selectedTabID: "t1",
            frame: ChromeTabFrame(tabID: "t1", jpeg: jpeg, sequence: 7, width: 1024, height: 768, viewportID: 2),
            canGoBack: true, canGoForward: false, width: 1024, height: 768, viewportID: 2
        ))
        let binary = try response.encodedBinary()
        let json = try response.encoded()
        #expect(binary.count < jpeg.count + 512)
        #expect(binary.count * 4 < json.count * 3 + 1024) // eliminates +33% base64
        #expect(try ChromeTabResponse.decodeAuto(binary) == response)
        #expect(try ChromeTabResponse.decodeAuto(json) == response)

        // Legacy frame action (no lastSequence) decodes cleanly and new action omits nil lastSequence
        let legacyAction = Data(#"{"frame":{"tabID":"t1"}}"#.utf8)
        #expect(try JSONDecoder.shared.decode(ChromeTabAction.self, from: legacyAction) == .frame(tabID: "t1", lastSequence: nil))
        let newAction = ChromeTabAction.frame(tabID: "t1", lastSequence: 7)
        #expect(try JSONDecoder.shared.decode(ChromeTabAction.self, from: JSONEncoder.shared.encode(newAction)) == newAction)

        let unchanged = ChromeTabResponse(state: ChromeTabState(
            tabs: [ChromeTab(id: "t1", title: "Login", url: "https://example.com/auth")],
            selectedTabID: "t1", frame: nil, frameUnchanged: true
        ))
        let unchangedEncoded = try unchanged.encodedBinary()
        #expect(unchangedEncoded.count < 300)
        #expect(try ChromeTabResponse.decodeAuto(unchangedEncoded) == unchanged)
    }

    @Test("@spec TERM-12.82: When peers negotiate binary-v2 terminal paging, PagedTerminalBinary shall compress checkpoint and page payloads, decode both v1 and v2 frames losslessly, and reject decompressed payloads exceeding paging limits.")
    func pagedTerminalBinaryV2CompressionAndLimits() throws {
        // Realistic repetitive terminal grid/page bytes
        let row = Data("user@linux:~/projects/graftty$ swift test --parallel                    \u{1b}[0m\n".utf8)
        var grid = Data()
        while grid.count < 200 * 1024 { grid.append(row) }
        grid = Data(grid.prefix(200 * 1024))

        let checkpoint = PagedTerminalEvent.checkpoint(.init(
            incarnation: 3, id: 9, cols: 120, rows: 40, ready: grid,
            hasPrimaryHistory: true, hasAlternateHistory: false
        ))
        let v1 = try PagedTerminalBinary.encode(checkpoint, compressed: false)
        let v2 = try PagedTerminalBinary.encode(checkpoint, compressed: true)
        #expect(PagedTerminalBinary.isBinary(v2))
        #expect(v2.count * 5 < v1.count) // >80% reduction
        #expect(try PagedTerminalBinary.decode(v1) == checkpoint)
        #expect(try PagedTerminalBinary.decode(v2) == checkpoint)

        // Zip-bomb exceeding PagedTerminalLimits.pageBytes must be rejected as tooLarge
        let oversized = Data(repeating: 0x20, count: PagedTerminalLimits.pageBytes + 4096)
        let deflatedBomb = try WireCompression.deflate(oversized)
        let meta = try JSONEncoder.shared.encode(PagedTerminalEnvelope(event: .page(.init(
            incarnation: 1, checkpointID: 1, requestID: 1, ordinal: 0, screen: 0, data: Data(), complete: false
        ))))
        let metaLen = UInt32(meta.count)
        var forged = Data([0x89, 0x47, 0x50, 0x47, 2, WireCompressedFrame.deflateFlag,
                           UInt8(metaLen >> 24), UInt8(truncatingIfNeeded: metaLen >> 16),
                           UInt8(truncatingIfNeeded: metaLen >> 8), UInt8(truncatingIfNeeded: metaLen)])
        forged.append(meta)
        forged.append(deflatedBomb)
        #expect(throws: PagedTerminalEnvelope.Error.tooLarge) {
            _ = try PagedTerminalBinary.decode(forged)
        }
    }

    @Test("WireCompressedFrame fast-bypasses deflate for pre-compressed binary magic headers")
    func precompressedMagicFastBypass() throws {
        let magics: [[UInt8]] = [
            [0x89, 0x47, 0x43, 0x46], // \x89GCF
            [0x89, 0x47, 0x43, 0x54], // \x89GCT
            [0xFF, 0xD8, 0xFF, 0xE1], // JPEG
            [0x89, 0x50, 0x4E, 0x47], // PNG
            [0x1F, 0x8B, 0x08, 0x00], // gzip
            [0x28, 0xB5, 0x2F, 0xFD], // zstd
        ]
        for header in magics {
            var payload = Data(header)
            payload.append(Data(repeating: 0x41, count: 2048))
            #expect(WireCompressedFrame.isPrecompressedPayload(payload))
            let framed = WireCompressedFrame.encode(payload)
            #expect(framed.first == WireCompressedFrame.rawFlag)
            #expect(framed.count == 1 + payload.count)
            #expect(try WireCompressedFrame.decode(framed) == payload)
        }

        let compressible = Data(repeating: 0x41, count: 2048)
        #expect(!WireCompressedFrame.isPrecompressedPayload(compressible))
        let framedCompressible = WireCompressedFrame.encode(compressible)
        #expect(framedCompressible.first == WireCompressedFrame.deflateFlag)
        #expect(framedCompressible.count < 128)
    }
}
