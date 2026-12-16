import Foundation
@testable import MediaPullBrowser
@testable import MediaPullCore
import WebKit
import XCTest

/// Audit 2026-12-14 (E-M1, E-M2, D-135): pictures of different elements never merge through an address they share,
/// and an image element that shows another picture starts another item.
final class Audit2026Dec14ExtractionTests: XCTestCase {
    private let page = URL(string: "https://example.com/post/")!

    private func ingest(_ items: String, into ingestor: ExtractionIngestor = ExtractionIngestor(interval: .milliseconds(1))) async
        -> [MediaItem]
    {
        let json = #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}"
        await ingestor.ingest(json: json, frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        return await ingestor.snapshot().items
    }

    /// The item that holds a picture, by the last part of its address.
    private func item(holding name: String, in items: [MediaItem]) -> MediaItem? {
        items.first { $0.variants.contains { $0.url.lastPathComponent == name } }
    }

    func testLazyImagesSharingAPlaceholderStayApart() async throws {
        let items = await ingest("""
        {"u":"/img/grey.gif","k":"img","w":1,"h":1,"g":1},{"u":"/img/photo1.jpg","k":"lazy","g":1},
        {"u":"/img/grey.gif","k":"img","w":1,"h":1,"g":2},{"u":"/img/photo2.jpg","k":"lazy","g":2},
        {"u":"/img/photo3.jpg","k":"lazy","g":3},{"u":"/img/grey.gif","k":"img","w":1,"h":1,"g":3}
        """)
        let first = try XCTUnwrap(item(holding: "photo1.jpg", in: items))
        let second = try XCTUnwrap(item(holding: "photo2.jpg", in: items))
        let third = try XCTUnwrap(item(holding: "photo3.jpg", in: items))
        XCTAssertEqual(Set([first.id, second.id, third.id]).count, 3, "three photos, three items")
        XCTAssertFalse(second.variants.contains { $0.url.lastPathComponent == "photo1.jpg" })
    }

    func testIconLikePlaceholderHidesNoPhoto() async throws {
        let items = await ingest("""
        {"u":"/static/spacer.gif","k":"img","w":1,"h":1,"g":1},{"u":"/img/photo1.jpg","k":"lazy","g":1},
        {"u":"/static/spacer.gif","k":"img","w":1,"h":1,"g":2},{"u":"/img/photo2.jpg","k":"lazy","g":2}
        """)
        for name in ["photo1.jpg", "photo2.jpg"] {
            let found = try XCTUnwrap(item(holding: name, in: items), name)
            XCTAssertFalse(found.flags.contains(.icon), name)
        }
    }

    func testASpinnerBackgroundJoinsNoTwoPhotos() async throws {
        let items = await ingest("""
        {"u":"/img/photo1.jpg","k":"img","w":800,"h":600,"g":1},{"u":"/css/loader.gif","k":"css","g":1},
        {"u":"/img/photo2.jpg","k":"img","w":800,"h":600,"g":2},{"u":"/css/loader.gif","k":"css","g":2},
        {"u":"/img/photo3.jpg","k":"img","w":800,"h":600,"g":3},{"u":"/css/loader.gif","k":"css","g":3}
        """)
        let ids = try ["photo1.jpg", "photo2.jpg", "photo3.jpg"].map { try XCTUnwrap(item(holding: $0, in: items)).id }
        XCTAssertEqual(Set(ids).count, 3)
    }

    func testTheSamePictureInTwoElementsIsStillOneItem() async {
        let items = await ingest("""
        {"u":"/img/a.jpg","k":"img","w":400,"h":300,"g":1},{"u":"/img/a-2x.jpg","k":"srcset","d":"2x","g":1},
        {"u":"/img/a.jpg","k":"img","w":400,"h":300,"g":2},{"u":"/img/a-2x.jpg","k":"srcset","d":"2x","g":2}
        """)
        XCTAssertEqual(items.count, 1)
    }

    /// The real extraction script in a web view with no network: three lazy images behind one placeholder, and one
    /// image element whose picture is changed by the page, as a lightbox does.
    @MainActor
    func testTheExtractionScriptKeepsLazyAndLightboxPicturesApart() async throws {
        let handler = ExtractionMessageHandler()
        var messages: [String] = []
        handler.onMessage = { messages.append($0.json) }
        let configuration = WebViewSetup.configuration(handler: handler, ruleList: nil)
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        // Port 9 on the loopback address refuses at once: nothing leaves the Mac and no image loads.
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:9/"))
        webView.loadHTMLString("""
        <html><body>
        <img src="/grey.gif" data-original="/photo1.jpg"><img src="/grey.gif" data-original="/photo2.jpg">
        <img src="/grey.gif" data-original="/photo3.jpg"><img id="box" src="/slide1.jpg">
        </body></html>
        """, baseURL: base)

        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        func drain() async {
            let batch = messages
            messages.removeAll()
            for json in batch {
                await ingestor.ingest(json: json, frame: FrameInfo(frameURL: base, isMainFrame: true, origin: nil, pageURL: base,
                                                                   pageTitle: nil))
            }
        }
        func waitFor(_ name: String) async throws {
            for _ in 0 ..< 100 {
                await drain()
                if await item(holding: name, in: ingestor.snapshot().items) != nil { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("\(name) was never found")
        }
        try await waitFor("slide1.jpg")
        try await waitFor("photo3.jpg")
        _ = try await webView.evaluateJavaScript("document.getElementById('box').src = '/slide2.jpg'; true")
        try await waitFor("slide2.jpg")

        let items = await ingestor.snapshot().items
        let ids = try ["photo1.jpg", "photo2.jpg", "photo3.jpg", "slide1.jpg", "slide2.jpg"].map {
            try XCTUnwrap(item(holding: $0, in: items), $0).id
        }
        XCTAssertEqual(Set(ids).count, 5, "five pictures, five items")
    }
}
