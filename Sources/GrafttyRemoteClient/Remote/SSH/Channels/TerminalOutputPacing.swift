import Foundation

/// Receiver-side credit policy. Acknowledgements remain cumulative bytes that
/// were actually delivered, so existing hosts need no new wire messages.
struct TerminalOutputPacing {
    let maximumWindowBytes: Int
    private(set) var windowBytes: Int
    let adaptive: Bool
    private static let minimumTargetNanoseconds = 62_500_000.0
    private var targetNanoseconds = minimumTargetNanoseconds
    private var delivery: (bytes: Int, time: UInt64)?

    init(windowBytes: Int, adaptive: Bool) {
        maximumWindowBytes = windowBytes
        self.windowBytes = windowBytes
        self.adaptive = adaptive
    }

    mutating func recordRoundTrip(_ elapsed: Duration) {
        let (seconds, attoseconds) = elapsed.components
        let roundTrip = Double(seconds) * 1e9 + Double(attoseconds) / 1e9
        // Allow one return trip plus headroom for the 1/8-window ACK
        // quantum and scheduling jitter. Keep the existing LAN target.
        targetNanoseconds = max(Self.minimumTargetNanoseconds, roundTrip * 1.25)
    }

    mutating func didDeliver(bytes: Int, atNanoseconds now: UInt64) {
        guard adaptive, bytes > 0 else { return }
        delivery = (bytes, now)
    }

    mutating func consumerReady(atNanoseconds now: UInt64) {
        guard let delivery else { return }
        self.delivery = nil
        guard now > delivery.time else { return }
        // Measure only delivery -> next receive, excluding the network wait.
        // Already granted credit cannot be retracted.
        recordProcessing(bytes: delivery.bytes, elapsedNanoseconds: now - delivery.time)
    }

    mutating func recordProcessing(bytes: Int, elapsedNanoseconds: UInt64) {
        guard adaptive, bytes > 0, elapsedNanoseconds > 0 else { return }
        let desired = Double(bytes) * targetNanoseconds / Double(elapsedNanoseconds)
        windowBytes = desired >= Double(maximumWindowBytes) ? maximumWindowBytes
            : max(min(maximumWindowBytes, 128 * 1024), Int(desired))
    }

    var acknowledgementQuantum: Int {
        adaptive ? max(16 * 1024, windowBytes / 8) : maximumWindowBytes / 8
    }

    func acknowledgement(consumed: UInt64, acknowledged: UInt64) -> UInt64? {
        let held = UInt64(maximumWindowBytes - windowBytes)
        let available = consumed > held ? consumed - held : 0
        guard available > acknowledged,
              available - acknowledged >= UInt64(acknowledgementQuantum) else { return nil }
        return available
    }
}
