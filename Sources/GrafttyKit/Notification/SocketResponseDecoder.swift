import Foundation

/// Pure decoder for the byte buffer the CLI reads back from the
/// Graftty control socket. Separates timeout from protocol error so
/// the CLI can surface an actionable message.
public enum SocketResponseDecoder {

    public enum Failure: Error, Equatable {
        /// No bytes, or only the blank line that says a request waits for approval. The pure decoder cannot distinguish an idle read
        /// deadline from peer EOF; callers with socket metadata must use the
        /// terminating errno to report the correct transport failure.
        case timeout
        /// Bytes arrived but couldn't be parsed as a `ResponseMessage`
        /// JSON line.
        case unparseable
    }

    public static func decode(_ buffer: Data) -> Result<ResponseMessage, Failure> {
        if buffer.allSatisfy({ $0 == UInt8(ascii: "\n") }) { return .failure(.timeout) }
        guard
            let str = String(data: buffer, encoding: .utf8),
            let line = str.components(separatedBy: "\n").first(where: { !$0.isEmpty }),
            let data = line.data(using: .utf8)
        else {
            return .failure(.unparseable)
        }
        do {
            let msg = try JSONDecoder().decode(ResponseMessage.self, from: data)
            return .success(msg)
        } catch {
            return .failure(.unparseable)
        }
    }
}
