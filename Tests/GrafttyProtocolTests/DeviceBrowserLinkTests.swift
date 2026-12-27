import Foundation
import Testing
import GrafttyProtocol

struct DeviceBrowserLinkTests {
    private func url(_ string: String) throws -> URL { try #require(URL(string: string)) }

    @Test("@spec CHROME-4.9: While a page can open on the user's device or on its host, the application shall name each choice after the device or host whose browser it uses, describe a page loaded through the host as localhost via that host, and call a host without a name Host.")
    func placesAreNamed() {
        let place = BrowserPlace(device: "iPhone", host: "mini")
        #expect(place.openOn(place.device) == "Open on iPhone")
        #expect(place.openOn(place.host) == "Open on mini")
        #expect(place.hostTabs == "Chrome on mini")
        #expect(place.tunneled == "localhost via mini")
        for unnamed in [nil, "", "  \n"] {
            #expect(BrowserPlace(device: "This Mac", host: unnamed).host == "Host")
        }
    }

    @Test("@spec CHROME-4.20: When a link opens in the browser of the user's device, the application shall load a localhost page through the host, ask the host to approve a public sign-in page that returns to localhost, open other public pages directly, and refuse a localhost return address it cannot identify, an address or return address that means something else on each machine, such as 0.0.0.0, and any link that is not HTTP or HTTPS.")
    func linksAreClassified() throws {
        #expect(DeviceBrowserLink(url: try url("http://localhost:3000/a?b=1")) == .hostPage)
        #expect(DeviceBrowserLink(url: try url("http://127.0.0.1:3000/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A4000%2Fcb")) == .hostPage)
        #expect(DeviceBrowserLink(url: try url("https://example.com/")) == .publicPage)
        #expect(DeviceBrowserLink(url: try url("https://example.com/?redirect_uri=https%3A%2F%2Fexample.org%2Fcb")) == .publicPage)
        #expect(DeviceBrowserLink(url: try url("https://example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A4000%2Fcb")) == .signIn)
        let twice = "redirect_uri=http%3A%2F%2Flocalhost%3A4000%2Fcb&redirect_uri=https%3A%2F%2Fexample.org%2Fcb"
        #expect(DeviceBrowserLink(url: try url("https://example.com/authorize?\(twice)")) == .unsupportedReturn)
        func encoded(_ address: String) -> String {
            address.replacingOccurrences(of: "[", with: "%5B").replacingOccurrences(of: "]", with: "%5D")
        }
        for address in ["0.0.0.0", "0", "[::]", "[::ffff:0:0]", "169.254.10.1", "2852039166"] {
            #expect(DeviceBrowserLink(url: try url("http://\(address):3000/")) == .unopenable, "\(address)")
            #expect(DeviceBrowserLink(url: try url("http://\(address):3000/?redirect_uri=http%3A%2F%2Flocalhost%3A4000%2Fcb")) == .unopenable, "\(address)")
            #expect(DeviceBrowserLink(url: try url("https://example.com/authorize?redirect_uri=http%3A%2F%2F\(encoded(address))%3A4000%2Fcb")) == .unsupportedReturn, "\(address)")
        }
        for address in ["127.1", "2130706433", "[::ffff:7f00:1]"] {
            #expect(DeviceBrowserLink(url: try url("http://\(address):3000/")) == .hostPage, "\(address)")
            #expect(DeviceBrowserLink(url: try url("https://example.com/authorize?redirect_uri=http%3A%2F%2F\(encoded(address))%3A4000%2Fcb")) == .signIn, "\(address)")
        }
        // Browsers read these as 127.0.0.1, though Foundation finds no host in them.
        for text in ["http:127.0.0.1:3000/", "http:///127.0.0.1:3000/"] {
            #expect(DeviceBrowserLink(url: try url(text)) == .unopenable, "\(text)")
            #expect(DeviceBrowserLink(url: try url("https://example.com/authorize?redirect_uri=\(text)")) == .unsupportedReturn, "\(text)")
        }
        #expect(DeviceBrowserLink(url: try url("file:///etc/hosts")) == nil)
        #expect(DeviceBrowserLink(url: try url("graftty://open")) == nil)
    }

    @Test func checkingAPageAgainAcceptsOnlyItsOwnServer() async throws {
        func check(_ page: String, answer: WorktreeManagementResponse) async throws -> (BrowserDestination?, [WorktreeManagementRequest]) {
            var sent: [WorktreeManagementRequest] = []
            let listener = await WorktreePortClient.checkAgain(try url(page), in: "/tree") { sent.append($0); return answer }
            return (listener, sent)
        }
        let server = try url("http://127.0.0.1:3000/")
        let (listener, sent) = try await check("http://localhost:3000/a?b=1", answer: .openResource(.agentPort(server)))
        #expect(listener == BrowserDestination(url: server))
        #expect(sent == [.openResource(worktreeID: "/tree", request: .port(3000, host: "localhost"))])
        let gone = WorktreeManagementResponse.error(code: "port-unavailable", message: "Gone", forceAllowed: false, shortStatus: nil)
        for (page, answer) in [("http://localhost:3000/", gone), ("http://localhost:4000/", .openResource(.agentPort(server))),
                               ("http://[::1]:3000/", .openResource(.agentPort(server)))] {
            #expect(try await check(page, answer: answer).0 == nil, "\(page)")
        }
        // Its return address needs a second port.
        let signIn = try await check("http://localhost:3000/?redirect_uri=http%3A%2F%2Flocalhost%3A4000%2Fcb", answer: .openResource(.agentPort(server)))
        #expect(signIn.0 == nil && signIn.1.isEmpty)
    }

    @Test func aPaneMissingFromTheHostsListIsExplained() {
        #expect(BrowserPlace(device: "iPhone", host: "mini").paneNotListed
                == "This pane isn’t in the latest list from mini. Reopen its worktree and try again.")
    }

    @Test func onlyRelayedLinksUseTheIsolatedPage() async throws {
        let page = try url("http://localhost:3000/a?b=1")
        let row = WorktreePanes(path: "/fixture", displayName: "fixture", repoDisplayName: "fixture", displayBranch: "main",
                                state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        let direct = try await AgentLink.resolve(page, in: row, deviceID: nil) { _ in .openResource(.agentPort(page)) }
        #expect(AgentPageBrowser(link: direct) == .device)
        #expect(AgentPageBrowser(link: try .relayed(page, response: .openResource(.agentPort(page)))) == .isolated)
    }
}
