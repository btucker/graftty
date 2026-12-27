import Foundation
import Testing
@testable import GrafttyRemoteClient

struct TerminalOutputPacingTests {
    private let maximum = 1024 * 1024

    @Test("@spec REMOTE-9.23: If adaptive terminal output pacing is explicitly enabled, then the client shall reduce credits for a slow consumer without acknowledging undelivered bytes or moving cumulative acknowledgements backward.")
    func slowConsumerWithholdsCreditWithinTheNegotiatedWindow() {
        var pacing = TerminalOutputPacing(windowBytes: maximum, adaptive: true)
        pacing.didDeliver(bytes: 256 * 1024, atNanoseconds: 0)
        pacing.consumerReady(atNanoseconds: 125_000_000)
        #expect(pacing.windowBytes == 128 * 1024)
        // The host has already received this acknowledgement. A smaller
        // target cannot retract it, so wait for the existing credit to drain.
        #expect(pacing.acknowledgement(consumed: UInt64(maximum), acknowledged: 256 * 1024) == nil)
        let next = pacing.acknowledgement(consumed: UInt64(2 * maximum), acknowledged: UInt64(maximum))
        #expect(next == UInt64(maximum + 128 * 1024))
    }

    @Test("@spec REMOTE-9.24: While adaptive terminal output pacing measures consumer speed, the client shall exclude time spent awaiting network output and restore available credit when the consumer speeds up.")
    func networkWaitDoesNotLookLikeSlowRendering() {
        var pacing = TerminalOutputPacing(windowBytes: maximum, adaptive: true)
        pacing.didDeliver(bytes: 256 * 1024, atNanoseconds: 0)
        pacing.consumerReady(atNanoseconds: 125_000_000)
        #expect(pacing.windowBytes < maximum)
        // A long wait before delivery is network time, not processing time.
        pacing.didDeliver(bytes: 64 * 1024, atNanoseconds: 10_000_000_000)
        pacing.consumerReady(atNanoseconds: 10_001_000_000)
        #expect(pacing.windowBytes == maximum)
        #expect(pacing.acknowledgement(consumed: UInt64(maximum), acknowledged: 128 * 1024) == UInt64(maximum))
    }

    @Test func fixedPolicyKeepsExistingAcknowledgements() {
        var pacing = TerminalOutputPacing(windowBytes: maximum, adaptive: false)
        pacing.didDeliver(bytes: 16 * 1024, atNanoseconds: 0)
        pacing.consumerReady(atNanoseconds: 1_000_000_000)
        #expect(pacing.windowBytes == maximum)
        #expect(pacing.acknowledgement(consumed: 128 * 1024, acknowledged: 0) == 128 * 1024)
        #expect(pacing.acknowledgement(consumed: 127 * 1024, acknowledged: 0) == nil)
    }

    @Test(arguments: [64, 128, 1024])
    func targetStaysWithinNegotiatedBounds(kibibytes: Int) {
        let maximum = kibibytes * 1024
        var pacing = TerminalOutputPacing(windowBytes: maximum, adaptive: true)
        pacing.didDeliver(bytes: 16 * 1024, atNanoseconds: 1)
        pacing.consumerReady(atNanoseconds: UInt64.max)
        #expect(pacing.windowBytes == min(maximum, 128 * 1024))
        pacing.didDeliver(bytes: 256 * 1024, atNanoseconds: 100)
        pacing.consumerReady(atNanoseconds: 101)
        #expect(pacing.windowBytes == maximum)
        #expect(pacing.acknowledgement(consumed: 0, acknowledged: 0) == nil)
        #expect(pacing.acknowledgement(consumed: 1, acknowledged: 2) == nil)
    }

    @Test("@spec REMOTE-36.27: When adaptive terminal pacing is enabled, the viewer shall allow for the measured SSH round trip and credit batching without exceeding the negotiated window.")
    func highLatencyCreditCoversReturnTrip() {
        var pacing = TerminalOutputPacing(windowBytes: maximum, adaptive: true)
        pacing.recordRoundTrip(.milliseconds(200))
        pacing.didDeliver(bytes: 128 * 1024, atNanoseconds: 0)
        pacing.consumerReady(atNanoseconds: 62_500_000)
        #expect(pacing.windowBytes >= 512 * 1024)
        #expect(pacing.windowBytes < maximum)
        pacing.recordRoundTrip(.seconds(5))
        pacing.didDeliver(bytes: 128 * 1024, atNanoseconds: 0)
        pacing.consumerReady(atNanoseconds: 62_500_000)
        #expect(pacing.windowBytes == maximum)
    }

    @Test func recordProcessingAdaptsForDecoupledConsumer() {
        var pacing = TerminalOutputPacing(windowBytes: maximum, adaptive: true)
        pacing.recordProcessing(bytes: 256 * 1024, elapsedNanoseconds: 125_000_000)
        #expect(pacing.windowBytes == 128 * 1024)
        // Zero duration or zero bytes do not distort window.
        pacing.recordProcessing(bytes: 256 * 1024, elapsedNanoseconds: 0)
        #expect(pacing.windowBytes == 128 * 1024)
        pacing.recordProcessing(bytes: 256 * 1024, elapsedNanoseconds: 1_000)
        #expect(pacing.windowBytes == maximum)
    }

    @Test func receiveBufferHeadCursorSlicesInOrderAcrossControlFrames() {
        var buffer = TerminalReceiveBuffer()
        let first = Data((0..<40).map { UInt8($0) })
        let second = Data((40..<60).map { UInt8($0) })
        let ok1 = buffer.append(.binary(first))
        let ok2 = buffer.append(.binary(second))
        let ok3 = buffer.append(.text("control"))
        let ok4 = buffer.append(.binary(Data([99, 100])))
        #expect(ok1 && ok2 && ok3 && ok4)
        #expect(buffer.byteCount == 60 + 7 + 2)

        // Pop in 16-byte slices without crossing the control frame.
        var reassembled = Data()
        while reassembled.count < 60 {
            guard case .binary(let slice)? = buffer.popFirst(maxBinaryBytes: 16) else {
                Issue.record("expected binary slice")
                return
            }
            #expect(slice.count <= 16)
            reassembled.append(slice)
        }
        #expect(reassembled == first + second)
        let control = buffer.popFirst(maxBinaryBytes: 16)
        let tail = buffer.popFirst(maxBinaryBytes: 16)
        let empty = buffer.popFirst(maxBinaryBytes: 16)
        #expect(control == .text("control"))
        #expect(tail == .binary(Data([99, 100])))
        #expect(buffer.byteCount == 0)
        #expect(empty == nil)
    }
}
