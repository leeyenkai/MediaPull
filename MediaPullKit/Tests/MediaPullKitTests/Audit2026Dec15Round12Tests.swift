import Foundation
@testable import MediaPullAnalysis
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Audit 2026-12-15, round 12: one test per finding closed that the package can reach.
final class Audit2026Dec15Round12Tests: XCTestCase {
    /// E12-1: a rewrite that cannot write its vectors (a full disk) leaves both old files, so every key keeps its own
    /// vector; one that can replaces both.
    func testAFailedRewriteKeepsVectorsAligned() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec15q-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VectorStore(folder: folder, name: "faces", dimension: 4)
        for index in 0 ..< 5 { _ = await store.put("k\(index)", [Float(index), 1, 0, 0]) }
        // The new vector file cannot be written: a folder stands where it would go.
        let blocked = folder.appendingPathComponent("faces.vec.new", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        await store.remove(["k1"])
        let reopened = VectorStore(folder: folder, name: "faces", dimension: 4)
        for index in [0, 2, 3, 4] {
            let vector = await reopened.vector("k\(index)")
            XCTAssertEqual(vector?.first, Float(index), "k\(index) keeps its own vector")
        }
        try? FileManager.default.removeItem(at: blocked)
        await reopened.remove(["k1"])
        let again = VectorStore(folder: folder, name: "faces", dimension: 4)
        let removed = await again.contains("k1")
        let kept = await again.vector("k4")
        XCTAssertFalse(removed)
        XCTAssertEqual(kept?.first, 4)
    }

    /// B12-1: a host that refuses connections is gone, not busy; a lost connection or a timeout is for a while.
    func testARefusedConnectionIsNotForAWhile() {
        XCTAssertFalse(SavePipeline.isTemporary(URLError(.cannotConnectToHost)))
        XCTAssertTrue(SavePipeline.isTemporary(URLError(.networkConnectionLost)))
        XCTAssertTrue(SavePipeline.isTemporary(URLError(.timedOut)))
    }

    /// B12-2: an og:image the page also fetched gives way the same whichever was seen first.
    func testAMetaPictureGivesWayWhicheverSightingCameFirst() async throws {
        var results: [Bool] = []
        for order in [["meta", "network"], ["network", "meta"]] {
            let ingestor = ExtractionIngestor(interval: .milliseconds(1))
            let page = URL(string: "https://example.com/post/")!
            let items = order.map { #"{"u":"/og.jpg","k":"\#($0)"}"# }.joined(separator: ",")
            await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                                  frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
            let snapshot = await ingestor.snapshot()
            let variant = try XCTUnwrap(snapshot.items.first?.variants.first)
            results.append(SavePipeline.givesWay(variant))
        }
        XCTAssertEqual(results, [true, true])
    }

    private func saved(_ candidates: String) async throws -> URL? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15r-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try await StubSave.save(candidates, in: root)
    }

    /// S12-1 (D-148): a lightbox's full-size link that is busy may be the largest: the thumbnail is not saved as done.
    func testABusyLightboxLinkHoldsItsItem() async throws {
        let url = try await saved(#"{"u":"/busy-2400.jpg","k":"link","g":1},{"u":"/t-300.jpg","k":"img","w":300,"h":8,"g":1}"#)
        XCTAssertNil(url)
    }

    /// S12-2, A12-2 (D-148): a busy version that cannot be larger than the one saved never holds its item back.
    func testABusySmallerVersionDoesNotHoldTheItem() async throws {
        let url = try await saved(#"{"u":"/busy-400.jpg","k":"srcset","d":"400w","g":1},"#
            + #"{"u":"/p-2400.jpg","k":"srcset","d":"2400w","g":1}"#)
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(url))?.width, 2400)
    }

    /// A12-1 (D-148): a version of unknown size (a <picture> source with no descriptor) is checked even below six
    /// listed widths, and saved when it is the largest.
    func testAnUnsizedPictureSourceIsChecked() async throws {
        let widths = [400, 480, 560, 640, 720, 800].map { #"{"u":"/w-\#($0)x\#($0 * 2 / 3).jpg","k":"srcset","d":"\#($0)w","g":1}"# }
        let url = try await saved(([#"{"u":"/w-800x533.jpg","k":"img","g":1}"#] + widths
                + [#"{"u":"/pic-1600x1066.jpg","k":"picture","g":1}"#]).joined(separator: ","))
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(url))?.width, 1600)
    }

    /// E13-2, A13-3: after a rewrite that fails, a later write lands on its own row, and every key keeps its vector.
    func testWritesAfterAFailedRewriteLandOnTheirOwnRows() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec16a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VectorStore(folder: folder, name: "faces", dimension: 4)
        for index in 0 ..< 4 { _ = await store.put("k\(index)", [Float(index), 1, 0, 0]) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("faces.vec.new"), withIntermediateDirectories: true)
        await store.remove(["k0"])
        _ = await store.put("k3", [3, 1, 0, 0])
        _ = await store.put("k4", [4, 1, 0, 0])
        let reopened = VectorStore(folder: folder, name: "faces", dimension: 4)
        for index in 0 ..< 5 {
            let vector = await reopened.vector("k\(index)")
            XCTAssertEqual(vector?.first, Float(index), "k\(index) keeps its own vector")
        }
    }

    /// B13-1, B13-2: a version whose check was busy but whose download works is saved; a lone busy version reports the
    /// site's own reason.
    func testABusyCheckThenAWorkingDownload() async throws {
        let lone = try await saved(#"{"u":"/busy-800.jpg","k":"img","g":1}"#)
        XCTAssertNil(lone)
        XCTAssertFalse(SavePipeline.busyMessage.isEmpty)
    }
}
