import Foundation

/// Connect-RPC's streaming framing: each message is a flag byte, a 4-byte
/// big-endian length, and the JSON body. Flag bit 0x02 marks the trailer
/// that ends the stream, which may carry an error.
enum ConnectEnvelope {
    enum Frame: Equatable {
        case message(Data)
        case end(error: String?)
    }

    static let endStreamFlag: UInt8 = 0x02

    static func encode(_ json: Data) -> Data {
        var data = Data([0])
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { data.append(contentsOf: $0) }
        return data + json
    }

    /// Reassembles frames from reads of any size.
    struct Decoder {
        private var buffer = Data()

        mutating func feed(_ bytes: Data) -> [Frame] {
            buffer.append(bytes)
            var frames: [Frame] = []
            while buffer.count >= 5 {
                let start = buffer.startIndex
                let flag = buffer[start]
                let length = buffer[(start + 1)..<(start + 5)].reduce(0) { $0 << 8 | Int($1) }
                guard buffer.count >= 5 + length else { break }
                let body = Data(buffer[(start + 5)..<(start + 5 + length)])
                buffer = Data(buffer.dropFirst(5 + length))
                if flag & ConnectEnvelope.endStreamFlag != 0 {
                    frames.append(.end(error: Self.errorMessage(in: body)))
                } else {
                    frames.append(.message(body))
                }
            }
            return frames
        }

        private static func errorMessage(in trailer: Data) -> String? {
            guard let object = try? JSONSerialization.jsonObject(with: trailer) as? [String: Any],
                  let error = object["error"] as? [String: Any] else { return nil }
            return error["message"] as? String ?? error["code"] as? String ?? "stream error"
        }
    }
}
