import GrafttyProtocol
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The sheet owns the batch so reloading a host or scrolling the editor
/// out of the form doesn't discard pending files or their errors.
public struct WorktreePromptPreparation {
    fileprivate var task: Task<Void, Never>?
    fileprivate var error: String?
    public var isLoading: Bool { task != nil }

    public init() {}
    public func cancel() { task?.cancel() }
}

/// Shared clipboard handling and attachment previews for the worktree sheets.
public struct WorktreePromptImages<Editor: View>: View {
    @Binding private var images: [Data]
    @Binding private var files: [WorktreePromptFile]
    @Binding private var preparation: WorktreePromptPreparation
    private var isLoading: Bool { preparation.isLoading }
    @State private var choosingFiles = false
    /// Decoded once per change to `images`, not on every keystroke's render.
    @State private var thumbnails: [CGImage?] = []
    private let editor: (@escaping ([NSItemProvider]) -> Void) -> Editor
    private let pasteIntoEditor: (([NSItemProvider]) -> Void)?

    public init(images: Binding<[Data]>, preparation: Binding<WorktreePromptPreparation>, @ViewBuilder editor: () -> Editor) {
        _images = images
        _files = .constant([])
        _preparation = preparation
        pasteIntoEditor = nil
        let content = editor()
        self.editor = { _ in content }
    }

    #if os(iOS)
    public init(images: Binding<[Data]>, files: Binding<[WorktreePromptFile]>, preparation: Binding<WorktreePromptPreparation>,
                pasteIntoEditor: @escaping ([NSItemProvider]) -> Void,
                @ViewBuilder editor: @escaping (@escaping ([NSItemProvider]) -> Void) -> Editor) {
        _images = images
        _files = files
        _preparation = preparation
        self.pasteIntoEditor = pasteIntoEditor
        self.editor = editor
    }
    #endif

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            pasteAwareEditor
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(images.indices, id: \.self) { index in
                            preview(index < thumbnails.count ? thumbnails[index] : nil, index: index)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            ForEach(files.indices, id: \.self) { index in
                HStack {
                    Label(files[index].name, systemImage: "doc").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button {
                        files.remove(at: index)
                        preparation.error = nil
                    } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("Remove \(files[index].name)")
                    .buttonStyle(.borderless)
                    .disabled(isLoading)
                }
            }
            HStack {
                #if os(iOS)
                Button { choosingFiles = true } label: { Label("Files", systemImage: "paperclip") }
                    .buttonStyle(.borderless)
                    .disabled(isLoading || atLimit)
                    .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                        switch result {
                        case .success(let urls): prepare(urls.map(Input.file))
                        case .failure(let failure): preparation.error = failure.localizedDescription
                        }
                    }
                #endif
                PasteButton(supportedContentTypes: pasteIntoEditor == nil ? [.image] : [.data], payloadAction: pasteIntoEditor ?? paste)
                    .controlSize(.small)
                    .accessibilityLabel(pasteIntoEditor == nil ? "Paste images" : "Paste into prompt")
                    .disabled(isLoading || (pasteIntoEditor == nil && atLimit))
                if isLoading { ProgressView().controlSize(.small).accessibilityLabel("Preparing attachments") }
            }
            if let error = preparation.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: images, initial: true) { _, images in
            thumbnails = images.map { Self.thumbnail(from: $0, maximumPixelSize: 144) }
        }
    }

    @ViewBuilder private var pasteAwareEditor: some View {
        #if os(macOS)
        editor(paste).onPasteCommand(of: [.image], perform: paste)
        #else
        editor(paste)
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
                preparation.error = nil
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
        images.remove(at: index)
        if index < thumbnails.count { thumbnails.remove(at: index) }
    }

    private var atLimit: Bool { images.count + files.count >= WorktreeAgentConfiguration.maximumPromptImageCount }

    private enum Input {
        case provider(NSItemProvider)
        case file(URL)
    }

    private func paste(_ providers: [NSItemProvider]) { prepare(providers.map(Input.provider)) }

    private func prepare(_ inputs: [Input]) {
        guard !inputs.isEmpty else { return }
        guard !isLoading else {
            preparation.error = "Wait for the current attachments to finish, then paste again."
            return
        }
        guard inputs.count <= WorktreeAgentConfiguration.maximumPromptImageCount - images.count - files.count else {
            preparation.error = "Attach up to \(WorktreeAgentConfiguration.maximumPromptImageCount) items."
            return
        }
        preparation.error = nil
        preparation.task = Task { @MainActor in
            defer { preparation.task = nil }
            var proposedImages = images
            var proposedFiles = files
            for input in inputs {
                do {
                    switch input {
                    case .provider(let provider) where provider.hasItemConformingToTypeIdentifier(UTType.image.identifier):
                        guard let image = await Self.png(from: provider) else {
                            preparation.error = "A clipboard image could not be prepared."
                            return
                        }
                        proposedImages.append(image)
                    case .provider(let provider):
                        proposedFiles.append(try await PromptFileReader.document(from: provider))
                    case .file(let url):
                        proposedFiles.append(try await PromptFileReader.selectedFile(url))
                    }
                } catch let failure {
                    preparation.error = failure.localizedDescription
                    return
                }
                guard !Task.isCancelled else { return }
                if let sizeError = WorktreeAgentConfiguration.attachmentError(images: proposedImages, files: proposedFiles) {
                    preparation.error = sizeError
                    return
                }
            }
            images = proposedImages
            files = proposedFiles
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

private enum PromptFileReader {
    private enum ReadError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Couldn’t read this file. Choose it with Files instead." }
    }

    static func selectedFile(_ url: URL, requireScope: Bool = false) async throws -> WorktreePromptFile {
        let scoped = url.startAccessingSecurityScopedResource()
        if requireScope && !scoped { throw ReadError.unavailable }
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try readFile(url, name: url.lastPathComponent)
    }

    nonisolated private static func readFile(_ url: URL, name: String) throws -> WorktreePromptFile {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ReadError.unavailable
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Read at most one byte over budget so the usual limit message applies.
        let limit = WorktreeAgentConfiguration.maximumPromptImageBytes + 1
        var data = Data()
        while data.count < limit, let chunk = try handle.read(upToCount: limit - data.count), !chunk.isEmpty {
            data.append(chunk)
        }
        return WorktreePromptFile(name: name, data: data)
    }

    @MainActor static func document(from provider: NSItemProvider) async throws -> WorktreePromptFile {
        let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        if hasFileURL {
            // A bare URL on the clipboard isn't permission to read a local file.
            // Files may supply a scoped URL or a separate file representation.
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: NSURL.self) { value, _ in
                    continuation.resume(returning: value as? URL)
                }
            }
            if let url, url.isFileURL, let file = try? await selectedFile(url, requireScope: true) {
                return file
            }
        }
        // Files can include a plain-text name or path alongside the URL.
        // Never use that label as the contents of an inaccessible document.
        let candidates = provider.registeredContentTypes.filter { type in
            type.conforms(to: .data) && !type.conforms(to: .url)
                && (!hasFileURL || (!type.isDynamic && !type.conforms(to: .text) && type != .data))
        }
        let suggested = provider.suggestedName
        let preferred = suggested.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
        guard let type = candidates.first(where: { $0 == preferred }) ?? candidates.first else {
            throw ReadError.unavailable
        }
        return try await withCheckedThrowingContinuation { continuation in
            // The system removes the temporary copy when this callback returns.
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                continuation.resume(with: Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    return try readFile(url, name: suggested ?? url.lastPathComponent)
                })
            }
        }
    }
}
