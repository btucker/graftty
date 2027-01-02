/// What a request will do, in full for a phone and shortened for the Mac's dialogs and notifications.
struct ApprovalText: ExpressibleByStringInterpolation, CustomStringConvertible {
    let whole: String
    let brief: String

    var description: String { brief }

    init(whole: String, brief: String) {
        self.whole = whole
        self.brief = brief
    }

    init(stringLiteral value: String) {
        self.init(whole: value, brief: value)
    }

    init(stringInterpolation text: StringInterpolation) {
        self.init(whole: text.whole, brief: text.brief)
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var whole = ""
        fileprivate var brief = ""

        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ literal: String) {
            whole += literal
            brief += literal
        }

        mutating func appendInterpolation(_ text: ApprovalText) {
            whole += text.whole
            brief += text.brief
        }

        mutating func appendInterpolation(_ value: some Any) {
            appendLiteral(String(describing: value))
        }
    }
}
