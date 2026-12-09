import Foundation

/// Requests and replies share the authenticated team's SSH subsystem.
public struct TeamRPCEnvelope: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case request, response }
    public var kind: Kind
    public var requestID: UUID
    public var payload: Data

    public init(kind: Kind, requestID: UUID, payload: Data) {
        self.kind = kind
        self.requestID = requestID
        self.payload = payload
    }

    private static let binaryMagic: [UInt8] = [0x89, 0x47, 0x54, 0x52] // "\x89GTR"
    private static let binaryHeaderBytes = 21 // 4B magic + 1B kind + 16B UUID

    /// Binary wire form: `[4B "\x89GTR"][1B kind][16B UUID][raw payload]`.
    /// Eliminates Base64 + JSON escaping overhead on binary/JSON RPC payloads.
    public func encodeBinary() -> Data {
        var data = Data(capacity: Self.binaryHeaderBytes + payload.count)
        data.append(contentsOf: Self.binaryMagic)
        data.append(kind == .request ? 0 : 1)
        withUnsafeBytes(of: requestID.uuid) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    public static func decodeAuto(_ bytes: Data) throws -> TeamRPCEnvelope {
        if bytes.starts(with: binaryMagic) {
            guard bytes.count >= binaryHeaderBytes else {
                throw TeamRPCSession.SessionError.malformedEnvelope
            }
            let kindByte = bytes[bytes.startIndex + 4]
            let kind: Kind
            switch kindByte {
            case 0: kind = .request
            case 1: kind = .response
            default: throw TeamRPCSession.SessionError.malformedEnvelope
            }
            let uuidStart = bytes.startIndex + 5
            let uuidBytes = Array(bytes[uuidStart..<(uuidStart + 16)])
            let uuid = UUID(uuid: (
                uuidBytes[0], uuidBytes[1], uuidBytes[2], uuidBytes[3],
                uuidBytes[4], uuidBytes[5], uuidBytes[6], uuidBytes[7],
                uuidBytes[8], uuidBytes[9], uuidBytes[10], uuidBytes[11],
                uuidBytes[12], uuidBytes[13], uuidBytes[14], uuidBytes[15]
            ))
            let payload = Data(bytes[(uuidStart + 16)...])
            return TeamRPCEnvelope(kind: kind, requestID: uuid, payload: payload)
        }
        return try JSONDecoder.shared.decode(TeamRPCEnvelope.self, from: bytes)
    }
}

/// Correlates requests in both directions without opening a reverse connection.
public actor TeamRPCSession {
    public typealias Handler = @Sendable (Data) async -> Data
    public typealias Writer = @Sendable (Data) async throws -> Void
    public enum SessionError: Error, Equatable, Sendable {
        case channelClosed, timedOut, overloaded, malformedEnvelope, messageTooLarge
    }

    public nonisolated let id = UUID()
    private let handler: Handler
    private let writer: Writer
    private let responseTimeout: Duration
    private let binaryEncoding: Bool
    private let maximumEnvelopeLimit: Int
    private let onClose: @Sendable () async -> Void
    public static let maximumEnvelopeBytes = 4 * 1024 * 1024
    private var closed = false
    private struct Pending {
        var continuation: CheckedContinuation<Data, Error>?
        let deadline: Task<Void, Never>
        let write: Task<Void, Never>
        var writeFinished = false
    }
    private var pending: [UUID: Pending] = [:]
    private var incoming: [UUID: Task<Void, Never>] = [:]
    private static let maximumPending = 256

    public init(
        handler: @escaping Handler,
        writer: @escaping Writer,
        responseTimeout: Duration = .seconds(3),
        binaryEncoding: Bool = false,
        maximumEnvelopeBytes: Int = TeamRPCSession.maximumEnvelopeBytes,
        onClose: @escaping @Sendable () async -> Void = {}
    ) {
        self.handler = handler
        self.writer = writer
        self.responseTimeout = responseTimeout
        self.binaryEncoding = binaryEncoding
        self.maximumEnvelopeLimit = maximumEnvelopeBytes
        self.onClose = onClose
    }

    public func send(_ payload: Data, timeout: Duration? = nil) async throws -> Data {
        guard !closed else { throw SessionError.channelClosed }
        try Task.checkCancellation()
        guard pending.count < Self.maximumPending else { throw SessionError.overloaded }
        let requestID = UUID()
        let envelope = TeamRPCEnvelope(kind: .request, requestID: requestID, payload: payload)
        let bytes = binaryEncoding ? envelope.encodeBinary() : try JSONEncoder.shared.encode(envelope)
        guard bytes.count <= maximumEnvelopeLimit else { throw SessionError.messageTooLarge }
        let effectiveTimeout = timeout ?? responseTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let deadline = Task {
                    do { try await Task.sleep(for: effectiveTimeout) } catch { return }
                    finish(requestID, result: .failure(SessionError.timedOut))
                }
                let write = Task {
                    defer { finishWrite(requestID) }
                    do {
                        try Task.checkCancellation()
                        guard !closed else { throw SessionError.channelClosed }
                        try await writer(bytes)
                    } catch {
                        finish(requestID, result: .failure(error))
                    }
                }
                pending[requestID] = Pending(continuation: continuation, deadline: deadline, write: write)
            }
        } onCancel: {
            Task { await self.finish(requestID, result: .failure(CancellationError())) }
        }
    }

    public func receive(_ bytes: Data) async {
        guard !closed else { return }
        guard bytes.count <= maximumEnvelopeLimit else {
            close(error: SessionError.messageTooLarge)
            return
        }
        guard let envelope = try? TeamRPCEnvelope.decodeAuto(bytes) else {
            close(error: SessionError.malformedEnvelope)
            return
        }
        switch envelope.kind {
        case .response:
            finish(envelope.requestID, result: .success(envelope.payload))
        case .request:
            guard incoming.count < Self.maximumPending, incoming[envelope.requestID] == nil else {
                close(error: SessionError.overloaded)
                return
            }
            incoming[envelope.requestID] = Task {
                defer { incoming[envelope.requestID] = nil }
                guard !Task.isCancelled, !closed else { return }
                let response = await handler(envelope.payload)
                guard !Task.isCancelled, !closed else { return }
                do {
                    let reply = TeamRPCEnvelope(kind: .response, requestID: envelope.requestID, payload: response)
                    let bytes = binaryEncoding ? reply.encodeBinary() : try JSONEncoder.shared.encode(reply)
                    guard bytes.count <= maximumEnvelopeLimit else { throw SessionError.messageTooLarge }
                    try await writer(bytes)
                } catch {
                    close(error: error)
                }
            }
        }
    }

    public func close() { close(error: SessionError.channelClosed) }

    private func close(error: any Error) {
        guard !closed else { return }
        closed = true
        let requests = pending
        pending.removeAll()
        for request in requests.values {
            request.deadline.cancel()
            request.write.cancel()
            request.continuation?.resume(throwing: error)
        }
        incoming.values.forEach { $0.cancel() }
        incoming.removeAll()
        Task { [onClose] in await onClose() }
    }

    private func finish(_ requestID: UUID, result: Result<Data, Error>) {
        guard var request = pending[requestID], let continuation = request.continuation else { return }
        request.continuation = nil
        // Canceling an NIO write task does not cancel the queued write.
        // Keep its admission slot until the writer actually completes.
        pending[requestID] = request.writeFinished ? nil : request
        request.deadline.cancel()
        request.write.cancel()
        continuation.resume(with: result)
    }

    private func finishWrite(_ requestID: UUID) {
        guard var request = pending[requestID] else { return }
        request.writeFinished = true
        pending[requestID] = request.continuation == nil ? nil : request
    }
}
