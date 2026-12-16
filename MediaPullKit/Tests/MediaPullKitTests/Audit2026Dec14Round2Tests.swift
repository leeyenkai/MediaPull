import CoreGraphics
import Foundation
import ImageIO
@testable import MediaPullBrowser
@testable import MediaPullCore
@testable import MediaPullDevices
@testable import MediaPullLibrary
@testable import MediaPullMedia
import WebKit
import XCTest

/// Audit 2026-12-14, round 2 (D-136): one test per Critical and Major closed.
final class Audit2026Dec14Round2Tests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec14b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // MARK: P-C1: a page that calls document.open() never receives a pasted file

    @MainActor
    private func page(_ html: String, onMessage: @escaping (String) -> Void = { _ in }) async throws
        -> (WKWebView, ExtractionMessageHandler)
    {
        let handler = ExtractionMessageHandler()
        handler.onMessage = { onMessage($0.json) }
        let configuration = WebViewSetup.configuration(handler: handler, ruleList: nil)
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        // Port 9 on the loopback address refuses at once: nothing leaves the Mac.
        webView.loadHTMLString(html, baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:9/")))
        for _ in 0 ..< 100 where webView.isLoading {
            try await Task.sleep(for: .milliseconds(50))
        }
        return (webView, handler)
    }

    @MainActor
    func testThePasteGuardArmsAgainAfterDocumentOpen() async throws {
        let (webView, _) = try await page("<html><body>x</body></html>")
        let script = """
        function paste() {
          const files = new DataTransfer(); files.items.add(new File(['secret'], 'id_rsa'));
          let reached = false; window.addEventListener('paste', () => { reached = true; });
          const event = new ClipboardEvent('paste', {clipboardData: files, bubbles: true, cancelable: true});
          document.body.dispatchEvent(event);
          return [reached, event.defaultPrevented];
        }
        const before = paste();
        document.open(); document.write('<html><body contenteditable>new</body></html>'); document.close();
        await new Promise(resolve => setTimeout(resolve, 50));
        const frame = document.createElement('iframe'); document.body.appendChild(frame);
        frame.contentDocument.open(); frame.contentDocument.write('<body>x</body>'); frame.contentDocument.close();
        await new Promise(resolve => setTimeout(resolve, 50));
        return JSON.stringify([before, paste()]);
        """
        let result = try await webView.callAsyncJavaScript(script, contentWorld: .page) as? String
        XCTAssertEqual(result, "[[false,true],[false,true]]", "a pasted file never reaches the page, before or after document.open()")
    }

    // MARK: D2-M2: a recycled row that keeps a shared placeholder shows another picture

    @MainActor
    func testARecycledRowWithASharedPlaceholderStartsAnotherItem() async throws {
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:9/"))
        var messages: [String] = []
        // The page's controller holds its handler weakly: kept here for the whole test.
        let (webView, handler) = try await page("""
        <html><body>
        <img id="r1" src="/grey.gif" data-src="/p1.jpg"><img id="r2" src="/grey.gif" data-src="/p2.jpg">
        <img id="r3" src="/grey.gif" data-src="/p3.jpg">
        </body></html>
        """, onMessage: { messages.append($0) })
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        func holder(_ name: String) async -> MediaItem? {
            await ingestor.snapshot().items.first { $0.variants.contains { $0.url.lastPathComponent == name } }
        }
        func waitFor(_ name: String) async throws {
            for _ in 0 ..< 100 {
                for json in messages {
                    await ingestor.ingest(json: json, frame: FrameInfo(frameURL: base, isMainFrame: true, origin: nil, pageURL: base,
                                                                       pageTitle: nil))
                }
                messages.removeAll()
                if await holder(name) != nil { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("\(name) was never found")
        }
        try await waitFor("p3.jpg")
        // The list reuses the first row for another picture; its placeholder stays.
        _ = try await webView.evaluateJavaScript("document.getElementById('r1').setAttribute('data-src', '/p7.jpg'); true")
        try await waitFor("p7.jpg")
        let first = await holder("p1.jpg")?.id, recycled = await holder("p7.jpg")?.id
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first, recycled, "the recycled row's picture is an item of its own")
        withExtendedLifetime(handler) {}
    }

    // MARK: C-1: the Timeline strip never builds a reversed range

    func testTimelineRangesAreNeverReversed() {
        // 730 days in a 600-point strip: the last point holds more than one bucket.
        XCTAssertEqual(Timeline.buckets(between: 599.5, and: 599.5, width: 600, count: 730), 729 ... 729)
        XCTAssertEqual(Timeline.buckets(between: 599.9, and: 599.2, width: 600, count: 730)?.upperBound, 729)
        XCTAssertEqual(Timeline.buckets(between: -40, and: 900, width: 600, count: 730), 0 ... 729)
        XCTAssertEqual(Timeline.buckets(between: 300, and: 0, width: 600, count: 10), 0 ... 5)
        XCTAssertNil(Timeline.buckets(between: 1, and: 2, width: 600, count: 0))
        XCTAssertNil(Timeline.buckets(between: .nan, and: 2, width: 600, count: 10))
        for start in stride(from: -5.0, through: 605, by: 0.25) {
            let range = Timeline.buckets(between: start, and: 600 - start, width: 600, count: 730)
            XCTAssertNotNil(range)
            XCTAssertTrue(range.map { $0.lowerBound >= 0 && $0.upperBound < 730 } ?? false)
        }
    }

    // MARK: W-C1: numbers read from files never trap

    func testARatingOfAnyTextNeverTraps() {
        for text in ["nan", "inf", "-inf", "1e300", "-1e300", "4", "9"] {
            let metadata = CGImageMetadataCreateMutable()
            XCTAssertTrue(CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString, text as CFString))
            let stars = MetadataWriter.rating(in: metadata)
            XCTAssertTrue(stars == nil || (1 ... 5).contains(stars ?? 0), "\(text) gave \(String(describing: stars))")
        }
        XCTAssertEqual(XMPText.coordinate(1e300, latitude: true).prefix(4), "360,")
    }

    // MARK: R2-M1: a card of the same name never prunes the first card's analysis

    func testASecondCardOfTheSameNameKeepsTheFirstCardsAnalysis() {
        let card = "/Volumes/EOS_DIGITAL"
        let path = card + "/DCIM/100CANON/IMG_0001.JPG"
        // Two cards seen at that mount point: the one mounted now is the second.
        let both: [String: Set<String>] = [card: ["UUID-A", "UUID-B"]]
        XCTAssertFalse(Volumes.analysisIsGone(path, reachable: [card], unreachable: [], holding: [], keep: [], seen: both) { _ in
            "UUID-B"
        })
        // Only one card ever seen there: a file missing from its listing is gone.
        let one: [String: Set<String>] = [card: ["UUID-A"]]
        XCTAssertTrue(Volumes.analysisIsGone(path, reachable: [card], unreachable: [], holding: [], keep: [], seen: one) { _ in "UUID-A" })
        // A card never seen before is not the first card.
        XCTAssertFalse(Volumes.analysisIsGone(path, reachable: [card], unreachable: [], holding: [], keep: [], seen: one) { _ in "UUID-C" })
        // Off the drives nothing changes: a listed folder without the file means it is gone.
        XCTAssertTrue(Volumes.analysisIsGone("/Users/x/Pictures/a.jpg", reachable: ["/Users/x/Pictures"], unreachable: [], holding: [],
                                             keep: [], seen: [:]) { _ in nil })
    }

    // MARK: R2-M2: a time-zone change does not make an imported file new

    func testAnImportedCardFileStaysImportedAfterTheTimeZoneChanges() {
        let taken = Date(timeIntervalSince1970: 1_700_000_000)
        func entry(_ date: Date, size: Int64 = 4_000_000) -> DeviceEntry {
            DeviceEntry(id: "0/DCIM/IMG_0001.JPG", ref: "DCIM/IMG_0001.JPG", storage: "0", name: "IMG_0001.JPG", isFolder: false,
                        size: size, taken: date, pairKey: "DCIM/IMG_0001")
        }
        let record = ImportRecord([entry(taken).importKey])
        XCTAssertTrue(record.holds(entry(taken)))
        // Read in Seoul, then in Paris, then in Kathmandu (+5:45) and New York: whole quarter hours apart.
        for hours in [-9.0, -14.0, 5.75, 13.0] {
            XCTAssertTrue(record.holds(entry(taken.addingTimeInterval(hours * 3600))), "\(hours) h")
        }
        XCTAssertFalse(record.holds(entry(taken.addingTimeInterval(7))), "another shot seconds apart is new")
        XCTAssertFalse(record.holds(entry(taken.addingTimeInterval(15 * 3600))), "beyond any zone is new")
        XCTAssertFalse(record.holds(entry(taken, size: 4_000_001)), "another size is new")
        let plan = ImportPlan.make([entry(taken.addingTimeInterval(-9 * 3600))], imported: record.keys, existing: [], includeClips: true)
        XCTAssertTrue(plan.items.isEmpty, "Import New brings nothing in again")

        // A record that knows its zone (D-137): only the change of zone since moves the time, so a new shot of the same
        // name and size a whole hour later, in the same zone, is new.
        let now = TimeZone.current.secondsFromGMT(for: taken)
        let known = ImportRecord([entry(taken).importKey], offsets: [entry(taken).importKey: now])
        XCTAssertFalse(known.holds(entry(taken.addingTimeInterval(3600))), "same zone: an hour later is another shot")
        let moved = ImportRecord([entry(taken).importKey], offsets: [entry(taken).importKey: now + 9 * 3600])
        XCTAssertTrue(moved.holds(entry(taken.addingTimeInterval(9 * 3600))), "read nine hours further west than it was recorded")
    }

    // MARK: FO-M1: a metadata file travels with its file whatever the case of its name

    func testAMetadataFileOfAnotherCaseTravelsWithItsFile() {
        XCTAssertEqual(MediaUnits.companions(ofLead: "Beach.jpg", in: ["Beach.jpg", "beach.jpg.json"]), ["beach.jpg.json"])
        XCTAssertEqual(MediaUnits.carried(in: ["Beach.jpg", "beach.jpg.json"]), ["beach.jpg.json"])
        // A case-sensitive volume holding both: each keeps its own.
        XCTAssertEqual(MediaUnits.companions(ofLead: "Beach.jpg", in: ["Beach.jpg", "beach.jpg", "beach.jpg.json"]), [])
        XCTAssertEqual(MediaUnits.companions(ofLead: "beach.jpg", in: ["Beach.jpg", "beach.jpg", "beach.jpg.json"]), ["beach.jpg.json"])
        // A RAW pair's member keeps its own, too.
        XCTAssertEqual(MediaUnits.companions(ofLead: "IMG_1.CR3", in: ["IMG_1.CR3", "IMG_1.JPG", "img_1.jpg.json"]),
                       ["IMG_1.JPG", "img_1.jpg.json"])
        // MediaPull's own rename of the extension's case renames the metadata file with it.
        XCTAssertEqual(MediaUnits.renamed("x.jpg.json", lead: "x.jpg", newLead: "x.JPG"), "x.JPG.json")
        XCTAssertEqual(MediaUnits.renamed("IMG_1.JPG", lead: "IMG_1.CR3", newLead: "Trip.CR3"), "Trip.JPG")
    }

    func testAMoveCarriesAMetadataFileOfAnotherCase() async throws {
        let root = try folder()
        let from = root.appendingPathComponent("from", isDirectory: true), to = root.appendingPathComponent("to", isDirectory: true)
        try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        try Data("jpeg".utf8).write(to: from.appendingPathComponent("Beach.jpg"))
        try Data("{}".utf8).write(to: from.appendingPathComponent("beach.jpg.json"))
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let entry = await journal.run(FolderOperations.move([from.appendingPathComponent("Beach.jpg")], to: to))
        XCTAssertEqual(entry.failures, [])
        let left = try FileManager.default.contentsOfDirectory(atPath: from.path)
        XCTAssertEqual(left, [], "nothing is left behind")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: to.path)).count, 2)
    }

    // MARK: R2-B1: an edit never throws away another app's save made while it ran

    func testAnInPlaceEditIsRefusedWhenTheFileChangedSinceItWasRead() async throws {
        let root = try folder()
        let file = root.appendingPathComponent("IMG_1.xmp"), copy = root.appendingPathComponent(".copy.xmp")
        try Data("<x:xmpmeta>first</x:xmpmeta>".utf8).write(to: file)
        let read = try XCTUnwrap(FileStamp(of: file))
        // Another app saves it (a new file in its place, as safe saves do).
        let saved = root.appendingPathComponent("saved.tmp")
        try Data("<x:xmpmeta>the other app's save</x:xmpmeta>".utf8).write(to: saved)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: saved)
        try Data("<x:xmpmeta>mine</x:xmpmeta>".utf8).write(to: copy)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        var entry = JournalEntry(id: UUID(), title: "Edit", root: root.path, date: Date(), steps: [], failures: [], undone: false,
                                 finished: false)
        do {
            _ = try await journal.putInPlace(copy, over: file, step: nil, entry: &entry, readAs: read)
            XCTFail("put in place over another app's save")
        } catch {}
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "<x:xmpmeta>the other app's save</x:xmpmeta>")
        // Unchanged since it was read: it goes in.
        let now = try XCTUnwrap(FileStamp(of: file))
        _ = try await journal.putInPlace(copy, over: file, step: nil, entry: &entry, readAs: now)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "<x:xmpmeta>mine</x:xmpmeta>")
    }
}
