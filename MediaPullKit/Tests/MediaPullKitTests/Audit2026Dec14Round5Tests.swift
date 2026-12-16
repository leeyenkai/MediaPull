import Foundation
@testable import MediaPullCore
@testable import MediaPullDevices
@testable import MediaPullEdit
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Audit 2026-12-14, round 5: one test per Major closed that the package can reach.
final class Audit2026Dec14Round5Tests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec14e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// F5-1: a clip imported after its photo was put in the Trash goes to the import folder, not into the Trash beside it.
    func testAClipNeverJoinsAPhotoInTheTrash() async throws {
        let root = try folder()
        let card = root.appendingPathComponent("card/DCIM/100APPLE", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        MetadataEditTests.photo(card.appendingPathComponent("IMG_0001.HEIC"), type: .heic)
        try Data("clip".utf8).write(to: card.appendingPathComponent("IMG_0001.MOV"))
        let identity = DeviceIdentity(name: "Card", serial: "volume:Z", vendorID: 0, productID: 0)
        let source = FolderDeviceSource(root: root.appendingPathComponent("card"), identity: identity)
        var entries: [DeviceEntry] = []
        var pending = [DeviceFolder(storage: "0")]
        while let next = pending.popLast() {
            for entry in try await source.children(of: next) {
                if entry.isFolder { pending.append(DeviceFolder(storage: "0", ref: entry.ref)) } else { entries.append(entry) }
            }
        }
        let index = ImportedIndex(folder: root.appendingPathComponent("records"), device: identity)
        let first = ImportPlan.make(entries, imported: [], existing: [], includeClips: false)
        _ = await DeviceImporter.run(first.items, from: source, into: library, index: index) { _, _, _ in }
        // The photo is put in a Trash (a drive's, here) and the Trash is not emptied yet.
        let trash = root.appendingPathComponent(".Trashes/501", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: library.appendingPathComponent("IMG_0001.HEIC"),
                                         to: trash.appendingPathComponent("IMG_0001.HEIC"))

        let second = ImportPlan.make(entries, imported: await index.all(), offsets: await index.allOffsets(), existing: [],
                                     includeClips: true)
        let clip = await DeviceImporter.run(second.items, from: source, into: library, index: index) { _, _, _ in }
        XCTAssertEqual(clip.failed.count, 0)
        XCTAssertEqual(clip.placed.first?.path, library.appendingPathComponent("IMG_0001.MOV").path, "in the import folder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.appendingPathComponent("IMG_0001.MOV").path))
    }

    /// I-1: a media the person deleted stays out as a highlight item whatever the archive still says of it (D-141): its
    /// entry pruned by an earlier version, or moved to a date folder or an album before it was deleted. I-2: Find Missing
    /// counts one held elsewhere in the library as present as a highlight item too.
    func testADeletedMediaStaysOutAsAHighlightItem() {
        let recorded: Set = ["ig:3412345678901234567", "ig:77", "ig:9_cover"]
        let wild = InstagramIdentity.deletedHighlightKeys(recorded, present: ["ig:77"])
        XCTAssertEqual(wild, ["igh:*:3412345678901234567"])
        // The bridge's tracker skips any highlight item of that media.
        XCTAssertTrue(wild.contains("igh:*:" + (InstagramIdentity.mediaID(ofKey: "igh:17900000000000001:3412345678901234567") ?? "")))
        // Find Missing: a story or an earlier highlight item moved into an album is held elsewhere.
        XCTAssertEqual(InstagramIdentity.deletedHighlightKeys(["ig:5", "ig:6"], present: ["ig:6"]), ["igh:*:5"],
                       "an item still in the account folder lets its highlight copy be found missing")
    }

    /// C5-1: a frame saved at the end of a video whose header claims 2^63 seconds is refused, not a trap; real times
    /// are named as before.
    func testAFrameNameNeverTrapsOnAHeadersLength() {
        XCTAssertNil(FileNaming.frameStem("clip", at: 9.223372036854776e18))
        XCTAssertNil(FileNaming.frameStem("clip", at: .infinity))
        XCTAssertNil(FileNaming.frameStem("clip", at: .nan))
        XCTAssertEqual(FileNaming.frameStem("clip", at: 61.5), "clip_frame_01m01-500s")
        XCTAssertEqual(FileNaming.frameStem("clip", at: 0), "clip_frame_00m00-000s")
        XCTAssertEqual(FileNaming.frameStem("clip", at: 3725.042), "clip_frame_62m05-042s")
    }

    /// X1: a video keeps the offset its QuickTime creation date was written with (an iPhone's "+0900"), so Sort by Date
    /// files it with the photos taken that minute (D-140).
    func testAVideoKeepsItsCreationDatesOffset() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tokyo-creation-date", withExtension: "mov", subdirectory: "Fixtures"))
        let facts = await MediaFactsReader.videoFacts(url)
        XCTAssertEqual(facts.captureOffset, 9 * 3600)
        XCTAssertEqual(facts.captureDate, ISO8601DateFormatter().date(from: "2024-04-30T22:30:00Z"))
    }

    /// X2: a recipe follows its file when a folder it is in is renamed by case alone in the Finder.
    func testARecipeFollowsAFoldersCaseOnlyRename() async throws {
        let root = try folder()
        let trip = root.appendingPathComponent("trip", isDirectory: true)
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        let old = trip.appendingPathComponent("a.jpg")
        MetadataEditTests.photo(old, type: .jpeg)
        let store = RecipeStore(folder: root.appendingPathComponent("recipes", isDirectory: true))
        let values = try old.resourceValues(forKeys: [.creationDateKey])
        var recipe = EditRecipe(source: EditSource(path: old.standardizedFileURL.path, reference: OperationJournal.reference(old.path),
                                                   created: values.creationDate, kind: .image))
        recipe.adjust.exposure = 0.5
        _ = await store.save(recipe)
        let renamed = root.appendingPathComponent("Trip", isDirectory: true)
        try FileManager.default.moveItem(at: trip, to: renamed)
        XCTAssertFalse(RecipeStore.spelledAsOnDisk(old))
        let found = await store.recipe(for: renamed.appendingPathComponent("a.jpg"))
        XCTAssertEqual(found?.adjust.exposure, 0.5, "the edit is still the file's")
    }

    private func ingest(_ batches: [String]) async -> [MediaItem] {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        for items in batches {
            await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                                  frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        }
        return await ingestor.snapshot().items
    }

    /// S-1: a lazy-load address the page then shows in its `<img>` counts as shown, so a 503 on it fails the item instead
    /// of saving the placeholder as done. S-3: until it is measured, the item's size is unknown, not the placeholder's.
    func testALazyAddressThePageShowsIsAShownVersion() async throws {
        let first = await ingest([#"{"u":"/lq/p1-tiny.jpg","k":"img","w":20,"h":13,"g":1},{"u":"/photos/p1.jpg","k":"lazy","g":1}"#])
        let before = try XCTUnwrap(first.first)
        XCTAssertNil(before.displaySize, "not hidden as tiny while the photo behind the placeholder is unmeasured")
        let items = await ingest([#"{"u":"/lq/p1-tiny.jpg","k":"img","w":20,"h":13,"g":1},{"u":"/photos/p1.jpg","k":"lazy","g":1}"#,
                                  #"{"u":"/photos/p1.jpg","k":"network"}"#])
        let photo = try XCTUnwrap(items.first?.variants.first { $0.url.lastPathComponent == "p1.jpg" })
        XCTAssertEqual(photo.origin, .lazy, "its ranking is unchanged")
        XCTAssertFalse(SavePipeline.givesWay(photo), "a lazy-load address never gives way when it fails for a while (D-148)")
    }

    /// S-2 as D-143 has it: an unsized lazy-load address is a guess, tried first; a save passes it over when it is
    /// narrower than a width the srcset lists, so the 400 px fallback is never saved while 1600w is listed.
    func testAnUnsizedLazyFallbackIsTriedFirstAndCheckedAgainstListedWidths() async {
        let items = await ingest([#"{"u":"/a-800.jpg","k":"lazy","d":"800w","g":1},{"u":"/a-1600.jpg","k":"lazy","d":"1600w","g":1},"#
            + #"{"u":"/a-400.jpg","k":"lazy","g":1}"#])
        // D-143: the unsized address is a guess, tried first and passed over at save time when narrower
        // (`testAGuessedVersionNarrowerThanAListedWidthIsPassedOver`); the widths listed follow it in order.
        let order = items.first.map { SavePipeline.attemptOrder($0).map(\.url.lastPathComponent) }
        XCTAssertEqual(order, ["a-400.jpg", "a-1600.jpg", "a-800.jpg"])
    }

    /// X7: a `.xmp` whose original date is blank takes the digitized date with its own offset.
    func testADigitizedDateKeepsItsOwnOffset() {
        let taken = TakenDate(original: "0000:00:00 00:00:00", originalOffset: nil, digitized: "2024:05:01 07:30:00",
                              digitizedOffset: "+09:00")
        let facts = MediaFacts().applying(MetadataValues(fields: [.taken], taken: taken))
        XCTAssertEqual(facts.captureOffset, 9 * 3600)
        XCTAssertEqual(facts.captureDate, ISO8601DateFormatter().date(from: "2024-04-30T22:30:00Z"))
    }

    /// E1: a trim in the Preview pane keeps a movie header's capture date, so Replace never gives the video today's date.
    func testATrimKeepsTheMovieHeadersDate() async throws {
        let source = try XCTUnwrap(Bundle.module.url(forResource: "movie-header-date", withExtension: "mp4", subdirectory: "Fixtures"))
        let output = try folder().appendingPathComponent("trimmed.mp4")
        try await VideoTools.trim(source, from: 0.2, to: 0.8, output: output)
        let facts = await MediaFactsReader.videoFacts(output)
        XCTAssertEqual(facts.captureDate, ISO8601DateFormatter().date(from: "2024-05-01T22:30:00Z"))
    }

    /// E2: after Flip, Rotate Right still turns the picture as shown to the right.
    func testATurnAfterAFlipGoesTheWayItSays() {
        var geometry = EditGeometry()
        geometry.flip()
        geometry.turn(by: 1)
        XCTAssertEqual(geometry.quarterTurns, 3, "drawn turned left and then mirrored, which shows the mirror turned right")
        geometry.flip()
        geometry.turn(by: 1)
        XCTAssertEqual(geometry.quarterTurns, 0)
    }
}
