import CoreGraphics
import Foundation
import GrafttyProtocol
import SwiftUI

/// Pure projection of an Agent Chat transcript and its measured row frames
/// into the shared `ScrollbackMap`, entries, and viewport consumed by `ScrollbackMapOverlay`.
enum AgentChatScrollRail {
    static let accessibilityHint = "Swipe up or down to move between messages in the conversation"
    static let accessibilityIdentifier = "agent.chat.scrollbackMap"

    /// One navigable message item in the chat transcript (human prompt,
    /// incoming peer note, or agent response).
    struct MessageItem: Equatable, Sendable {
        let id: String
        let kind: ScrollbackMap.Kind
        let text: String
        let sender: String?
        let isIncomingPeer: Bool

        func entry(agentName: String?) -> ScrollbackMapEntry {
            let trimmedAgent = agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedAgent = trimmedAgent?.isEmpty == false ? trimmedAgent : nil
            return ScrollbackMapEntry(
                kind: kind,
                text: text,
                timestamp: nil,
                sender: kind == .peer && !isIncomingPeer ? (sender ?? resolvedAgent) : sender,
                isIncomingPeer: isIncomingPeer
            )
        }
    }

    struct ScrollMetrics: Equatable, Sendable {
        let contentHeight: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat
        let visibleMinY: CGFloat
        let visibleMaxY: CGFloat
        let visibleHeight: CGFloat
        let containerHeight: CGFloat

        static let zero = ScrollMetrics(
            contentHeight: 0,
            topInset: 0,
            bottomInset: 0,
            visibleMinY: 0,
            visibleMaxY: 0,
            visibleHeight: 0,
            containerHeight: 0
        )

        var scrollableContentHeight: CGFloat { max(0, contentHeight + topInset + bottomInset) }
        var viewportHeight: CGFloat { max(0, containerHeight > 0 ? containerHeight : visibleHeight) }
        var totalHeight: CGFloat { max(scrollableContentHeight, viewportHeight) }
        var maxScrollOffset: CGFloat { max(0, scrollableContentHeight - viewportHeight) }
        var isScrollable: Bool { scrollableContentHeight > viewportHeight + 1 }
        var currentOffset: CGFloat { min(maxScrollOffset, max(0, visibleMinY + topInset)) }
    }

    /// Map and entries that depend only on message geometry and total height,
    /// kept separate from the live `ScrollbackViewport` so scroll frames do O(1) work.
    struct StaticProjection: Equatable, Sendable {
        let map: ScrollbackMap
        let entries: [String: ScrollbackMapEntry]
    }

    struct Projection: Equatable, Sendable {
        let map: ScrollbackMap
        let entries: [String: ScrollbackMapEntry]
        let viewport: ScrollbackViewport
    }

    struct ScrollCommand: Equatable, Sendable {
        let targetY: CGFloat
        let pinsToBottom: Bool
        let distanceFromBottom: CGFloat
        let scrollable: Bool
    }

    static func markID(itemID: String, partIndex: Int, partCount: Int) -> String {
        partCount <= 1 ? itemID : "\(itemID)#\(partIndex)"
    }

    static func messages(forItems items: [AgentChatItem], isHidden: Bool, isActivity: Bool) -> [MessageItem] {
        guard !isHidden, !isActivity, let item = items.first else { return [] }
        switch item.kind {
        case .user:
            let parts = AgentChatPresentation.promptParts(item.text)
            var result: [MessageItem] = []
            result.reserveCapacity(parts.count)
            for (index, part) in parts.enumerated() {
                let id = markID(itemID: item.id, partIndex: index, partCount: parts.count)
                switch part {
                case .user(let prompt):
                    let parsed = AgentChatPresentation.userMessageContent(prompt)
                    let text: String
                    if !parsed.text.isEmpty {
                        text = parsed.text
                    } else if !parsed.attachments.isEmpty {
                        text = parsed.attachments.map(\.label).joined(separator: ", ")
                    } else {
                        text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    guard !text.isEmpty else { continue }
                    result.append(MessageItem(
                        id: id,
                        kind: .input,
                        text: text,
                        sender: nil,
                        isIncomingPeer: false
                    ))
                case .notice: continue
                case .notes(let sender, let notes):
                    let joined = notes
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    guard !joined.isEmpty else { continue }
                    result.append(MessageItem(
                        id: id,
                        kind: .peer,
                        text: joined,
                        sender: sender,
                        isIncomingPeer: true
                    ))
                }
            }
            return result
        case .agent:
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let text: String
            if !trimmed.isEmpty {
                text = trimmed
            } else if let previews = item.cloudPreviews, !previews.isEmpty {
                text = previews.count == 1 ? previews[0].filename : "\(previews.count) preview files"
            } else {
                return []
            }
            return [MessageItem(
                id: item.id,
                kind: .peer,
                text: text,
                sender: nil,
                isIncomingPeer: false
            )]
        case .notice, .reasoning, .command, .fileChange, .tool:
            return []
        }
    }

    static func staticProjection(
        messages: [MessageItem],
        agentName: String? = nil,
        rowTops: [String: Int],
        totalHeight: CGFloat
    ) -> StaticProjection? {
        guard !messages.isEmpty, totalHeight > 0 else { return nil }
        let totalUnits = max(1, Int(totalHeight.rounded()))

        var marks: [ScrollbackMap.Mark] = []
        marks.reserveCapacity(messages.count)
        var entries: [String: ScrollbackMapEntry] = [:]
        entries.reserveCapacity(messages.count)
        for message in messages {
            guard let rawTop = rowTops[message.id] else { continue }
            let row = min(max(0, rawTop), totalUnits - 1)
            marks.append(ScrollbackMap.Mark(row: row, kind: message.kind, eventID: message.id))
            entries[message.id] = message.entry(agentName: agentName)
        }
        guard !marks.isEmpty else { return nil }
        return StaticProjection(
            map: ScrollbackMap(totalRows: totalUnits, marks: marks),
            entries: entries
        )
    }

    static func viewport(for metrics: ScrollMetrics) -> ScrollbackViewport {
        let totalHeight = metrics.totalHeight
        guard totalHeight > 0 else { return .empty }
        let totalUnits = max(1, Int(totalHeight.rounded()))
        return ScrollbackViewport(
            offset: Int(metrics.currentOffset.rounded()),
            length: Int(min(totalHeight, metrics.viewportHeight).rounded()),
            total: totalUnits
        )
    }

    static func project(
        messages: [MessageItem],
        agentName: String? = nil,
        rowTops: [String: Int],
        metrics: ScrollMetrics
    ) -> Projection? {
        guard let built = staticProjection(
            messages: messages,
            agentName: agentName,
            rowTops: rowTops,
            totalHeight: metrics.totalHeight
        ) else { return nil }
        return Projection(
            map: built.map,
            entries: built.entries,
            viewport: viewport(for: metrics)
        )
    }

    static func scrollCommand(forRow row: Int, metrics: ScrollMetrics) -> ScrollCommand {
        guard metrics.isScrollable else {
            return ScrollCommand(targetY: 0, pinsToBottom: true, distanceFromBottom: 0, scrollable: false)
        }
        let clampedOffset = min(metrics.maxScrollOffset, max(0, CGFloat(row)))
        let distanceFromBottom = max(0, metrics.maxScrollOffset - clampedOffset)
        let pinsToBottom = distanceFromBottom <= AgentChatScrollState.pinThreshold
        return ScrollCommand(
            targetY: clampedOffset,
            pinsToBottom: pinsToBottom,
            distanceFromBottom: distanceFromBottom,
            scrollable: true
        )
    }
}

enum AgentChatRailRowTopsKey: PreferenceKey {
    static let defaultValue: [String: Int] = [:]

    static func reduce(value: inout [String: Int], nextValue: () -> [String: Int]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

extension View {
    func reportChatRailRowTop(id: String) -> some View {
        background {
            GeometryReader { geometry in
                let raw = geometry.frame(in: .named(AgentChatTranscriptView.contentCoordinateSpace)).minY
                let top = raw.isFinite ? Int(raw.rounded()) : 0
                Color.clear.preference(key: AgentChatRailRowTopsKey.self, value: [id: top])
            }
        }
    }

    @MainActor
    @ViewBuilder
    func agentChatScrollRail(
        hasRail: Bool,
        projection: AgentChatScrollRail.StaticProjection?,
        viewport: ScrollbackViewport,
        background: Color,
        topInset: CGFloat,
        onScroll: @escaping (Int) -> Void
    ) -> some View {
        let overlay = Group {
            if let projection {
                GeometryReader { geometry in
                    ScrollbackMapOverlay(
                        map: projection.map,
                        viewport: viewport,
                        entries: projection.entries,
                        availableHeight: geometry.size.height,
                        availableWidth: geometry.size.width,
                        accessibilityHint: AgentChatScrollRail.accessibilityHint,
                        accessibilityIdentifier: AgentChatScrollRail.accessibilityIdentifier,
                        scroll: onScroll
                    )
                    .frame(width: geometry.size.width, alignment: .trailing)
                }
            }
        }
        #if os(macOS)
        macScrollbackGutter(enabled: hasRail, background: background, topInset: topInset) {
            overlay
        }
        #else
        self.overlay(alignment: .topTrailing) {
            if hasRail {
                overlay.padding(.top, topInset)
            }
        }
        #endif
    }
}
