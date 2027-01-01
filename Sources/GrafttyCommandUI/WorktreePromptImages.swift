import Combine
import GrafttyProtocol
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Request every dropped item immediately, but decode only one image at a
// time so large selections don't allocate multiple full-size bitmaps.
private let promptImageQueue = DispatchQueue(label: "graftty.prompt-images", qos: .userInitiated,
                                             autoreleaseFrequency: .workItem)

/// The sheet owns the batch so reloading a host or scrolling the editor
/// out of the form doesn't discard pending files or their errors.
public struct WorktreePromptPreparation {
    fileprivate var task: Task<Void, Never>?
    fileprivate(set) var error: String?
    public var isLoading: Bool { task != nil }

    public init() {}
    public func cancel() { task?.cancel() }
}

/// Worktree prompts and Chat share attachment preparation and previews.
/// Chat pastes through its native editor and negotiates document support per host.
public struct WorktreePromptImages<Editor: View>: View {
    @Binding private var images: [Data]
    @Binding private var files: [WorktreePromptFile]
    @Binding private var preparation: WorktreePromptPreparation
    private enum Destination {
        case worktree
        case chat(acceptsDocuments: Bool)
    }
    private let destination: Destination
    private var isChat: Bool {
        if case .chat = destination { return true }
        return false
    }
    private var isLoading: Bool { preparation.isLoading }
    @State private var choosingFiles = false
    /// Decoded once per change to `images`, not on every keystroke's render.
    @State private var thumbnails: [CGImage?] = []
    private let editor: (@escaping ([NSItemProvider]) -> Void) -> Editor
    private let trailing: AnyView?
    private let editorDisabled: Bool
    #if os(iOS)
    private let pasteTarget: UIPasteConfigurationSupporting?

    public init<Trailing: View>(images: Binding<[Data]>, files: Binding<[WorktreePromptFile]>, preparation: Binding<WorktreePromptPreparation>,
                                pasteTarget: UIPasteConfigurationSupporting, editorDisabled: Bool = false,
                                @ViewBuilder editor: @escaping (@escaping ([NSItemProvider]) -> Void) -> Editor,
                                @ViewBuilder trailing: () -> Trailing) {
        destination = .worktree
        _images = images
        _files = files
        _preparation = preparation
        self.pasteTarget = pasteTarget
        self.editorDisabled = editorDisabled
        self.editor = editor
        self.trailing = AnyView(trailing())
    }

    public init(images: Binding<[Data]>, files: Binding<[WorktreePromptFile]>, preparation: Binding<WorktreePromptPreparation>,
                pasteTarget: UIPasteConfigurationSupporting, editorDisabled: Bool = false,
                @ViewBuilder editor: @escaping (@escaping ([NSItemProvider]) -> Void) -> Editor) {
        destination = .worktree
        _images = images
        _files = files
        _preparation = preparation
        self.pasteTarget = pasteTarget
        self.editorDisabled = editorDisabled
        self.editor = editor
        self.trailing = nil
    }
    #else
    public init<Trailing: View>(images: Binding<[Data]>, files: Binding<[WorktreePromptFile]>, preparation: Binding<WorktreePromptPreparation>,
                                editorDisabled: Bool = false,
                                @ViewBuilder editor: () -> Editor,
                                @ViewBuilder trailing: () -> Trailing) {
        destination = .worktree
        _images = images
        _files = files
        _preparation = preparation
        self.editorDisabled = editorDisabled
        let content = editor()
        self.editor = { _ in content }
        self.trailing = AnyView(trailing())
    }

    public init(images: Binding<[Data]>, files: Binding<[WorktreePromptFile]>, preparation: Binding<WorktreePromptPreparation>,
                editorDisabled: Bool = false,
                @ViewBuilder editor: () -> Editor) {
        destination = .worktree
        _images = images
        _files = files
        _preparation = preparation
        self.editorDisabled = editorDisabled
        let content = editor()
        self.editor = { _ in content }
        self.trailing = nil
    }
    #endif

    init(images: Binding<[Data]>, documents: Binding<[AgentChatDocument]>,
         preparation: Binding<WorktreePromptPreparation>, acceptsDocuments: Bool,
         @ViewBuilder editor: () -> Editor) {
        destination = .chat(acceptsDocuments: acceptsDocuments)
        _images = images
        _files = documents
        _preparation = preparation
        #if os(iOS)
        pasteTarget = nil
        #endif
        self.editorDisabled = false
        let content = editor()
        self.editor = { _ in content }
        self.trailing = nil
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isChat {
                if !images.isEmpty || !files.isEmpty || preparation.error != nil || isLoading {
                    attachmentControls.frame(maxWidth: 748, alignment: .leading)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity)
                }
                editor(paste).environment(\.pasteComposerImages, paste)
            } else {
                editor(paste)
                    .environment(\.pasteComposerImages, paste)
                    .disabled(editorDisabled)
                attachmentControls
            }
        }
        .onChange(of: images, initial: true) { _, images in
            thumbnails = images.map { Self.thumbnail(from: $0, maximumPixelSize: 144) }
        }
    }

    private var attachmentControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty || !files.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(images.indices, id: \.self) { index in
                            preview(index < thumbnails.count ? thumbnails[index] : nil, index: index)
                        }
                        #if os(iOS)
                        ForEach(files.indices, id: \.self) { index in
                            let name = files[index].name
                            attachment(removeLabel: "Remove \(name)", remove: { files.remove(at: index) }) {
                                Label(name, systemImage: "doc.text")
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1).truncationMode(.middle)
                                    .padding(.leading, 12).padding(.trailing, 20)
                                    .frame(maxWidth: 190)
                            }
                        }
                        #else
                        ForEach(files.indices, id: \.self) { index in
                            let document = files[index]
                            HStack(spacing: 8) {
                                Image(systemName: "doc")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(document.name).lineLimit(1).truncationMode(.middle)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(document.data.count), countStyle: .file))
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    files.remove(at: index)
                                    preparation.error = nil
                                } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).disabled(isLoading)
                                .accessibilityLabel("Remove \(document.name)")
                            }
                            .font(.callout).padding(10).frame(maxWidth: 250)
                            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
                        }
                        #endif
                    }
                }
                .scrollIndicators(.hidden)
            }
            HStack(spacing: 8) {
                if !isChat {
                    promptButtons
                        .disabled(editorDisabled)
                }
                if isLoading { ProgressView().controlSize(.small).accessibilityLabel("Preparing attachments") }
                if !isChat, let trailing {
                    Spacer(minLength: 4)
                    trailing
                }
            }
            if let error = preparation.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var promptButtons: some View {
        #if os(iOS)
        if let pasteTarget {
            Button { choosingFiles = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "paperclip")
                    Text("Files")
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isLoading || atLimit)
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    prepare(count: urls.count) {
                        urls.map { url in .file { try await PromptFileReader.selectedFile(url) } }
                    }
                case .failure(let failure): preparation.error = failure.localizedDescription
                }
            }
            PromptPasteControl(target: pasteTarget)
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 44)
                .accessibilityLabel("Paste into prompt")
                .disabled(isLoading)
        }
        #else
        PasteButton(supportedContentTypes: [.image], payloadAction: paste)
            .controlSize(.small)
            .accessibilityLabel("Paste images")
            .disabled(isLoading || atLimit)
        #endif
    }

    #if os(iOS)
    private func attachment(removeLabel: String, remove: @escaping () -> Void, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(height: 60)
            .background(Color(uiColor: .quaternarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.top, 6)
            .padding(.trailing, 6)
            .overlay(alignment: .topTrailing) {
                Button {
                    remove()
                    preparation.error = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(.black.opacity(0.7), in: Circle())
                        .overlay(Circle().strokeBorder(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 1.5))
                        .frame(width: 44, height: 44, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(removeLabel)
                .disabled(isLoading)
            }
    }

    private func preview(_ image: CGImage?, index: Int) -> some View {
        attachment(removeLabel: "Remove image \(index + 1)", remove: {
            Self.remove(at: index, images: &images, thumbnails: &thumbnails)
        }) {
            Group {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo")
                }
            }
            .frame(width: 60, height: 60)
            .accessibilityHidden(true)
        }
    }
    #else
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

    #endif

    /// Removes the preview with its image, so the render before the previews
    /// are decoded again doesn't show the removed image's preview (GIT-5.47).
    static func remove(at index: Int, images: inout [Data], thumbnails: inout [CGImage?]) {
        guard images.indices.contains(index) else { return }
        images.remove(at: index)
        if index < thumbnails.count { thumbnails.remove(at: index) }
    }

    private var atLimit: Bool { images.count + files.count >= WorktreeAgentConfiguration.maximumPromptImageCount }

    private enum Input {
        case chatDocument(NSItemProvider, UTType, acceptsDocuments: Bool)
        case image(Future<Data?, Never>)
        case file(() async throws -> WorktreePromptFile)
    }

    private func paste(_ providers: [NSItemProvider]) {
        prepare(count: providers.count) {
            providers.map { provider in
                // A document may also advertise a thumbnail.
                let type = provider.composerDocumentType
                // A chosen file without an extension, such as a Makefile, has no more exact type.
                let chatType = type ?? (provider.registeredContentTypes == [.data] ? .data : nil)
                if case .chat(let acceptsDocuments) = destination, let chatType {
                    return .chatDocument(provider, chatType, acceptsDocuments: acceptsDocuments)
                }
                if isChat || (type == nil && provider.isPromptImage) {
                    return .image(Self.png(from: provider))
                }
                return .file(PromptFileReader.document(from: provider, preferredType: type))
            }
        }
    }

    private func prepare(count: Int, start: () -> [Input]) {
        guard count > 0 else { return }
        guard !isLoading else {
            preparation.error = "Wait for the current attachments to finish, then paste again."
            return
        }
        guard count <= WorktreeAgentConfiguration.maximumPromptImageCount - images.count - files.count else {
            preparation.error = "Attach up to \(WorktreeAgentConfiguration.maximumPromptImageCount) items."
            return
        }
        preparation.error = nil
        // UIKit grants access to external providers only during performDrop.
        // Start every read now, then consume the results in drag order.
        let inputs = start()
        preparation.task = Task { @MainActor in
            defer { preparation.task = nil }
            var pictures: [Data] = []
            var documents: [WorktreePromptFile] = []
            for input in inputs {
                do {
                    switch input {
                    case .chatDocument(let provider, let type, let acceptsDocuments):
                        guard acceptsDocuments else {
                            preparation.error = "Update the host to paste documents in Chat."
                            return
                        }
                        guard let file = await Self.document(from: provider, type: type) else {
                            preparation.error = "Couldn’t read the document. Choose a file up to 4 MB."
                            return
                        }
                        documents.append(file)
                    case .image(let request):
                        guard let image = await request.value else {
                            preparation.error = "A clipboard attachment could not be prepared."
                            return
                        }
                        pictures.append(image)
                    case .file(let load):
                        documents.append(try await load())
                    }
                } catch let failure {
                    preparation.error = failure.localizedDescription
                    return
                }
                guard !Task.isCancelled else { return }
                let sizeError = isChat
                    ? AgentChatDocument.validationError(files + documents, images: images + pictures)
                    : WorktreeAgentConfiguration.attachmentError(images: images + pictures, files: files + documents)
                if let sizeError {
                    preparation.error = sizeError
                    return
                }
            }
            // A completed Chat send may have cleared earlier attachments during a read.
            if !pictures.isEmpty { images += pictures }
            if !documents.isEmpty { files += documents }
        }
    }

    static func document(from provider: NSItemProvider, type: UTType) async -> AgentChatDocument? {
        let suggested = provider.suggestedName
        // The provider's temporary URL expires when its completion handler returns.
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                var name = suggested ?? url.lastPathComponent
                if (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension {
                    name += "." + ext
                }
                let file = try? PromptFileReader.readFile(url, name: name, maximumBytes: AgentChatDocument.maximumBytes)
                continuation.resume(returning: file.flatMap {
                    $0.data.isEmpty || $0.data.count > AgentChatDocument.maximumBytes ? nil : $0
                })
            }
        }
    }

    private static func png(from provider: NSItemProvider) -> Future<Data?, Never> {
        Future { complete in
            let types = provider.registeredContentTypes
            guard let type = types.first(where: { $0 == .png }) ?? types.first(where: { $0.conforms(to: .image) }) else {
                return complete(.success(nil))
            }
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                promptImageQueue.async {
                    complete(.success(data.flatMap { Self.normalizedPNG($0) }))
                }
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

#if os(iOS)
/// Keep the system paste permission behavior with the same plain styling as Files.
private struct PromptPasteControl: UIViewRepresentable {
    let target: UIPasteConfigurationSupporting

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.baseForegroundColor = .systemBlue
        configuration.baseBackgroundColor = .secondarySystemGroupedBackground
        return UIPasteControl(configuration: configuration)
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        let activeTarget = context.environment.isEnabled ? target : nil
        if control.target !== activeTarget { control.target = activeTarget }
    }
}
#endif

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

    nonisolated static func readFile(_ url: URL, name: String,
                                     maximumBytes: Int = WorktreeAgentConfiguration.maximumPromptImageBytes) throws -> WorktreePromptFile {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ReadError.unavailable
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Read at most one byte over budget so the usual limit message applies.
        let limit = maximumBytes + 1
        var data = Data()
        while data.count < limit, let chunk = try handle.read(upToCount: limit - data.count), !chunk.isEmpty {
            data.append(chunk)
        }
        return WorktreePromptFile(name: name, data: data)
    }

    @MainActor static func document(from provider: NSItemProvider, preferredType: UTType?) -> () async throws -> WorktreePromptFile {
        #if os(iOS)
        let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        let scopedURL = Future<URL?, Never> { complete in
            guard hasFileURL else { return complete(.success(nil)) }
            _ = provider.loadObject(ofClass: NSURL.self) { value, _ in
                complete(.success(value as? URL))
            }
        }
        // Files can include a plain-text name or path alongside the URL.
        // Never use that label as the contents of an inaccessible document.
        let candidates = provider.registeredContentTypes.filter { type in
            type.conforms(to: .data) && !type.conforms(to: .url)
                && !type.conforms(to: .image)
                && (!hasFileURL || (!type.isDynamic && !type.conforms(to: .text) && type != .data))
        }
        #else
        // The Mac editor creates providers from Finder URLs. A text file's
        // plain-text representation contains the file itself, not a path label.
        let candidates = provider.registeredContentTypes.filter {
            $0.conforms(to: .data) && !$0.conforms(to: .url)
        }
        #endif
        let suggested = provider.suggestedName
        let preferred = preferredType ?? suggested.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
        let file = Future<WorktreePromptFile, Error> { complete in
            guard let type = candidates.first(where: { $0 == preferred }) ?? candidates.first else {
                return complete(.failure(ReadError.unavailable))
            }
            // The system removes the temporary copy when this callback returns.
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                complete(Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    return try readFile(url, name: suggested ?? url.lastPathComponent)
                })
            }
        }
        return {
            #if os(iOS)
            // A bare clipboard URL isn't permission to read a local file.
            if let url = await scopedURL.value, url.isFileURL,
               let original = try? await selectedFile(url, requireScope: true) {
                return original
            }
            #endif
            return try await file.value
        }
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
    private var suggestedFileType: UTType? {
        suggestedName.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
    }

    // A file URL may be accompanied only by a preview. Let the file
    // reader request the original unless the file itself is an image.
    fileprivate var isPromptImage: Bool {
        guard hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return false }
        if hasItemConformingToTypeIdentifier(UTType.fileURL.identifier), let type = suggestedFileType {
            return type.conforms(to: .image)
        }
        return true
    }

    /// Keep plain text and links on the system paste path. Files may also
    /// advertise a thumbnail, which must not replace the original document.
    package var composerDocumentType: UTType? {
        let types = registeredContentTypes
        if let type = suggestedFileType, type != .data, !type.conforms(to: .image), !type.conforms(to: .url),
           let registered = types.first(where: { $0.conforms(to: type) }) {
            return registered
        }
        if types.contains(.pdf) { return .pdf }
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
