import CoreGraphics
import Foundation
import ImageIO
@testable import MediaPullAnalysis
@testable import MediaPullCore
@testable import MediaPullLibrary
import MediaPullMedia
import UniformTypeIdentifiers
import XCTest

/// Fixes from the fifteenth audit (docs/audits/2026-12-16-15.md, D-151).
final class Audit2026Dec16Round15Tests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dec16d-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// E15-1, E17-1: a picture accurate mode cannot read (a 1 × 1 spacer) leaves it on while the probe picture still
    /// reads; only a failing probe turns it off and remembers the system build.
    func testAPictureAccurateTextCannotReadLeavesItOnWhileTheProbePasses() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("spacer.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let key = "AccurateTextFailedOn", before = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let probes = Counter()
        for passes in [true, false] {
            UserDefaults.standard.removeObject(forKey: key)
            let analyzer = Analyzer(modelsFolder: nil, accurateText: false)
            analyzer.ocrState.mayProbe = true
            analyzer.ocrState.accurateWorks = true
            analyzer.ocrState.probe = { probes.add(); return passes }
            _ = await analyzer.analyse(url, sha256: "spacer-\(passes)", recogniseFaces: false)
            try XCTSkipIf(probes.value == 0, "accurate mode read the spacer on this system: nothing to test")
            XCTAssertEqual(analyzer.ocrState.accurateWorks, passes)
            XCTAssertEqual(Analyzer.accurateTextFailedOnThisSystem, !passes)
        }
    }

    /// B15-1: a file renamed by case only is gone under its old spelling, so its analysis follows the new one.
    func testACaseOnlyRenameLeavesNoStaleAnalysis() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("Beach.JPG"), new = dir.appendingPathComponent("beach.jpg")
        try Data("x".utf8).write(to: old)
        try FileManager.default.moveItem(at: old, to: new)
        let caseBlind = FileManager.default.fileExists(atPath: old.path)
        XCTAssertFalse(Volumes.existsAsSpelled(old.path))
        XCTAssertTrue(Volumes.existsAsSpelled(new.path))
        XCTAssertTrue(Volumes.analysisIsGone(old.path, reachable: [dir.path], unreachable: [], holding: [], keep: [], seen: [:],
                                             mountedUUID: { _ in nil }), "case-blind volume: \(caseBlind)")
        XCTAssertFalse(Volumes.analysisIsGone(new.path, reachable: [dir.path], unreachable: [], holding: [], keep: [], seen: [:],
                                              mountedUUID: { _ in nil }))
    }

    /// A15-1: a photo's `.xmp` goes back with it on Undo, though an MP4 of the same stem stays: a video owns no edit file
    /// while a photo of its stem is there.
    func testUndoTakesAPhotosXMPBackPastAnMP4OfItsName() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A", isDirectory: true), b = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        for name in ["clip.mp4", "photo.png", "photo.xmp"] {
            try Data(name.utf8).write(to: a.appendingPathComponent(name))
        }
        try Data("other".utf8).write(to: b.appendingPathComponent("photo.mp4"))
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let rename = await journal.run(FolderOperations.batchRename(
            [a.appendingPathComponent("clip.mp4"), a.appendingPathComponent("photo.png")], pattern: "Trip"))
        XCTAssertEqual(rename.failures, [])
        _ = await journal.undo(rename.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: a.path)), ["clip.mp4", "photo.png", "photo.xmp"])
        let move = await journal.run(FolderOperations.move([a.appendingPathComponent("photo.png")], to: b))
        XCTAssertEqual(move.failures, [])
        _ = await journal.undo(move.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: a.path)), ["clip.mp4", "photo.png", "photo.xmp"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: b.path), ["photo.mp4"])
    }

    /// A15-3: a version whose check was refused for a while and whose file then proves gone no longer holds its item.
    func testAVersionGoneAfterABusyCheckHoldsNothing() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try await StubSave.save(#"{"u":"/lost-3000.jpg","k":"link","g":1},{"u":"/p-800.jpg","k":"img","g":1}"#, in: root)
        XCTAssertNotNil(saved)
    }

    /// S15-1: a blur-up placeholder with the photo's widths in `data-srcset` does not lend the item its size, so the item
    /// is not hidden as tiny before the photo is measured.
    func testABlurUpPlaceholderDoesNotHideThePhoto() async throws {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        let items = #"{"u":"/lqip-40.jpg","k":"img","w":40,"h":26,"g":1},{"u":"/a-800.jpg","k":"lazy","d":"800w","g":1},"#
            + #"{"u":"/a-1600.jpg","k":"lazy","d":"1600w","g":1}"#
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let found = await ingestor.snapshot().items
        let item = try XCTUnwrap(found.first)
        XCTAssertEqual(item.best?.url.lastPathComponent, "a-1600.jpg")
        XCTAssertNil(item.displaySize)
        XCTAssertTrue(MediaFilter().matches(item, context: FilterContext(currentPage: nil, stateOf: { _ in .notSaved })),
                      "shown by the default filter")
    }

    /// F15-1: a batch rename of videos never plans two files to one name.
    func testABatchRenameOfVideosNeverPlansTwoToOneName() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["Trip.mp4", "clipA.mp4", "Trip 2.mp4"] {
            try Data(name.utf8).write(to: dir.appendingPathComponent(name))
        }
        let plan = FolderOperations.batchRename(["clipA.mp4", "Trip 2.mp4"].map { dir.appendingPathComponent($0) }, pattern: "Trip")
        var names = ["Trip.mp4", "clipA.mp4", "Trip 2.mp4"]
        for move in plan.moves {
            names.removeAll { $0 == move.source.lastPathComponent }
            names.append(move.destination.lastPathComponent)
        }
        XCTAssertEqual(Set(names.map { $0.lowercased() }).count, 3, "\(names)")
        let other = FolderOperations.batchRename(["IMG_0001.mp4", "Trip.mp4"].map { dir.appendingPathComponent($0) }, pattern: "trip")
        XCTAssertEqual(Set(other.moves.map { $0.destination.lastPathComponent.lowercased() }).count, other.moves.count)
    }

    /// F15-2: Undo of a batch rename that swapped names puts back a photo MediaPull rated since, not leaving it hidden
    /// under a temporary name.
    func testUndoOfASwapRenameAfterARatingHidesNothing() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        MetadataEditTests.photo(dir.appendingPathComponent("1.jpg"), type: .jpeg)
        MetadataEditTests.photo(dir.appendingPathComponent("2.jpg"), type: .jpeg, date: "2021:01:01 00:00:00")
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let rename = await journal.run(FolderOperations.batchRename(["2.jpg", "1.jpg"].map { dir.appendingPathComponent($0) },
                                                                     pattern: "{n}"))
        XCTAssertEqual(rename.failures, [])
        let rating = await journal.editMetadata([dir.appendingPathComponent("1.jpg")], .rating(3), title: "Rate")
        XCTAssertEqual(rating.changed, 1, "\(rating.skipped)")
        _ = await journal.undo(try XCTUnwrap(rating.entry?.id))
        let back = await journal.undo(rename.id)
        XCTAssertEqual(back.skipped, [])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)), ["1.jpg", "2.jpg"])
    }

    /// F15-3: Undo of a Replace of a Live Photo's still puts the original back though a video of the same stem is there.
    func testUndoOfAReplaceBesideAVideoOfTheSameStem() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] == nil, "trashes: needs a test disk image")
        let volume = try XCTUnwrap(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"])
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R15-\(UUID().uuidString)", isDirectory: true)
        let d = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = d.appendingPathComponent("2026-12-16.HEIC")
        MetadataEditTests.photo(original, type: .heic)
        let originalBytes = try Data(contentsOf: original)
        try Data("clip".utf8).write(to: d.appendingPathComponent("2026-12-16.MOV"))
        try Data("video".utf8).write(to: d.appendingPathComponent("2026-12-16.mp4"))
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let entry = try await journal.replace(original, identity: nil, with: edit, named: original, metadata: nil, title: "Edit")
        let report = await journal.undo(entry.id)
        XCTAssertEqual(try? Data(contentsOf: original), originalBytes, "the original is back: \(report.skipped)")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.path)),
                       ["2026-12-16.HEIC", "2026-12-16.MOV", "2026-12-16.mp4"])
    }

    /// B16-1: a folder renamed by case only is gone under its old spelling too.
    func testAFolderRenamedByCaseLeavesNoStaleAnalysis() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("trip", isDirectory: true), new = dir.appendingPathComponent("Trip", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: old.appendingPathComponent("a.jpg"))
        try FileManager.default.moveItem(at: old, to: new)
        let oldFile = old.appendingPathComponent("a.jpg").path, newFile = new.appendingPathComponent("a.jpg").path
        XCTAssertTrue(Volumes.analysisIsGone(oldFile, reachable: [dir.path], unreachable: [], holding: [], keep: [], seen: [:],
                                             mountedUUID: { _ in nil }))
        XCTAssertFalse(Volumes.analysisIsGone(newFile, reachable: [dir.path], unreachable: [], holding: [], keep: [], seen: [:],
                                              mountedUUID: { _ in nil }))
        XCTAssertTrue(Volumes.existsAsSpelled(oldFile), "without a root only the file's own name is checked")
    }

    /// S16-3: a version whose check was busy and whose file is then refused (403) still holds its item; only 404 or 410
    /// says it is gone.
    func testARefusalAfterABusyCheckStillHoldsTheItem() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try await StubSave.save(#"{"u":"/deny-3000.jpg","k":"link","g":1},{"u":"/p-800.jpg","k":"img","g":1}"#, in: root)
        XCTAssertNil(saved)
    }

    /// S16-5: an unmeasured video source shows the size of the source playing.
    func testAnUnmeasuredVideoSourceShowsThePlayingSize() async throws {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        let items = #"{"u":"/clip-hd.mp4","k":"video","w":1280,"h":720,"g":1},{"u":"/clip.webm","k":"video","g":1}"#
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let found = await ingestor.snapshot().items
        let item = try XCTUnwrap(found.first)
        XCTAssertEqual(item.displaySize, PixelSize(width: 1280, height: 720), "best: \(item.best?.url.lastPathComponent ?? "")")
    }

    /// A16-1: a unit's lead does not change when only a stem's case does, so a swap rename's second pass moves the
    /// whole unit.
    func testAUnitsLeadIgnoresTheCaseOfItsStem() {
        let mixed = MediaUnits.units(in: ["IMG_1.heic", "img_1.JPG", "img_1.MOV"]).first
        let same = MediaUnits.units(in: [".mediapull-rename-x-0.heic", ".mediapull-rename-x-0.JPG", ".mediapull-rename-x-0.MOV"]).first
        XCTAssertEqual(mixed.map { ($0.lead as NSString).pathExtension }, "heic")
        XCTAssertEqual(same.map { ($0.lead as NSString).pathExtension }, "heic")
    }

    /// A16-2: a video of a photo's stem does not stop a rating going to the photo's `.xmp`: a video reads none.
    func testAVideoOfThePhotosNameDoesNotShareItsXMP() {
        let raw = URL(fileURLWithPath: "/x/P.CR3")
        XCTAssertNil(OperationJournal.sharesXMP(raw, names: ["P.CR3", "P.MP4", "P.m4a"]))
        // A RAW owns its `.xmp` beside an export of its name (A18-4); two photos of a name share one.
        XCTAssertNil(OperationJournal.sharesXMP(raw, names: ["P.CR3", "P.png"]))
        XCTAssertEqual(OperationJournal.sharesXMP(URL(fileURLWithPath: "/x/P.jpg"), names: ["P.jpg", "P.png", "P.MP4"]), "P.png")
    }

    /// F16-1: Undo of a Replace puts the original back though an export of its name was beside it all along; a photo of
    /// its name that arrives later still keeps the edit in place.
    func testUndoOfAReplaceBesideAnExportOfItsName() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] == nil, "trashes: needs a test disk image")
        let volume = try XCTUnwrap(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"])
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R16-\(UUID().uuidString)", isDirectory: true)
        let d = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = d.appendingPathComponent("IMG_0001.HEIC")
        MetadataEditTests.photo(original, type: .heic)
        let originalBytes = try Data(contentsOf: original)
        MetadataEditTests.photo(d.appendingPathComponent("IMG_0001.jpg"), type: .jpeg)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        func edited() -> URL {
            let edit = root.appendingPathComponent("edit-\(UUID().uuidString).heic")
            MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
            return edit
        }
        let entry = try await journal.replace(original, identity: nil, with: edited(), named: original, metadata: nil, title: "Edit")
        let report = await journal.undo(entry.id)
        XCTAssertEqual(try? Data(contentsOf: original), originalBytes, "the original is back: \(report.skipped)")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.path)), ["IMG_0001.HEIC", "IMG_0001.jpg"])
        let second = try await journal.replace(original, identity: nil, with: edited(), named: original, metadata: nil, title: "Edit")
        MetadataEditTests.photo(d.appendingPathComponent("IMG_0001.png"), type: .png)
        let refused = await journal.undo(second.id)
        XCTAssertNotEqual(refused.skipped, [], "a photo that arrived since keeps the edit in place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), "never both in the Trash")
    }

    /// S16-2 (rest): a measured spacer beside a listed picture of unknown size (a `<source>` the browser does not choose)
    /// does not hide the photo as tiny: the unknown version ranks first and the item shows no size until it is measured.
    func testAMeasuredSpacerDoesNotHideAListedPictureOfUnknownSize() async throws {
        for items in [#"{"u":"/c1.jpg","k":"picture","g":1},{"u":"/sp1.gif","k":"img","w":1,"h":1,"g":1}"#,
                      #"{"u":"/sp2.gif","k":"img","w":1,"h":1,"g":1},{"u":"/c2.jpg","k":"srcset","d":"2x","g":1}"#]
        {
            let ingestor = ExtractionIngestor(interval: .milliseconds(1))
            let page = URL(string: "https://example.com/post/")!
            await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                                  frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
            let found = await ingestor.snapshot().items
            let item = try XCTUnwrap(found.first)
            XCTAssertEqual(item.best?.url.pathExtension, "jpg", items)
            XCTAssertNil(item.displaySize, items)
            XCTAssertTrue(MediaFilter().matches(item, context: FilterContext(currentPage: nil, stateOf: { _ in .notSaved })), items)
        }
    }

    /// S16-2 (rest): a version of unknown size whose check failed for a while is fetched first now, and saved only if it
    /// is not narrower than a measured one: the wider is saved, not the item failed or the narrower kept.
    func testAnUnknownVersionThatDownloadsNarrowerGivesWayToTheMeasuredOne() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let narrow = try await StubSave.save(#"{"u":"/slow-300.jpg","k":"picture","g":1},{"u":"/p-800.jpg","k":"img","w":800,"h":8,"g":1}"#,
                                             in: root.appendingPathComponent("a"))
        XCTAssertEqual(narrow.flatMap { ImageConversion.analyze($0)?.width }, 800)
        let wide = try await StubSave.save(#"{"u":"/slow-1600.jpg","k":"picture","g":1},{"u":"/p-800.jpg","k":"img","w":800,"h":8,"g":1}"#,
                                           in: root.appendingPathComponent("b"))
        XCTAssertEqual(wide.flatMap { ImageConversion.analyze($0)?.width }, 1600)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}
