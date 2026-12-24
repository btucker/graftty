import Foundation
import GrafttyProtocol
import NIOCore

/// A browser is the signed-in person, but it is not a paired device. It has no
/// identity that an offer could name, so it gets only what every device may open.
extension RemoteOpenStore {
    func filesForBrowsers(worktree: String, now: Date = Date()) -> [RemoteOpenOffer] {
        list(worktree: worktree, now: now).filter {
            $0.url == nil && $0.previewOwnerDeviceID == nil && $0.browserOwnerDeviceID == nil
        }
    }

    /// Runs without suspending, so a live reload cannot mix two revisions of a file.
    func fileForBrowsers(id: UUID, worktree: String, now: Date = Date()) throws -> Data {
        guard let offer = filesForBrowsers(worktree: worktree, now: now).first(where: { $0.id == id }) else { throw Failure.expired }
        var bytes = Data(capacity: offer.byteCount)
        while bytes.count < offer.byteCount {
            let chunk = try read(id: id, worktree: worktree, offset: bytes.count, now: now)
            guard !chunk.isEmpty else { throw Failure.expired }
            bytes.append(chunk)
        }
        return bytes
    }
}

/// The empty page in which the web client renders agent-made HTML.
///
/// The host identifies a browser by its network peer, so any request that a preview
/// could send would already be signed in. The policy therefore blocks all HTTP and
/// WebSocket requests as well as the web client's origin. The host never serves the HTML
/// itself: the client reads it with a checked POST and posts it to this page, which
/// replaces its own document and keeps this policy.
///
/// The policy does not cover WebRTC, and Chromium ignores a `webrtc` directive. WebRTC
/// cannot speak to an HTTP route, but a preview can use it to send out what its file holds.
enum WebPreviewFrame {
    static let path = "/preview-frame"

    /// The policy the Mac's preview window uses (`SelectableFilePreview.htmlContentSecurityPolicy`).
    private static let policy = "sandbox allow-scripts; script-src 'unsafe-inline'; default-src 'none'; "
        + "style-src 'unsafe-inline' data:; img-src data:; font-src data:; media-src data:; base-uri 'none'; form-action 'none'"

    // A preview is not a browser. The web client's policy blocks other navigations, and
    // cancelling a link keeps the browser from replacing the preview with an error page.
    // Graphviz and other SVG tools write xlink:href.
    private static let page = Data("""
        <!DOCTYPE html>
        <meta charset="utf-8">
        <title>Preview</title>
        <script>
        addEventListener('message', function receive(event) {
          if (event.source !== parent || typeof event.data !== 'string') return;
          removeEventListener('message', receive);
          document.open();
          addEventListener('click', (click) => {
            const link = click.target instanceof Element && click.target.closest('a, area');
            const href = link && (link.getAttribute('href') ?? link.getAttribute('xlink:href'));
            if (typeof href === 'string' && !href.startsWith('#')) click.preventDefault();
          }, true);
          document.write(event.data);
          document.close();
        });
        </script>
        """.utf8)

    static func respond(context: ChannelHandlerContext, origin: WebServer.RequestOrigin) {
        writeHTTPResponse(context: context, status: .ok, body: page, contentType: "text/html; charset=utf-8",
                          framePolicy: "\(policy); frame-ancestors \(origin.httpsSource)")
    }
}
