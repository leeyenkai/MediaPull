import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullNet
import XCTest

/// Audit 2026-12-15, round 8: one test per Major closed that the package can reach.
final class Audit2026Dec15Round8Tests: XCTestCase {
    func save(_ candidates: String) async throws -> URL? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15i-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try await StubSave.save(candidates, in: root)
    }

    /// A8-1: a srcset that lists widths beyond the original (a resizing service's breakpoints) never makes a save pass
    /// the original over for the service's copy of the same size.
    func testAnOriginalIsKeptOverAListedCopyOfTheSameSize() async throws {
        let saved = try await save(#"{"u":"/w1080-1080.jpg","k":"srcset","d":"1080w","g":1},"#
            + #"{"u":"/flatw3840-1600.jpg","k":"srcset","d":"3840w","g":1},{"u":"/orig-1600.jpg","k":"lazy","g":1}"#)
        let url = try XCTUnwrap(saved)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("orig"), url.lastPathComponent)
    }

    /// A8-1: when the listed versions are gone, the guess downloaded first is saved, not lost.
    func testAGuessIsSavedWhenTheListedVersionsAreGone() async throws {
        let saved = try await save(#"{"u":"/gone-a-3840.jpg","k":"srcset","d":"3840w","g":1},"#
            + #"{"u":"/gone-b-1920.jpg","k":"srcset","d":"1920w","g":1},{"u":"/orig-1600.jpg","k":"lazy","g":1}"#)
        let url = try XCTUnwrap(saved)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("orig"), url.lastPathComponent)
    }

    /// A8-4: a placeholder's vector size is not a resolution: the photo is saved, not the placeholder.
    func testAVectorPlaceholderNeverOutweighsThePhoto() async throws {
        let saved = try await save(#"{"u":"/ph-1200.svg","k":"img","w":1200,"h":800,"g":1},"#
            + #"{"u":"/photo-800.jpg","k":"lazy","g":1}"#)
        let url = try XCTUnwrap(saved)
        XCTAssertEqual(url.pathExtension.lowercased(), "jpg", url.lastPathComponent)
    }

    /// B8-1: a lightbox link to a smaller file than the 2x picture an x-descriptor srcset lists (its size unknown until
    /// probed) never wins: the larger download is saved.
    func testAGuessNeverBeatsAnXDescriptorPictureOfUnknownSize() async throws {
        let saved = try await save(#"{"u":"/p-1600.jpg","k":"img","g":1},{"u":"/p-1600.jpg","k":"srcset","d":"1x","g":1},"#
            + #"{"u":"/p-3200.jpg","k":"srcset","d":"2x","g":1},{"u":"/p-800.jpg","k":"link","g":1}"#)
        let url = try XCTUnwrap(saved)
        XCTAssertEqual(ImageConversion.analyze(url)?.width, 3200)
    }

    /// E8-2: a day that starts at 01:00 (summer time starting at midnight) does not empty every later day of the
    /// Timeline's Days scale.
    func testTimelineDaysAcrossAMidnightSummerTimeStart() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 9, day: 1, hour: 12)))
        let dated = (0 ..< 20).compactMap { day in calendar.date(byAdding: .day, value: day, to: first).map { (id: "\(day)", date: $0) } }
        let buckets = Timeline.buckets(dated, scale: .day, calendar: calendar)
        XCTAssertEqual(buckets.reduce(0) { $0 + $1.ids.count }, 20)
    }

    /// F8-2: Trash Extra Copies keeps the copy that leads a Live Photo, so its only clip never goes to the Trash with it.
    func testExtraCopiesKeepTheLivePhotoOverALoneStill() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15j-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lone = root.appendingPathComponent("IMG_0001.HEIC"), live = root.appendingPathComponent("IMG_0001 2.HEIC")
        MetadataEditTests.photo(lone, type: .heic)
        try FileManager.default.copyItem(at: lone, to: live)
        try Data("clip".utf8).write(to: root.appendingPathComponent("IMG_0001 2.MOV"))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for url in [lone, live] { try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: url.path) }
        let plan = ExtraCopies.plan([[lone, live]])
        XCTAssertEqual(plan.trash.map(\.lastPathComponent), ["IMG_0001.HEIC"])
    }

    /// F8-3: Undo of a same-name Replace of a lone photo never puts the original beside another file that took its stem
    /// since (a video renamed to it): it stays in the Trash and Undo says so.
    func testUndoOfAReplaceOfALonePhotoNeverMakesAFalseUnit() async throws {
        guard let volume = ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] else { throw XCTSkip("needs a test disk image") }
        let root = URL(fileURLWithPath: volume).appendingPathComponent("F8-\(UUID().uuidString)", isDirectory: true)
        let d = root.appendingPathComponent("F", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = d.appendingPathComponent("Trip.HEIC")
        MetadataEditTests.photo(original, type: .heic)
        try Data("video".utf8).write(to: d.appendingPathComponent("IMG_5000.MOV"))
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let entry = try await journal.replace(original, identity: nil, with: edit, named: original, metadata: nil, title: "Edit")
        XCTAssertEqual(entry.shotMembers, [])
        try FileManager.default.moveItem(at: original, to: d.appendingPathComponent("Trip edited.HEIC"))
        try FileManager.default.moveItem(at: d.appendingPathComponent("IMG_5000.MOV"), to: d.appendingPathComponent("Trip.MOV"))
        let report = await journal.undo(entry.id)
        XCTAssertFalse(report.skipped.isEmpty)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.path)), ["Trip edited.HEIC", "Trip.MOV"])
    }

    /// S8-1 as D-145 has it: a quality list's other source, not measured (its probe answered 503), counts as the size
    /// playing, so the source listed first is tried first and a 503 on it fails the item.
    func testAnUnmeasuredVideoSourceRanksAboveTheSmallerOnePlaying() async {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":[{"u":"/v720.mp4","k":"video","g":1},"#
            + #"{"u":"/v360.mp4","k":"video","w":640,"h":360,"g":1}]}"#,
            frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let items = await ingestor.snapshot().items
        XCTAssertEqual(items.first.map { SavePipeline.attemptOrder($0).map(\.url.lastPathComponent) }, ["v720.mp4", "v360.mp4"])
    }

    /// S8-4 as D-147 has it: a listed picture that cannot be checked for a while may be the largest, so the item waits for
    /// a retry rather than saving a guess in its place.
    func testAnItemWaitsWhenAListedVersionIsBusy() async throws {
        let saved = try await save(#"{"u":"/p-400.jpg","k":"img","g":1},{"u":"/p-400.jpg","k":"srcset","d":"1x","g":1},"#
            + #"{"u":"/busy-800.jpg","k":"srcset","d":"2x","g":1},{"u":"/orig-3000.jpg","k":"link","g":1}"#)
        XCTAssertNil(saved, "nothing saved as done; Retry Failed fetches it later")
    }
}

enum StubSave {
    /// Ingests `candidates` as one page's and saves the item through a stub server (`WidthProtocol`) into `root`.
    static func save(_ candidates: String, in root: URL) async throws -> URL? {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + candidates + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let items = await ingestor.snapshot().items
        let item = try XCTUnwrap(items.first)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WidthProtocol.self]
        let pipeline = SavePipeline(gate: NetworkGate(configuration: config), converter: MediaConverter(ffmpeg: nil),
                                    index: FingerprintIndex(storeURL: nil), workDirectory: root.appendingPathComponent(".work"),
                                    engine: nil)
        let target = SaveTarget(folder: root, layout: .plain, autoSubfolders: false)
        let outcomes = await pipeline.save([item], target: target, settings: SaveSettings(), context: SaveContext()) { _ in }
        return outcomes[item.id]?.url
    }
}
