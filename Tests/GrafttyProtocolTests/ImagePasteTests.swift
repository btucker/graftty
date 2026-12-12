import Foundation
import Testing
@testable import GrafttyProtocol

struct ImagePasteTests {
    @Test("""
    @spec IOS-11.15: When a clipboard image is transferred, the application shall carry bounded image chunks separately from PTY bytes and require a complete, ordered upload before committing the paste.
    """)
    func transferRoundTrip() throws {
        let id = UUID()
        let bytes = Data(repeating: 0xff, count: ImagePasteMessage.chunkSize + 7)
        var upload = ImagePasteUpload()
        try upload.begin(id: id, byteCount: bytes.count)
        for offset in stride(from: 0, to: bytes.count, by: ImagePasteMessage.chunkSize) {
            let chunk = bytes.subdata(in: offset..<min(offset + ImagePasteMessage.chunkSize, bytes.count))
            let envelope = WebControlEnvelope.imagePaste(.chunk(id: id, offset: offset, data: chunk))
            let wire = envelope.encoded()
            #expect(wire.utf8.count < 16 * 1024)
            #expect(wire.utf8.count < StdErrControlFraming.maxFrameLength)
            #expect(try WebControlEnvelope.parse(Data(wire.utf8)) == envelope)
            try upload.append(id: id, offset: offset, data: chunk)
        }
        #expect(try upload.finish(id: id) == bytes)
        #expect(throws: (any Error).self) { try upload.finish(id: id) }
    }

    @Test(arguments: ["null", "true", "42", "\"invalid\"", "[]"])
    func malformedImageMessageIsRejected(_ message: String) {
        let wire = "{\"type\":\"imagePaste\",\"message\":\(message)}"
        #expect(throws: (any Error).self) {
            try WebControlEnvelope.parse(Data(wire.utf8))
        }
    }

    @Test("""
    @spec IOS-11.16: If an image upload is oversized, incomplete, out of order, or belongs to another request, then the application shall reject it without pasting.
    """)
    func rejectsInvalidTransfers() throws {
        let id = UUID()
        var upload = ImagePasteUpload()
        #expect(throws: (any Error).self) { try upload.begin(id: id, byteCount: ImagePasteMessage.maxImageBytes + 1) }
        #expect(throws: (any Error).self) { try upload.begin(id: id, byteCount: 0) }
        try upload.begin(id: id, byteCount: 2)
        #expect(throws: (any Error).self) { try upload.append(id: UUID(), offset: 0, data: Data([1])) }
        #expect(throws: (any Error).self) { try upload.append(id: id, offset: 1, data: Data([1])) }
        #expect(throws: (any Error).self) { try upload.append(id: id, offset: 0, data: Data([1, 2, 3])) }
        try upload.append(id: id, offset: 0, data: Data([1]))
        #expect(throws: (any Error).self) { try upload.finish(id: id) }
    }

    @Test("""
    @spec IOS-11.29: When a pasted or dropped file is transferred, the application shall name the file in the upload's begin message and the host shall advertise file uploads separately from image uploads, leaving the image upload's wire form unchanged.
    """)
    func fileUploadNamesTheFileAndKeepsImageWireForm() throws {
        let id = UUID()
        let file = WebControlEnvelope.imagePaste(.begin(id: id, byteCount: 3, fileName: "Report.pdf"))
        #expect(try WebControlEnvelope.parse(Data(file.encoded().utf8)) == file)
        let available = WebControlEnvelope.imagePaste(.fileAvailable)
        #expect(try WebControlEnvelope.parse(Data(available.encoded().utf8)) == available)

        let image = WebControlEnvelope.imagePaste(.begin(id: id, byteCount: 3))
        #expect(!image.encoded().contains("fileName"))
        // The form an older phone sends still decodes as an image upload.
        let legacy = "{\"type\":\"imagePaste\",\"message\":{\"begin\":{\"id\":\"\(id.uuidString)\",\"byteCount\":3}}}"
        #expect(try WebControlEnvelope.parse(Data(legacy.utf8)) == image)
    }

    @Test("@spec IOS-11.39: When sending or receiving a paste chunk, the application shall use a typed JSON envelope compatible with the existing file and image upload format.")
    func typedPasteWireInteroperates() throws {
        let id = UUID()
        let bytes = Data(repeating: 255, count: ImagePasteMessage.chunkSize)
        let message = ImagePasteMessage.chunk(id: id, offset: 42, data: bytes)
        let wire = WebControlEnvelope.imagePaste(message).encoded()
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message))
        let legacy = try JSONSerialization.data(withJSONObject: ["message": body, "type": "imagePaste"],
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        #expect(Data(wire.utf8) == legacy)
        #expect(try WebControlEnvelope.parse(legacy) == .imagePaste(message))
        let spoof = wire.replacingOccurrences(of: "imagePaste", with: "other")
        #expect(throws: WebControlEnvelope.ParseError.unknownType("other")) {
            try WebControlEnvelope.parse(Data(spoof.utf8))
        }
    }
}
