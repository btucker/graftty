import GrafttyProtocol
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Shared clipboard handling and attachment previews for prompt and chat editors.
public struct WorktreePromptImages<Editor: View>: View {
    @Binding private var images: [Data]
    @Binding private var isLoading: Bool
    @Binding private var documents: [AgentChatDocument]
    private let acceptsDocuments: Bool
    @State private var error: String?
    @State private var pasteTask: Task<Void, Never>?
    /// Decoded once per change to `images`, not on every keystroke's render.
    @State private var thumbnails: [CGImage?] = []
    private let showsPasteButton: Bool
    private let editor: Editor

    public init(images: Binding<[Data]>, isLoading: Binding<Bool>, showsPasteButton: Bool = true,
                documents: Binding<[AgentChatDocument]> = .constant([]), acceptsDocuments: Bool = false,
                @ViewBuilder editor: () -> Editor) {
        _images = images
        _documents = documents
        self.acceptsDocuments = acceptsDocuments
        _isLoading = isLoading
        self.showsPasteButton = showsPasteButton
        self.editor = editor()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !showsPasteButton, !images.isEmpty || !documents.isEmpty || error != nil || isLoading {
                attachmentControls.frame(maxWidth: 748, alignment: .leading)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity)
            }
            pasteAwareEditor
            if showsPasteButton { attachmentControls }
        }
        .onChange(of: images, initial: true) { _, images in
            thumbnails = images.map { Self.thumbnail(from: $0, maximumPixelSize: 144) }
        }
        .onDisappear { pasteTask?.cancel() }
    }

    private var attachmentControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty || !documents.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(documents.indices, id: \.self) { index in
                            let document = documents[index]
                            HStack(spacing: 8) {
                                Image(systemName: "doc")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(document.name).lineLimit(1).truncationMode(.middle)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(document.data.count), countStyle: .file))
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    documents.remove(at: index)
                                    error = nil
                                } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).disabled(isLoading)
                                .accessibilityLabel("Remove \(document.name)")
                            }
                            .font(.callout).padding(10).frame(maxWidth: 250)
                            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
                        }
                        ForEach(images.indices, id: \.self) { index in
                            preview(index < thumbnails.count ? thumbnails[index] : nil, index: index)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            HStack {
                if showsPasteButton {
                    PasteButton(supportedContentTypes: [.image], payloadAction: paste)
                        .controlSize(.small)
                        .accessibilityLabel("Paste images")
                        .disabled(isLoading || images.count >= WorktreeAgentConfiguration.maximumPromptImageCount)
                }
                if isLoading { ProgressView().controlSize(.small).accessibilityLabel("Preparing images") }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var pasteAwareEditor: some View {
        #if os(macOS)
        if showsPasteButton {
            editor.onPasteCommand(of: [.image], perform: paste)
        } else {
            editor.environment(\.pasteComposerImages, paste)
        }
        #else
        editor.environment(\.pasteComposerImages, paste)
        #endif
    }

    private func preview(_ image: CGImage?, index: Int) -> some View {
        ZStack(alignment: .topTrailing) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable().scaledToFit().frame(width: 72, height: 56)
                    .accessibilityHidden(true)
            }
            Button {
                Self.remove(at: index, images: &images, thumbnails: &thumbnails)
                error = nil
            } label: {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove image \(index + 1)")
            .disabled(isLoading)
        }
    }

    /// Removes the preview with its image, so the render before the previews
    /// are decoded again doesn't show the removed image's preview (GIT-5.47).
    static func remove(at index: Int, images: inout [Data], thumbnails: inout [CGImage?]) {
        guard images.indices.contains(index) else { return }
        images.remove(at: index)
        if index < thumbnails.count { thumbnails.remove(at: index) }
    }

    private func paste(_ providers: [NSItemProvider]) {
        guard !isLoading, !providers.isEmpty else { return }
        guard providers.count <= WorktreeAgentConfiguration.maximumPromptImageCount - images.count - documents.count else {
            error = "Attach up to \(WorktreeAgentConfiguration.maximumPromptImageCount) attachments."
            return
        }
        error = nil
        isLoading = true
        pasteTask = Task { @MainActor in
            defer { isLoading = false }
            var pictures: [Data] = []
            var files: [AgentChatDocument] = []
            for provider in providers {
                if !showsPasteButton, let type = provider.chatDocumentType {
                    guard acceptsDocuments else {
                        error = "Update the host to paste documents in Chat."
                        return
                    }
                    guard let file = await Self.document(from: provider, type: type) else {
                        error = "Couldn’t read the document. Choose a file up to 4 MB."
                        return
                    }
                    files.append(file)
                } else if let image = await Self.png(from: provider) {
                    pictures.append(image)
                } else {
                    error = "A clipboard attachment could not be prepared."
                    return
                }
                guard !Task.isCancelled else { return }
                if let sizeError = AgentChatDocument.validationError(documents + files, images: images + pictures) {
                    error = sizeError
                    return
                }
            }
            images += pictures
            if !files.isEmpty { documents += files }
        }
    }

    static func document(from provider: NSItemProvider, type: UTType) async -> AgentChatDocument? {
        let suggested = provider.suggestedName
        // The provider's temporary URL expires when its completion handler returns.
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url, let file = try? FileHandle(forReadingFrom: url) else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { try? file.close() }
                guard let data = try? file.read(upToCount: AgentChatDocument.maximumBytes + 1),
                      !data.isEmpty, data.count <= AgentChatDocument.maximumBytes else {
                    continuation.resume(returning: nil)
                    return
                }
                var name = suggested ?? url.lastPathComponent
                if (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension {
                    name += "." + ext
                }
                continuation.resume(returning: AgentChatDocument(name: name, data: data))
            }
        }
    }

    private static func png(from provider: NSItemProvider) async -> Data? {
        let types = provider.registeredContentTypes
        guard let type = types.first(where: { $0 == .png }) ?? types.first(where: { $0.conforms(to: .image) }) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data.flatMap { Self.normalizedPNG($0) })
            }
        }
    }

    nonisolated private static func normalizedPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return PNGThumbnail.encode(source: source, maxPixelSize: 3072)
    }

    nonisolated private static func thumbnail(from data: Data, maximumPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ] as CFDictionary)
    }
}


private struct ComposerImagePasteKey: EnvironmentKey {
    static let defaultValue: (([NSItemProvider]) -> Void)? = nil
}

extension EnvironmentValues {
    var pasteComposerImages: (([NSItemProvider]) -> Void)? {
        get { self[ComposerImagePasteKey.self] }
        set { self[ComposerImagePasteKey.self] = newValue }
    }
}

extension NSItemProvider {
    /// Keep plain text and links on the system paste path. Files may also
    /// advertise a thumbnail, which must not replace the original document.
    var chatDocumentType: UTType? {
        let types = registeredContentTypes
        if types.contains(.pdf) { return .pdf }
        if let suggestedName, let type = UTType(filenameExtension: (suggestedName as NSString).pathExtension),
           !type.conforms(to: .image), hasItemConformingToTypeIdentifier(type.identifier) {
            return type
        }
        if types.contains(where: { $0.conforms(to: .image) }) { return nil }
        if types.contains(where: { $0.conforms(to: .text) }) { return nil }
        return types.first(where: \.isChatDocument)
    }
}

extension UTType {
    var isChatDocument: Bool {
        !isDynamic && conforms(to: .data) && !conforms(to: .url) && !conforms(to: .text) &&
            !conforms(to: .image) && self != .rtfd && self != .flatRTFD && preferredFilenameExtension != nil
    }
}
