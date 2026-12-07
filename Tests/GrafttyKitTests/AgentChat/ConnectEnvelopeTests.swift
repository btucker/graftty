import Foundation
import Testing
@testable import GrafttyKit

@Suite("ConnectEnvelope")
struct ConnectEnvelopeTests {
    private func frame(flag: UInt8, _ json: String) -> Data {
        let body = Data(json.utf8)
        var data = Data([flag])
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { data.append(contentsOf: $0) }
        return data + body
    }

    @Test("@spec AGENT-6.207: When an Antigravity stream frame arrives split across reads, the application shall decode it once, complete.")
    func framesSplitAcrossReadsDecodeOnce() {
        let bytes = frame(flag: 0, #"{"a":1}"#) + frame(flag: 0, #"{"b":"two"}"#)
        var decoder = ConnectEnvelope.Decoder()
        var frames: [ConnectEnvelope.Frame] = []
        frames += decoder.feed(bytes.prefix(3))
        frames += decoder.feed(bytes.dropFirst(3).prefix(9))
        frames += decoder.feed(bytes.dropFirst(12))
        #expect(frames == [.message(Data(#"{"a":1}"#.utf8)), .message(Data(#"{"b":"two"}"#.utf8))])
    }

    @Test func anEndFrameCarriesItsError() {
        var decoder = ConnectEnvelope.Decoder()
        let frames = decoder.feed(frame(flag: 2, #"{"error":{"code":"unavailable","message":"gone"}}"#))
        #expect(frames == [.end(error: "gone")])
        var clean = ConnectEnvelope.Decoder()
        #expect(clean.feed(frame(flag: 2, "{}")) == [.end(error: nil)])
    }

    @Test func encodeWritesFlagAndBigEndianLength() {
        let encoded = ConnectEnvelope.encode(Data("{}".utf8))
        #expect(Array(encoded) == [0, 0, 0, 0, 2, 0x7B, 0x7D])
    }
}
