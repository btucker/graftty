import SwiftUI

public enum PreviewTimeline {
    /// A library refresh may reorder documents or add one from another pane.
    public static func selection(in ids: [UUID], preferred: UUID?) -> UUID? {
        if let preferred, ids.contains(preferred) { return preferred }
        return ids.first
    }

    /// Use only the saved page's own title. An unrelated agent can publish a
    /// worktree milestone at the same time as this snapshot.
    static func title(in html: String) -> String? {
        let boundary = html.range(of: #"</head\s*>|<(body|svg)\b"#, options: [.caseInsensitive, .regularExpression])?.lowerBound ?? html.endIndex
        let header = html[..<boundary]
        guard let open = header.range(of: #"<title\b[^>]*>"#, options: [.caseInsensitive, .regularExpression]),
              let close = header[open.upperBound...].range(of: "</title>", options: .caseInsensitive) else { return nil }
        let text = header[open.upperBound..<close.lowerBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : String(text.prefix(160)).replacingOccurrences(of: "&amp;", with: "&")
    }

    static func title(at url: URL) -> String? {
        guard url.isFileURL, ["htm", "html"].contains(url.pathExtension.lowercased()),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 8192) else { return nil }
        return title(in: String(decoding: data, as: UTF8.self))
    }

    /// Pin a revision number, never a shifting position in the bounded history.
    static func index(in revisions: [Int], pinned: Int?) -> Int {
        guard let pinned else { return max(0, revisions.count - 1) }
        return revisions.firstIndex { $0 >= pinned } ?? max(0, revisions.count - 1)
    }
}

/// The selected snapshot owns its files even after it ages out of the rolling history.
public struct PreviewRevisionView<Version, Content: View>: View {
    private let versions: [Version]
    private let number: (Version) -> Int
    private let captured: (Version) -> Date
    private let document: (Version) -> URL?
    private let content: (Version) -> Content
    @Binding private var pinned: Version?
    @State private var caption: String?

    public init(versions: [Version], number: @escaping (Version) -> Int, captured: @escaping (Version) -> Date,
                document: @escaping (Version) -> URL?, pinned: Binding<Version?>, @ViewBuilder content: @escaping (Version) -> Content) {
        self.versions = versions
        self.number = number
        self.captured = captured
        self.document = document
        _pinned = pinned
        self.content = content
    }

    private var history: [Version] {
        guard let pinned, let first = versions.first, number(pinned) < number(first) else { return versions }
        return [pinned] + versions
    }

    public var body: some View {
        let frames = history
        if let newest = frames.last {
            let index = PreviewTimeline.index(in: frames.map(number), pinned: pinned.map(number))
            let current = frames[index]
            VStack(spacing: 0) {
                content(current).frame(maxWidth: .infinity, maxHeight: .infinity)
                if frames.count > 1 {
                    Divider()
                    HStack {
                        Text("Version \(number(current) + 1)").monospacedDigit().fixedSize()
                        if let caption { Text(caption).fontWeight(.medium).lineLimit(2) }
                        Spacer(minLength: 4)
                        if pinned != nil {
                            Button("Back to live") { pinned = nil }.fixedSize()
                        } else { Label("Live", systemImage: "circle.fill").foregroundStyle(.secondary) }
                    }.font(.callout).buttonStyle(.borderless).padding(.horizontal, 12).padding(.top, 8)
                    .task(id: document(current)) {
                        caption = nil
                        guard let url = document(current) else { return }
                        let title = await Task.detached(priority: .utility) { PreviewTimeline.title(at: url) }.value
                        if !Task.isCancelled { caption = title }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            ForEach(frames.indices, id: \.self) { i in
                                let frame = frames[i]
                                Button { pinned = i == frames.count - 1 ? nil : frame } label: {
                                    VStack(spacing: 4) {
                                        Capsule().fill(i == index ? Color.accentColor : Color.secondary.opacity(0.3))
                                            .frame(height: 3)
                                        Text(captured(frame), style: .time).monospacedDigit()
                                    }.frame(minWidth: 68, maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Version \(number(frame) + 1)")
                                .accessibilityAddTraits(i == index ? .isSelected : [])
                            }
                        }.font(.caption)
                        HStack {
                            Button("Older version", systemImage: "chevron.left") { if index > 0 { pinned = frames[index - 1] } }
                                .disabled(index == 0)
                            Spacer()
                            Text(captured(current), style: .time)
                            Text("\(index + 1) of \(frames.count)").foregroundStyle(.secondary)
                            Spacer()
                            Button("Newer version", systemImage: "chevron.right") {
                                pinned = index + 1 >= frames.count - 1 ? nil : frames[index + 1]
                            }.disabled(number(current) == number(newest))
                        }.labelStyle(.iconOnly).font(.callout).frame(minHeight: 44)
                    }.padding(.horizontal, 12)
                }
            }
        }
    }
}
