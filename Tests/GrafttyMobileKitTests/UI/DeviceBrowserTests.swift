import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyMobileKit

@MainActor
struct DeviceBrowserTests {
    private let signIn = URL(string: "https://example.com/authorize?state=A%2Bb&redirect_uri=http%3A%2F%2Flocalhost%3A32180%2Fcallback")!

    @Test("@spec CHROME-4.9: While a page can open on the phone or on its host, the application shall name each choice after the device or host whose browser it uses, describe a page loaded through the host as localhost via that host, and call a host without a name Host.")
    func placesAreNamed() {
        let place = BrowserPlace(device: "iPhone", host: "mini")
        #expect(place.openOn(place.device) == "Open on iPhone")
        #expect(place.openOn(place.host) == "Open on mini")
        #expect(place.hostTabs == "Chrome on mini")
        #expect(place.tunneled == "localhost via mini")
        for unnamed in [nil, "", "  \n"] {
            #expect(BrowserPlace(device: "iPad", host: unnamed).host == "Host")
        }
    }

    @Test("@spec CHROME-4.10: When a link opens on the phone, the application shall start in the phone's browser and shall use host Chrome only after the user chooses the host, passing it the original URL and request identity.")
    func hostOpensOnlyWhenChosen() throws {
        let offer = RemoteOpenOffer(id: UUID(), filename: "Sign in", byteCount: 0, url: signIn, paneSessionName: "pane")
        let model = DeviceBrowserModel(url: signIn, launch: ChromeTabInitialLaunch(offer: offer))
        #expect(model.phase == .device(signIn))
        model.openOnHost()
        guard case .host(let chosen) = model.phase else { Issue.record("Choosing the host must show host Chrome"); return }
        let launch = try #require(chosen)
        #expect(launch.offerID == offer.id)
        #expect(launch.action == .launchOffer(id: offer.id, url: signIn.absoluteString))
    }

    @Test func hostTabsStartOnTheHostWithoutLaunchingAPage() {
        #expect(DeviceBrowserModel(url: nil).phase == .host(nil))
        let launch = ChromeTabInitialLaunch(id: UUID(), url: signIn.absoluteString)
        #expect(DeviceBrowserModel(url: signIn, launch: launch, startsOnHost: true).phase == .host(launch))
    }

    @Test("@spec CHROME-4.11: If the phone cannot open a link, then the application shall show the reason and offer to try the phone again or, while the user controls the pane, to open the link on the host, and shall not switch to the host automatically.")
    func failureWaitsForAChoice() {
        let model = DeviceBrowserModel(url: signIn)
        model.deviceFailed("Port busy")
        #expect(model.phase == .failed("Port busy"))
        model.openOnDevice(signIn)
        #expect(model.phase == .device(signIn))
        model.openOnHost()
        // A late failure from the abandoned phone attempt cannot cover the host page.
        model.deviceFailed("Late")
        #expect(model.phase == .host(nil))
    }

    @Test func onlyRelayedLinksUseTheIsolatedPage() async throws {
        let url = URL(string: "http://localhost:3000/a?b=1")!
        let row = WorktreePanes(path: "/fixture", displayName: "fixture", repoDisplayName: "fixture", displayBranch: "main",
                                state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        let direct = try await AgentLink.resolve(url, in: row, deviceID: nil) { _ in .openResource(.agentPort(url)) }
        #expect(AgentPageBrowser(link: direct) == .safari)
        #expect(AgentPageBrowser(link: try .relayed(url, response: .openResource(.agentPort(url)))) == .isolated)
    }

    @Test func finishingClosesTheBrowserAndKeepsItClosed() {
        let model = DeviceBrowserModel(url: signIn)
        #expect(!model.isFinished)
        model.finish()
        #expect(model.isFinished)
        model.deviceFailed("Late")
        #expect(model.phase == .device(signIn))
    }
}
