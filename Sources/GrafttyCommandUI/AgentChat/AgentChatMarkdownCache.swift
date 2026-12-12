import Foundation
import GrafttyProtocol
import cmark_gfm

extension AgentChatMarkdown {
    /// Per-viewer, bounded cache. An item replacement can keep its ID and byte length.
    final class Cache {
        private final class Entry {
            var source = ""
            var appended = false
            var hasReferenceDefinitions = false
            var complete = false
            var prefixBytes = 0
            var prefix: [Block] = []
            var blocks: [Block] = []
        }

        private let entries = NSCache<NSString, Entry>()
        private let parse: (String) -> [Block]

        init(parse: @escaping (String) -> [Block] = AgentChatMarkdown.blocks) {
            self.parse = parse
            entries.countLimit = 400
        }

        func reset() { entries.removeAllObjects() }

        func observe(_ event: AgentChatEvent) {
            switch event {
            case .textDelta(let id, _, _, _): entries.object(forKey: id as NSString)?.appended = true
            case .item(let item): entries.removeObject(forKey: item.id as NSString)
            default: break
            }
        }

        func blocks(for item: AgentChatItem) -> [Block] {
            let key = item.id as NSString
            let old = entries.object(forKey: key)
            if let old, item.isComplete == old.complete, old.source.utf8.count == item.text.utf8.count, old.source == item.text {
                return old.blocks
            }
            let entry: Entry
            if let old, !old.complete, item.text.utf8.count >= old.source.utf8.count,
               old.appended || item.text.utf8.starts(with: old.source.utf8) {
                entry = old
            } else {
                entry = Entry()
            }
            if item.isComplete {
                // Final parsing resolves document-wide reference links, including forward references.
                entry.blocks = parse(item.text)
                entry.prefix = []
            } else {
                let start = item.text.utf8.index(item.text.utf8.startIndex, offsetBy: entry.prefixBytes)
                let tail = item.text[start...]
                entry.hasReferenceDefinitions = entry.hasReferenceDefinitions || tail.contains("]:")
                if entry.hasReferenceDefinitions {
                    // A definition can resolve links in any earlier paragraph.
                    entry.blocks = parse(item.text)
                } else if let boundary = Self.lastBlockStart(in: tail) {
                    let settled = tail[..<boundary]
                    entry.prefix += parse(String(settled))
                    entry.prefixBytes += settled.utf8.count
                    entry.blocks = entry.prefix + parse(String(tail[boundary...]))
                } else {
                    entry.blocks = entry.prefix + parse(String(tail))
                }
            }
            entry.appended = false
            entry.complete = item.isComplete
            entry.source = item.text
            entries.setObject(entry, forKey: key)
            return entry.blocks
        }

        /// A blank line inside fenced code, a quote, or a loose list is not a block boundary.
        private static func lastBlockStart(in tail: Substring) -> String.Index? {
            guard tail.contains("\n\n") else { return nil }
            let source = String(tail)
            guard let root = cmark_parse_document(source, source.utf8.count, 0) else { return nil }
            defer { cmark_node_free(root) }
            guard let last = cmark_node_last_child(root), last != cmark_node_first_child(root) else { return nil }
            let line = cmark_node_get_start_line(last)
            guard line > 1 else { return nil }
            var start = tail.startIndex
            for _ in 1..<line {
                guard let end = tail[start...].firstIndex(of: "\n") else { return nil }
                start = tail.index(after: end)
            }
            return start
        }
    }
}
