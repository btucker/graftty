import Foundation

extension JSONEncoder {
    /// Encoder with `.withoutEscapingSlashes` enabled, shared so per-frame
    /// wire paths don't allocate one each time and paths/URLs/Base64 payloads
    /// are never inflated by escaping `/` as `\/`. Encoding is thread-safe;
    /// never change its configuration.
    package static let shared: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()

    /// Deterministic encoder with sorted keys for stable revision hashing.
    package static let canonical: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return encoder
    }()

    /// Encoder preconfigured with the iso8601 date strategy that every
    /// Graftty wire shape uses for `Date` fields.
    public static func iso8601() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    /// Decoder with Foundation's default configuration, shared so per-frame
    /// wire paths don't allocate one each time. Decoding is thread-safe;
    /// never change its configuration.
    package static let shared = JSONDecoder()

    /// Decoder preconfigured with the iso8601 date strategy that every
    /// Graftty wire shape uses for `Date` fields.
    public static func iso8601() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
