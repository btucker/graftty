import AppKit
import GhosttyKit
import Testing
@testable import Graftty

@MainActor
@Suite("@spec TERM-12.17: When the renderer requests clipboard types only, the application shall report available text types without reading clipboard contents or taking display control.")
struct GhosttyClipboardReadTests {
    @Test("@spec TERM-8.15: When a terminal clipboard write requires confirmation, the application shall discard it before changing the pasteboard.")
    func clipboardWriteHonorsConfirmation() {
        "text/plain".withCString { mime in
            "A".withCString { bytes in
                var entry = ghostty_clipboard_content_s(mime: mime, data: bytes, len: 1)
                #expect(GhosttyClipboardWrite.text(from: &entry, count: 1, requiresConfirmation: true) == nil)
                #expect(GhosttyClipboardWrite.text(from: &entry, count: 1, requiresConfirmation: false) == "A")
            }
        }
    }

    @Test func acceptsTypeListingWithoutRequestedMIMEs() {
        #expect(GhosttyClipboardRead.accepts(nil, count: 0, listOnly: true))
        #expect(!GhosttyClipboardRead.accepts(nil, count: 0, listOnly: false))
        for mime in ["text/plain", "image/png"] {
            mime.withCString { pointer in
                let types: [UnsafePointer<CChar>] = [pointer]
                types.withUnsafeBufferPointer {
                    #expect(GhosttyClipboardRead.accepts($0.baseAddress, count: $0.count, listOnly: true))
                    #expect(GhosttyClipboardRead.accepts($0.baseAddress, count: $0.count, listOnly: false) == (mime == "text/plain"))
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func typeListingReportsOnlyAvailableTypes(hasText: Bool) {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        if hasText { pasteboard.setString("private clipboard contents", forType: .string) }
        var reclaimed = false
        GhosttyClipboardRead.complete(requestedMIMECount: 0, includesAvailableTypes: true,
                                      pasteboard: pasteboard, reclaimControl: { reclaimed = true }) {
            let completion = $0.pointee
            #expect(completion.contents == nil)
            #expect(completion.contents_len == 0)
            #expect(completion.available_len == (hasText ? 1 : 0))
            if hasText {
                #expect(completion.available.map { String(cString: $0.pointee) } == "text/plain")
            }
        }
        #expect(!reclaimed)
    }

    @Test func textPasteReclaimsBeforeCompletingWithExactBytes() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let text = "A\0B"
        pasteboard.setString(text, forType: .string)
        var reclaimed = false
        GhosttyClipboardRead.complete(requestedMIMECount: 1, includesAvailableTypes: false,
                                      pasteboard: pasteboard, reclaimControl: { reclaimed = true }) {
            #expect(reclaimed)
            #expect($0.pointee.contents_len == 1)
            let content = $0.pointee.contents!.pointee
            #expect(content.len == text.utf8.count)
            #expect(Data(bytes: content.data, count: content.len) == Data(text.utf8))
        }
    }

    @Test func typeListingDoesNotRequestLazyClipboardData() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let provider = ClipboardReadProbe()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        pasteboard.writeObjects([item])
        GhosttyClipboardRead.complete(requestedMIMECount: 0, includesAvailableTypes: true,
                                      pasteboard: pasteboard, reclaimControl: {}) {
            #expect($0.pointee.available_len == 1)
        }
        #expect(provider.reads == 0)
        // Verify the deferred provider is observable when contents are read.
        #expect(pasteboard.string(forType: .string) == "deferred text")
        #expect(provider.reads > 0)
    }

    @Test("@spec TERM-12.35: When a renderer requests clipboard text together with available types and display control can be reclaimed, the application shall return both the exact text bytes and available types after reclaiming control.")
    func combinedTextAndTypeListingReclaimsAndReturnsContents() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let text = "A\0B"
        pasteboard.setString(text, forType: .string)
        var reclaimed = false
        GhosttyClipboardRead.complete(requestedMIMECount: 1, includesAvailableTypes: true,
                                      pasteboard: pasteboard, reclaimControl: { reclaimed = true }) {
            #expect(reclaimed)
            #expect($0.pointee.available_len == 1)
            #expect($0.pointee.available.map { String(cString: $0.pointee) } == "text/plain")
            #expect($0.pointee.contents_len == 1)
            guard let content = $0.pointee.contents?.pointee else {
                Issue.record("Combined request omitted clipboard contents")
                return
            }
            #expect(content.len == text.utf8.count)
            #expect(Data(bytes: content.data, count: content.len) == Data(text.utf8))
        }
    }

    @Test("@spec KEY-2.3: When libghostty requests a selection clipboard write or read (GHOSTTY_CLIPBOARD_SELECTION), the application shall not route it to NSPasteboard.general, so Ghostty's default macOS primary copy-on-select cannot overwrite the user's system clipboard.")
    func selectionClipboardDoesNotMapToGeneralPasteboard() {
        #expect(pasteboardForClipboard(GHOSTTY_CLIPBOARD_STANDARD) === NSPasteboard.general)
        #expect(pasteboardForClipboard(GHOSTTY_CLIPBOARD_SELECTION) == nil)
    }
}

private final class ClipboardReadProbe: NSObject, NSPasteboardItemDataProvider {
    var reads = 0
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        reads += 1
        item.setString("deferred text", forType: type)
    }
}
