import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Audit 2026-12-15, round 9: one test per finding closed that the package can reach.
final class Audit2026Dec15Round9Tests: XCTestCase {
    /// E9-1: a HEIC with an ISO gain map cannot be turned losslessly, so the editor says its HDR is not kept; one with an
    /// Apple gain map can.
    func testOnlyAnISOGainMapHEICLosesItsHDRWhenTurned() throws {
        let iso = try XCTUnwrap(Bundle.module.url(forResource: "iso-gain-map", withExtension: "heic", subdirectory: "Fixtures"))
        let apple = try XCTUnwrap(Bundle.module.url(forResource: "apple-gain-map", withExtension: "heic", subdirectory: "Fixtures"))
        XCTAssertTrue(ImageEditing.hasGainMap(iso))
        XCTAssertFalse(ImageEditing.turnKeepsGainMap(iso))
        XCTAssertTrue(ImageEditing.hasGainMap(apple))
        XCTAssertTrue(ImageEditing.turnKeepsGainMap(apple))
    }

    /// B9-1: a WebM a probe cannot measure never outranks the MP4 playing: at the same size the normal format is saved,
    /// as it is, not re-encoded.
    func testAnUnmeasuredWebMNeverBeatsTheMP4Playing() async {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":[{"u":"/clip.mp4","k":"video","w":1920,"h":1080,"g":1},"#
            + #"{"u":"/clip-360.webm","k":"video","g":1}]}"#,
            frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let item = await ingestor.snapshot().items.first
        XCTAssertEqual(item?.best?.url.lastPathComponent, "clip.mp4")
        XCTAssertEqual(item?.displaySize, PixelSize(width: 1920, height: 1080))
    }

    /// A9-2: while a narrow guess is held, another guess that is gone or narrower never ends the search: the listed
    /// 3000w is fetched and saved.
    func testHeldGuessesWaitForTheListedVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15k-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = try await StubSave.save(#"{"u":"/a-400.jpg","k":"lazy","g":1},{"u":"/gone-x.jpg","k":"link","g":1},"#
            + #"{"u":"/c-3000.jpg","k":"srcset","d":"3000w","g":1}"#, in: root.appendingPathComponent("one"))
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(gone))?.width, 3000)
        let two = try await StubSave.save(#"{"u":"/a-1600.jpg","k":"link","g":1},{"u":"/b-400.jpg","k":"lazy","g":1},"#
            + #"{"u":"/c-3000.jpg","k":"srcset","d":"3000w","g":1}"#, in: root.appendingPathComponent("two"))
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(two))?.width, 3000)
    }

    /// S9-1: an og:image naming the original is a guess until measured, so a blog post saves the original, not the
    /// 600 px rendition shown.
    func testAnOGImageOriginalIsSavedOverTheRenditionShown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15l-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try await StubSave.save(#"{"u":"/prod-2000.jpg","k":"meta"},{"u":"/prod-2000.jpg","k":"link","g":1},"#
            + #"{"u":"/prod-600.jpg","k":"img","w":600,"h":8,"g":1}"#, in: root)
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(saved))?.width, 2000)
        let meta = MediaVariant(id: "m", url: URL(string: "https://example.com/p.jpg")!, format: .jpeg, origin: .meta)
        XCTAssertTrue(meta.sizeIsGuessed)
        let video = MediaVariant(id: "v", url: URL(string: "https://example.com/v.mp4")!, format: .mp4, origin: .network)
        XCTAssertFalse(video.sizeIsGuessed, "a fetched video is never a guess")
    }

    private func volumeFolder() throws -> URL {
        guard let volume = ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] else { throw XCTSkip("needs a test disk image") }
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R9-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("F"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// F9-1: Redo of a Replace whose edit was put in the Trash before the Undo never sends the original after it.
    func testRedoOfAReplaceWithNoEditLeavesTheOriginal() async throws {
        let root = try volumeFolder(), d = root.appendingPathComponent("F")
        let original = d.appendingPathComponent("Trip.HEIC")
        MetadataEditTests.photo(original, type: .heic)
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let entry = try await journal.replace(original, identity: nil, with: edit, named: original, metadata: nil, title: "Edit")
        try FileManager.default.trashItem(at: original, resultingItemURL: nil)
        _ = await journal.undo(entry.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), "the original is back")
        let redo = await journal.redo(entry.id)
        XCTAssertFalse(redo.skipped.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), "and stays")
    }

    /// F9-3: Undo of a copy keeps the copy when its original was put in the Trash since: it may be the last one.
    func testUndoOfACopyKeepsTheLastCopy() async throws {
        let root = try volumeFolder(), a = root.appendingPathComponent("F"), b = root.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let photo = a.appendingPathComponent("Party.HEIC")
        MetadataEditTests.photo(photo, type: .heic)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let copy = await journal.run(FolderOperations.copy([photo], to: b))
        XCTAssertEqual(copy.failures, [])
        try FileManager.default.trashItem(at: photo, resultingItemURL: nil)
        let back = await journal.undo(copy.id)
        XCTAssertFalse(back.skipped.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathComponent("Party.HEIC").path))
    }

    /// F9-2: Undo of a Live Photo's Replace never makes the original the lead of a clip that arrived since; a clip of the
    /// shot that is still the same file passes.
    func testUndoOfALivePhotoReplaceNeverAdoptsAnotherClip() async throws {
        let root = try volumeFolder(), d = root.appendingPathComponent("F")
        let original = d.appendingPathComponent("IMG_0001.HEIC")
        MetadataEditTests.photo(original, type: .heic)
        try Data("own clip".utf8).write(to: d.appendingPathComponent("IMG_0001.MOV"))
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let entry = try await journal.replace(original, identity: nil, with: edit, named: original, metadata: nil, title: "Edit")
        // The edited Live Photo is sorted away with its clip; another clip of that name arrives.
        let away = root.appendingPathComponent("Away", isDirectory: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        for name in ["IMG_0001.HEIC", "IMG_0001.MOV"] {
            try FileManager.default.moveItem(at: d.appendingPathComponent(name), to: away.appendingPathComponent(name))
        }
        try Data("another video".utf8).write(to: d.appendingPathComponent("IMG_0001.MOV"))
        let back = await journal.undo(entry.id)
        XCTAssertFalse(back.skipped.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path), "the original is not put beside another clip")

        // The ordinary case still works: a Live Photo's Replace undone at once puts the original back with its own clip.
        let second = d.appendingPathComponent("IMG_0002.HEIC")
        MetadataEditTests.photo(second, type: .heic)
        try Data("own clip 2".utf8).write(to: d.appendingPathComponent("IMG_0002.MOV"))
        let edit2 = root.appendingPathComponent("edit2.heic")
        MetadataEditTests.photo(edit2, type: .heic, date: "2021:01:01 00:00:00")
        let bytes = try Data(contentsOf: second)
        let entry2 = try await journal.replace(second, identity: nil, with: edit2, named: second, metadata: nil, title: "Edit")
        let undone = await journal.undo(entry2.id)
        XCTAssertEqual(try? Data(contentsOf: second), bytes, "\(undone.skipped)")
    }
}
