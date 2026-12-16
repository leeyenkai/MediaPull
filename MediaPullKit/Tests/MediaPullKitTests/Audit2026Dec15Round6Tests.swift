import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
import XCTest

/// Audit 2026-12-15, round 6: one test per Major closed that the package can reach.
final class Audit2026Dec15Round6Tests: XCTestCase {
    /// I6-1: a highlight item the record knows only as `igh:<highlight>:<media>` and deleted on purpose stays out when the
    /// owner puts the same media in another highlight; one still in the folder keeps its other highlight copies fetchable.
    func testADeletedHighlightItemStaysOutOfAnotherHighlight() {
        let recorded: Set = ["ig:1001_cover", "igh:1001:3412345678901234567", "igh:1001:55"]
        let wild = InstagramIdentity.deletedHighlightKeys(recorded, present: ["ig:1001_cover", "ig:55", "igh:1001:55"])
        XCTAssertEqual(wild, ["igh:*:3412345678901234567"])
        XCTAssertTrue(InstagramIdentity.deletedHighlightKeys(["igh:1001:9_cover"], present: []).isEmpty, "covers are never kept out")
    }

    /// B6-1: a `.xmp` date with no offset keeps its own wall clock on a DST-change day, so Sort by Date files it on the
    /// day the text says.
    func testAnXmpDateWithoutOffsetKeepsItsDayAcrossADSTChange() throws {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Australia/Sydney"))
        let taken = TakenDate(original: "2023:10:01 00:30:00", originalOffset: nil, digitized: nil, digitizedOffset: nil)
        let facts = MediaFacts().applying(MetadataValues(fields: [.taken], taken: taken))
        let date = try XCTUnwrap(facts.captureDate)
        let offset = try XCTUnwrap(facts.captureOffset)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: offset))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour, parts.minute], [2023, 10, 1, 0, 30])
    }

    private func ingest(_ items: String) async -> [MediaItem] {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        return await ingestor.snapshot().items
    }

    /// A6-2 as D-143 has it: once the listed 1600w version is measured, the unsized lazy-load address is still a guess,
    /// tried first and passed over at save time when narrower; the measured 1600w comes before 800w.
    func testAMeasuredSrcsetWidthStillOutranksAnUnsizedLazyFallback() async throws {
        let items = await ingest(#"{"u":"/a-800.jpg","k":"lazy","d":"800w","g":1},"#
            + #"{"u":"/a-1600.jpg","k":"lazy","d":"1600w","g":1},{"u":"/a-400.jpg","k":"lazy","g":1}"#)
        var item = try XCTUnwrap(items.first)
        let index = try XCTUnwrap(item.variants.firstIndex { $0.url.lastPathComponent == "a-1600.jpg" })
        item.variants[index].pixelSize = PixelSize(width: 1600, height: 1067)
        XCTAssertEqual(SavePipeline.attemptOrder(item).map(\.url.lastPathComponent), ["a-400.jpg", "a-1600.jpg", "a-800.jpg"])
    }

    /// A6-3: a lazy-load address the page has not shown yet is still the element's own picture, so a 503 on it fails the
    /// item instead of saving its placeholder.
    func testALazyAddressCountsAsShown() {
        func variant(_ origin: VariantOrigin) -> MediaVariant {
            MediaVariant(id: "\(origin)", url: URL(string: "https://e.com/\(origin).jpg")!, format: .jpeg, origin: origin)
        }
        XCTAssertFalse(SavePipeline.givesWay(variant(.lazy)))
        XCTAssertFalse(SavePipeline.givesWay(variant(.link)), "a lightbox's full size holds its item (D-148 (2))")
        XCTAssertTrue(SavePipeline.givesWay(variant(.cdnRewrite)))
    }

    /// S6-1: a shop gallery's original, in `data-src` and in the element's link, outranks the srcset widths, as it did
    /// before D-141, and a 503 on it still fails the item.
    func testALazyAddressThatIsAlsoTheLinkRanksAsTheFullSizePicture() async throws {
        let items = await ingest(#"{"u":"/prod-600x600.jpg","k":"img","g":1},{"u":"/prod-768x768.jpg","k":"srcset","d":"768w","g":1},"#
            + #"{"u":"/prod-1024x1024.jpg","k":"srcset","d":"1024w","g":1},{"u":"/prod.jpg","k":"lazy","g":1},"#
            + #"{"u":"/prod.jpg","k":"link","g":1}"#)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.best?.url.lastPathComponent, "prod.jpg")
        let original = try XCTUnwrap(item.variants.first { $0.url.lastPathComponent == "prod.jpg" })
        XCTAssertFalse(SavePipeline.givesWay(original))
    }
}
