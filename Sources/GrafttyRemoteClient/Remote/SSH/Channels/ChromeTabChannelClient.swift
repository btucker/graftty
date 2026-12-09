import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// Bounded typed RPCs on the authenticated Chrome subsystem.
/// Negotiates `chrome-tabs-v2@graftty.dev` (compressed + binary JPEG responses)
/// and falls back transparently to `chrome-tabs-v1@graftty.dev` for older hosts.
///
/// Any desynchronising event — a timeout, a failed write, a malformed or
/// unsolicited response, or a cancelled caller — closes the channel.
public final class ChromeTabChannelClient: @unchecked Sendable {
    public enum ClientError: Error, Sendable { case channelClosed, busy, timedOut, unsupported }

    private let parentChannel: Channel
    private let parentHandler: NIOSSHHandler
    private let timeout: Duration
    private let lock = NIOLock()
    private var activeRPC: SubsystemRPCChannel<ChromeTabRequest, ChromeTabResponse>?
    private var closed = false

    public init(parentChannel: Channel, parentHandler: NIOSSHHandler, timeout: Duration = .seconds(30)) {
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.timeout = timeout
    }

    private func makeRPC(subsystem: String, compressed: Bool) -> SubsystemRPCChannel<ChromeTabRequest, ChromeTabResponse> {
        SubsystemRPCChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: subsystem,
            maximumBufferSize: ChromeTabRequest.maximumResponseBytes + 16,
            compressed: compressed,
            maxDecompressedBytes: ChromeTabRequest.maximumResponseBytes,
            reply: .acknowledged(timeout: timeout),
            policy: .init(
                deadline: .after(timeout),
                closesOnDesync: true,
                strictFrames: true,
                closesOnCancellation: true
            ),
            errors: SubsystemErrors(
                closed: ClientError.channelClosed,
                rejected: ClientError.unsupported,
                timedOut: ClientError.timedOut
            ),
            busy: ClientError.busy,
            decode: { try ChromeTabResponse.decodeAuto($0) }
        )
    }

    public func open() async throws {
        let v2 = makeRPC(subsystem: SSHChannelTypeNames.chromeTabsV2, compressed: true)
        guard lock.withLock({ guard !closed else { return false }; activeRPC = v2; return true }) else {
            throw ClientError.channelClosed
        }
        do {
            try await v2.open()
            return
        } catch ClientError.unsupported {
            v2.close()
        } catch {
            v2.close()
            throw error
        }
        try Task.checkCancellation()
        let v1 = makeRPC(subsystem: SSHChannelTypeNames.chromeTabs, compressed: false)
        guard lock.withLock({ guard !closed else { return false }; activeRPC = v1; return true }) else {
            throw ClientError.channelClosed
        }
        do {
            try await v1.open()
        } catch {
            v1.close()
            throw error
        }
    }

    public func send(_ request: ChromeTabRequest) async throws -> ChromeTabResponse {
        guard let rpc = lock.withLock({ closed ? nil : activeRPC }) else { throw ClientError.channelClosed }
        let body = try JSONEncoder.shared.encode(request)
        guard body.count <= ChromeTabRequest.maximumRequestBytes else { throw ClientError.channelClosed }
        return try await rpc.send(encoded: body)
    }

    public func close() {
        let rpc = lock.withLock { () -> SubsystemRPCChannel<ChromeTabRequest, ChromeTabResponse>? in
            closed = true
            defer { activeRPC = nil }
            return activeRPC
        }
        rpc?.close()
    }
}
