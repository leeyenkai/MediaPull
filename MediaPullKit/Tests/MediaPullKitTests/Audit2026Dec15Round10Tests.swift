import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Audit 2026-12-15, round 10: one test per finding closed that the package can reach.
final class Audit2026Dec15Round10Tests: XCTestCase {
    /// I10-1, I12-1 (D-148): a remembered place is sent unless a file the folder holds now, known by its media id, has
    /// that place; a deleted file of an old folder known only by its place stays deleted, and a reordered carousel's
    /// places held by media-id files are not trusted (I8-1).
    func testRememberedPlacesAreSentUnlessAMediaIDFileHoldsThem() {
        let recorded: Set = ["igp:P:1", "igp:P:2", "igp:P:3", "ig:7", "igpost:P:1"]
        let present: Set = ["ig:A", "igpost:P:1", "igp:P:2"]
        XCTAssertEqual(InstagramIdentity.sendable(recorded: recorded, present: present), ["igp:P:2", "igp:P:3", "ig:7"])
        XCTAssertEqual(InstagramIdentity.sendable(recorded: ["igp:R:1"], present: []), ["igp:R:1"])
    }

    /// A10-1, S10-1, S10-4 (D-146): a save measures an item's versions first, so a wide og:image crop never beats the
    /// square picture shown, whichever was found first.
    func testASaveMeasuresBeforeChoosing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15m-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try await StubSave.save(#"{"u":"/crop-1200x630.jpg","k":"meta"},{"u":"/crop-1200x630.jpg","k":"link","g":1},"#
            + #"{"u":"/p-1024x1024.jpg","k":"srcset","d":"1024w","g":1},{"u":"/p-300x300.jpg","k":"img","g":1}"#, in: root)
        let size = try ImageConversion.analyze(XCTUnwrap(saved))
        XCTAssertEqual(size?.width, 1024)
        XCTAssertEqual(size?.height, 1024)
    }

    /// A10-2: Undo of a folder copy keeps the copied files whose originals were put in the Trash since.
    func testUndoOfAFolderCopyKeepsFilesWhoseOriginalsAreGone() async throws {
        guard let volume = ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] else { throw XCTSkip("needs a test disk image") }
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R10-\(UUID().uuidString)", isDirectory: true)
        let trip = root.appendingPathComponent("Trip", isDirectory: true), backup = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["IMG_0001.HEIC", "IMG_0002.HEIC", "IMG_0003.HEIC"] {
            MetadataEditTests.photo(trip.appendingPathComponent(name), type: .heic)
        }
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let copy = await journal.run(FolderOperations.copy([trip], to: backup))
        XCTAssertEqual(copy.failures, [])
        for name in ["IMG_0001.HEIC", "IMG_0002.HEIC"] {
            try FileManager.default.trashItem(at: trip.appendingPathComponent(name), resultingItemURL: nil)
        }
        _ = await journal.undo(copy.id)
        let kept = Set((try? FileManager.default.contentsOfDirectory(atPath: backup.appendingPathComponent("Trip").path)) ?? [])
        XCTAssertEqual(kept, ["IMG_0001.HEIC", "IMG_0002.HEIC"])
    }

    /// F10-1: Undo of a copy keeps it when another file has taken its trashed original's name since (another phone's
    /// IMG_0001): that file is not the original.
    func testUndoOfACopyKeepsItWhenAnotherFileTookTheOriginalsName() async throws {
        guard let volume = ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] else { throw XCTSkip("needs a test disk image") }
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R10b-\(UUID().uuidString)", isDirectory: true)
        let imports = root.appendingPathComponent("Import", isDirectory: true)
        let keep = root.appendingPathComponent("Keep", isDirectory: true)
        try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = imports.appendingPathComponent("IMG_0001.HEIC")
        MetadataEditTests.photo(photo, type: .heic)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let copy = await journal.run(FolderOperations.copy([photo], to: keep))
        try FileManager.default.trashItem(at: photo, resultingItemURL: nil)
        MetadataEditTests.photo(photo, type: .heic, date: "2022:02:02 02:02:02")
        let back = await journal.undo(copy.id)
        XCTAssertFalse(back.skipped.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.appendingPathComponent("IMG_0001.HEIC").path))
    }
}
