import Foundation
import Testing
@testable import GrafttyProtocol

struct RemoteOpenOfferTests {
    @Test("@spec IMAGE-2.1: When a native preview offer crosses a host connection, the application shall preserve optional native preview intent, collection identity and recipient metadata while decoding absent or unknown intent without treating it as a native preview request.")
    func imageIntentRoundTripsAndLegacyOffersRemainUnspecified() throws {
        let image = RemoteOpenOffer(id: UUID(), filename: "image.png", byteCount: 4, paneSessionName: "pane",
                                    previewKind: "image", previewOwnerDeviceID: .init(value: "phone"))
        #expect(image.isNativePreview)
        let collection = RemoteOpenOffer(id: UUID(), filename: "explanation.html", byteCount: 4, paneSessionName: "pane",
                                         previewKind: "file", previewOwnerDeviceID: .init(value: "phone"), previewGroupID: UUID())
        #expect(collection.isNativePreview)
        #expect(try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONEncoder().encode(collection)) == collection)
        let encoded = try JSONEncoder().encode(image)
        #expect(try JSONDecoder().decode(RemoteOpenOffer.self, from: encoded) == image)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "previewKind")
        legacy.removeValue(forKey: "previewOwnerDeviceID")
        let old = try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.previewKind == nil)
        #expect(old.previewGroupID == nil)
        #expect(!old.isNativePreview)
        #expect(old.previewOwnerDeviceID == nil)
        legacy["previewKind"] = "future"
        #expect(try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONSerialization.data(withJSONObject: legacy)).previewKind == "future")
    }
    @Test("@spec PORTS-5.38: When a remote open offer crosses a host connection, the application shall preserve its originating pane session and the paired device meant to open it, and decode older offers without those identities as unspecified.")
    func paneIdentityRoundTripsWithoutChangingLegacyOffers() throws {
        let url = URL(string: "https://example.com/authorize?state=unchanged")!
        let offer = RemoteOpenOffer(id: UUID(), filename: url.absoluteString, byteCount: 0,
                                    url: url, paneSessionName: "graftty-pane", browserOwnerDeviceID: RemoteDeviceID(value: "phone"), controlEpoch: 7)
        let bytes = try JSONEncoder().encode(offer)
        #expect(try JSONDecoder().decode(RemoteOpenOffer.self, from: bytes) == offer)
        var old = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        old.removeValue(forKey: "paneSessionName")
        old.removeValue(forKey: "browserOwnerDeviceID")
        old.removeValue(forKey: "controlEpoch")
        let legacy = try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.paneSessionName == nil)
        #expect(legacy.browserOwnerDeviceID == nil)
        #expect(legacy.controlEpoch == nil)
        #expect(legacy.url == url)
        #expect(legacy.id == offer.id)
        let file = RemoteOpenOffer(id: UUID(), filename: "report.pdf", byteCount: 4, paneSessionName: "graftty-pane",
                                   browserOwnerDeviceID: RemoteDeviceID(value: "laptop"))
        #expect(try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONEncoder().encode(file)) == file)
    }
    @Test("@spec IMAGE-2.14: When a client browses worktree previews, the application shall show the newest collection first, preserve file order within each collection, and include previews from other panes and devices without including ordinary browser offers.")
    func sharedPreviewCollectionOrder() {
        let group = UUID()
        let a = RemoteOpenOffer(id: UUID(), filename: "a.html", byteCount: 1, paneSessionName: "a", previewKind: "file", previewGroupID: group)
        let b = RemoteOpenOffer(id: UUID(), filename: "b.png", byteCount: 1, paneSessionName: "a", previewKind: "file", previewGroupID: group)
        let c = RemoteOpenOffer(id: UUID(), filename: "c.html", byteCount: 1, paneSessionName: "b", previewKind: "file", previewOwnerDeviceID: .init(value: "another-phone"))
        let browser = RemoteOpenOffer(id: UUID(), filename: "url", byteCount: 0, url: URL(string: "https://example.com"))
        let collections = RemoteOpenOffer.previewCollections(in: [a, b, browser, c])
        #expect(collections.map(\.id) == [c.id, group])
        #expect(collections.last?.offers == [a, b])
        #expect(collections.last?.title == "a.html + 1 more")
    }

    @Test("@spec PREVIEW-2.11: When clients browse preview history, the application shall use the first filename and remaining file count as the collection title, preserve optional creation times across connections, and omit unknown times from legacy offers.")
    func collectionLabelsAndTimesRemainCompatible() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let group = UUID()
        let first = RemoteOpenOffer(id: UUID(), filename: "report.html", byteCount: 1,
            previewKind: "file", previewGroupID: group, createdAt: now)
        let second = RemoteOpenOffer(id: UUID(), filename: "chart.png", byteCount: 1,
            previewKind: "file", previewGroupID: group, createdAt: now)
        let collection = try #require(RemoteOpenOffer.previewCollections(in: [first, second]).first)
        #expect(collection.title == "report.html + 1 more")
        #expect(collection.createdAt == now)
        #expect(collection.menuTitle.contains(now.formatted(date: .omitted, time: .shortened)))
        #expect(try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONEncoder().encode(first)) == first)
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
        legacy.removeValue(forKey: "createdAt")
        let decoded = try JSONDecoder().decode(RemoteOpenOffer.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.createdAt == nil)
        #expect(RemoteOpenOffer.previewCollections(in: [decoded]).first?.menuTitle == "report.html")
    }

}
