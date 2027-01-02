import GrafttyProtocol
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// What the side panel needs from the app around the conversation.
public struct ConversationPanelHost {
    /// Brings a file, a preview or a picture from the agent's computer to this device, and says where its copy is.
    /// Nil when that failed. Leave it out where these can't be shown at all.
    public var load: (@MainActor (ConversationPanelItem) async -> URL?)?
    /// Gets a picture from the network. The panel asks only after the user opened that picture.
    public var loadImage: @Sendable (URL) async -> Data?

    public init(load: (@MainActor (ConversationPanelItem) async -> URL?)? = nil,
                loadImage: @escaping @Sendable (URL) async -> Data? = { await PanelNetwork.image(at: $0) }) {
        self.load = load
        self.loadImage = loadImage
    }
}

private struct ConversationPanelHostKey: EnvironmentKey {
    static var defaultValue: ConversationPanelHost { ConversationPanelHost() }
}

public extension EnvironmentValues {
    var conversationPanelHost: ConversationPanelHost {
        get { self[ConversationPanelHostKey.self] }
        set { self[ConversationPanelHostKey.self] = newValue }
    }
}

public enum PanelNetwork {
    /// Without cookies or a cache, so that the address learns only that someone opened the picture.
    public static func image(at url: URL) async -> Data? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (bytes, response) = try? await session.bytes(from: url), (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= PanelLoader.mostImageBytes else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                guard data.count <= PanelLoader.mostImageBytes else { return nil }
            }
        } catch { return nil }
        return data
    }
}

/// What an item of the panel holds once it is here.
enum PanelContent: Sendable {
    case diff(PanelDiff, isCut: Bool)
    case picture(CGImage)
    case drawing(PanelSVG)
    case unsafeDrawing
    case markdown(ConversationRow, [ConversationPart])
    case code([String], language: String?)
    case page(URL)
    /// It is here, and Chat has no view for it.
    case unknown
    case tooLarge
    case failed
    /// This device has no way to get it.
    case unavailable
}

@MainActor struct PanelLoader {
    let model: ConversationModel
    let host: ConversationPanelHost

    nonisolated static let mostImageBytes = 20_000_000
    private nonisolated static let mostTextBytes = 4_000_000
    private nonisolated static let mostPixels = 4096

    /// Nil for what the conversation already holds.
    func content(of item: ConversationPanelItem) async -> PanelContent? {
        switch item {
        case .ask, .plan, .results: return nil
        case .diff(let id): return await diff(id)
        case .file: return await file(item)
        case .image(let target):
            if let url = URL(string: target), ["http", "https"].contains(url.scheme?.lowercased()) {
                guard let data = await host.loadImage(url) else { return .failed }
                return await Task.detached { Self.picture(data) ?? .unknown }.value
            }
            return await picture(target, item)
        case .preview(let target): return await picture(target, item)
        }
    }

    private func diff(_ id: String) async -> PanelContent {
        let text: String, isCut: Bool
        if let own = model.ask(id)?.diff {
            (text, isCut) = (own, false)
        } else {
            guard let (data, cut) = await detail(id, most: Self.mostTextBytes), !data.isEmpty else { return .failed }
            (text, isCut) = (String(decoding: data, as: UTF8.self), cut)
        }
        return await Task.detached { .diff(PanelDiff(text), isCut: isCut) }.value
    }

    /// The conversation's own host sends the pictures among the results.
    private func picture(_ target: String, _ item: ConversationPanelItem) async -> PanelContent {
        let isPicture = UTType(filenameExtension: (target as NSString).pathExtension)?.conforms(to: .image) == true
        if isPicture, let (data, isCut) = await detail(target, most: Self.mostImageBytes) {
            guard !isCut else { return .tooLarge }
            if let picture = await Task.detached(operation: { Self.picture(data) }).value { return picture }
        }
        let content = await file(item)
        if case .unavailable = content, isPicture { return .failed }
        return content
    }

    private func file(_ item: ConversationPanelItem) async -> PanelContent {
        guard let load = host.load else { return .unavailable }
        guard let url = await load(item) else { return .failed }
        return await Task.detached { Self.content(ofFile: url) }.value
    }

    /// Nil when a part did not come.
    private func detail(_ id: String, most: Int) async -> (data: Data, isCut: Bool)? {
        var whole = Data()
        while whole.count < most {
            guard let part = await model.detail(id, offset: whole.count), !Task.isCancelled else { return nil }
            if part.isEmpty { return (whole, false) }
            whole.append(part)
        }
        return (whole, true)
    }

    nonisolated static func content(ofFile url: URL) -> PanelContent {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .html) == true { return .page(url) }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .failed }
        guard size <= mostImageBytes else { return .tooLarge }
        guard let data = try? Data(contentsOf: url) else { return .failed }
        if let picture = picture(data) { return picture }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .unknown }
        guard data.count <= mostTextBytes else { return .tooLarge }
        let ending = url.pathExtension.lowercased()
        if ["md", "markdown", "mdown", "mkd", "mkdn"].contains(ending) { return document(text, id: url.path) }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return .code(ConversationStepPiece.groups(lines, size: \.utf8.count).map { $0.joined(separator: "\n") }, language: ending.isEmpty ? nil : ending)
    }

    /// In the pieces of a long message, because a whole document takes too long to draw at once.
    private nonisolated static func document(_ text: String, id: String) -> PanelContent {
        let row = ConversationRow(id: "panel-\(id)", content: .message(.init(id: id, actor: .agent, body: .message(.init(text: text)))))
        return .markdown(row, ConversationPart.parts(of: row, isOpen: false))
    }

    /// Nil for data that is no picture.
    private nonisolated static func picture(_ data: Data) -> PanelContent? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 {
            // ImageIO gives the first page of a PDF as a picture, and says nothing of the others.
            guard let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: mostPixels,
            ] as CFDictionary).map { .picture($0) }
        }
        guard data.count <= mostTextBytes, let text = String(data: data, encoding: .utf8), PanelSVG.isDrawing(text) else { return nil }
        guard data.count <= PanelSVG.mostBytes else { return .tooLarge }
        return PanelSVG(text).map { .drawing($0) } ?? .unsafeDrawing
    }
}

extension ConversationModel {
    func askRecord(_ id: String) -> ConversationRecord? {
        for request in view.requests.reversed() {
            for row in request.rows.reversed() {
                if case .ask(let record) = row.content, record.id == id { return record }
            }
        }
        return nil
    }

    func ask(_ id: String) -> ConversationAsk? {
        if case .ask(let ask)? = askRecord(id)?.body { ask } else { nil }
    }

    func results(inRow rowID: String) -> [ConversationResult]? {
        for request in view.requests.reversed() {
            for row in request.rows where row.id == rowID {
                if case .results(let results) = row.content { return results }
            }
        }
        return nil
    }
}
