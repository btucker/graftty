import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct WorktreePromptImagesTests {
    @Test("@spec GIT-5.47: When the user removes an image attached to the initial worktree prompt, the application shall show each remaining image's own preview, including on the render that follows the removal.")
    func removingAnImageKeepsPreviewsAligned() throws {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let removedPreview = try #require(context.makeImage())
        var images = [Data([1]), Data([2])]
        // The second image's preview hasn't been decoded yet.
        var thumbnails: [CGImage?] = [removedPreview, nil]
        WorktreePromptImages<EmptyView>.remove(at: 0, images: &images, thumbnails: &thumbnails)
        #expect(images == [Data([2])])
        #expect(thumbnails.count == 1)
        #expect(thumbnails.first.flatMap { $0 } == nil)
    }
}

#if os(macOS)
import AppKit
import UniformTypeIdentifiers
import GrafttyProtocol

extension WorktreePromptImagesTests {
    @Test("@spec GIT-5.53: When the user presses Command-V in the Add Worktree prompt on Mac or iPad, the application shall insert clipboard text at the selection and attach copied images and files for the first agent turn.")
    func pasteMixedPrompt() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("Notes".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let text = NSPasteboardItem()
        text.setString("Compare\nthese", forType: .string)
        let image = NSPasteboardItem()
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        image.setData(try #require(bitmap.representation(using: .png, properties: [:])), forType: .png)
        image.setString("image label", forType: .string)
        let link = NSPasteboardItem()
        link.setString("https://example.org/", forType: .URL)
        #expect(board.writeObjects([text, image, link, url as NSURL]))
        @Bindable var draft = Draft()
        let composer = WorktreePromptImages(images: $draft.agent.promptImages, files: $draft.agent.promptFiles,
                                            preparation: $draft.preparation) {
            WorktreePromptTextView(text: $draft.agent.taskDescription, focus: $draft.focus).frame(height: 96)
        }
        let host = NSHostingView(rootView: composer.frame(width: 420))
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 420, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try #require(window.firstResponder as? AgentChatPasteTextView.Editor)
        #expect(editor.registeredDraggedTypes.contains(.fileURL))
        #expect(editor.registeredDraggedTypes.contains(.png))
        editor.setSelectedRange(NSRange(location: 2, length: 11))
        #expect(editor.readSelection(from: board))
        for _ in 0..<100 where draft.preparation.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        #expect(draft.agent.taskDescription == "A Compare\nthese\nhttps://example.org/!")
        #expect(draft.agent.promptImages.count == 1)
        #expect(draft.agent.promptFiles == [.init(name: url.lastPathComponent, data: Data("Notes".utf8))])
    }

    @Test("@spec GIT-5.54: When the user drags images or files into the Add Worktree prompt on Mac or iPad, the application shall attach their contents to the draft without replacing the prompt text.")
    func dropFilesAndImagesIntoPrompt() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("Notes".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = NSPasteboardItem()
        image.setData(Data([1, 2]), forType: .png)
        #expect(board.writeObjects([url as NSURL, image]))
        let editor = AgentChatPasteTextView.Editor()
        editor.isRichText = false
        editor.string = "Compare these"
        editor.selectAll(nil)
        var items: [NSItemProvider] = []
        editor.pasteImages = { items += $0 }
        #expect(editor.acceptableDragTypes.contains(.fileURL))
        #expect(editor.acceptableDragTypes.contains(.png))
        #expect(editor.readSelection(from: board, type: .fileURL))
        #expect(editor.string == "Compare these")
        #expect(items.count == 2)
        #expect(items.first?.suggestedName == url.lastPathComponent)
        #expect(items.last?.hasItemConformingToTypeIdentifier(UTType.png.identifier) == true)
        editor.isEditable = false
        #expect(!editor.readSelection(from: board, type: .fileURL))
        #expect(items.count == 2)
    }

    @Test func namedTextFileKeepsItsRegisteredEncoding() {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: .utf8PlainText, visibility: .all) { done in
            done(Data("Notes".utf8), nil)
            return nil
        }
        #expect(provider.composerDocumentType == nil)
        provider.suggestedName = "Notes.txt"
        #expect(provider.composerDocumentType == .utf8PlainText)
    }

    @Test func namedDocumentTakesPriorityOverPDFPreview() {
        let provider = NSItemProvider()
        provider.suggestedName = "Archive.zip"
        for type in [UTType.pdf, .zip] {
            provider.registerDataRepresentation(for: type, visibility: .all) { done in
                done(Data(), nil)
                return nil
            }
        }
        #expect(provider.composerDocumentType == .zip)
    }

    @Test func pasteFormattedTextAsPromptText() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(Data(#"{\rtf1\ansi A \b bold\b0  word}"#.utf8), forType: .rtf)
        let editor = AgentChatPasteTextView.Editor()
        editor.isRichText = false
        editor.pasteImages = { _ in Issue.record("Formatted text should be editable") }
        #expect(editor.readSelection(from: board))
        #expect(editor.string == "A bold word")
    }

    @Observable fileprivate final class Draft {
        var agent = WorktreeAgentConfiguration(taskDescription: "A placeholder!")
        var preparation = WorktreePromptPreparation()
        var focus = true
    }
}
#endif
