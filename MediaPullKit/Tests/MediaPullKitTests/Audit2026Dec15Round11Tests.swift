import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Audit 2026-12-15, round 11: one test per finding closed that the package can reach.
final class Audit2026Dec15Round11Tests: XCTestCase {
    /// I11-2 as D-148 has it, I12-2: a file saved before 1.8 (metadata with no media id) keeps its place; an id its name
    /// gives is added but never replaces it, as a custom name template can put another id there.
    func testAnOldFileKeepsItsPlaceWhateverItsName() throws {
        let code = try XCTUnwrap(InstagramIDs.shortcode(fromID: "3008811223344556677"))
        let old: [String: Any] = ["category": "instagram", "subcategory": "posts", "post_id": "P", "num": 1]
        let named = InstagramIdentity.fileIdentities(fileName: "2024-01-01_100000_\(code)_01.jpg", metadata: old)
        XCTAssertEqual(named, ["ig:3008811223344556677", "igp:P:1"])
        XCTAssertEqual(InstagramIdentity.fileIdentities(fileName: "Beach.jpg", metadata: old), ["igp:P:1"], "renamed: its place")
    }

    /// I11-1, I12-1: a deleted place-only file of a carousel stays deleted after another of its items was saved with a
    /// media id, and after its last place-only file is deleted too.
    func testDeletedPlaceOnlyFilesStayDeleted() {
        let recorded: Set = ["igp:P:1", "igp:P:2", "ig:m3"]
        XCTAssertEqual(InstagramIdentity.sendable(recorded: recorded, present: ["igp:P:2", "ig:m3", "igpost:P:3"]),
                       ["igp:P:1", "igp:P:2", "ig:m3"])
        XCTAssertEqual(InstagramIdentity.sendable(recorded: recorded, present: ["ig:m3", "igpost:P:3"]), ["igp:P:1", "igp:P:2", "ig:m3"])
    }

    /// B11-1: a save measures the versions that rank first, not the first found, so a tall picture's widest listed version
    /// is saved even with eight widths listed smallest first.
    func testASaveMeasuresTheVersionsThatRankFirst() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15n-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let listed = [320, 480, 640, 768, 1024, 1280, 1600, 2048].map { width in
            #"{"u":"/t-\#(width)x\#(width * 3).jpg","k":"srcset","d":"\#(width)w","g":1}"#
        }
        let saved = try await StubSave.save(listed.joined(separator: ","), in: root)
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(saved))?.width, 2048)
    }

    /// A11-1, A11-2: a shown version whose check is refused for a while, or whose connection drops, may be the largest:
    /// the item waits for a retry, never saving the smaller one as done.
    func testAnItemWaitsWhenItsShownVersionCannotBeChecked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15o-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for larger in ["busy-1600", "drop-1600"] {
            let saved = try await StubSave.save(#"{"u":"/p-800.jpg","k":"srcset","d":"1x","g":1},"#
                + #"{"u":"/\#(larger).jpg","k":"srcset","d":"2x","g":1}"#, in: root.appendingPathComponent(larger))
            XCTAssertNil(saved, larger)
        }
    }

    /// A11-3: Undo of a folder copy keeps a copied file whose original is another file now (replaced under its name).
    func testUndoOfAFolderCopyKeepsAFileWhoseOriginalWasReplaced() async throws {
        guard let volume = ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] else { throw XCTSkip("needs a test disk image") }
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R11-\(UUID().uuidString)", isDirectory: true)
        let trip = root.appendingPathComponent("Trip", isDirectory: true), backup = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        MetadataEditTests.photo(trip.appendingPathComponent("IMG_0001.JPG"), type: .jpeg)
        MetadataEditTests.photo(trip.appendingPathComponent("IMG_0002.JPG"), type: .jpeg)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let copy = await journal.run(FolderOperations.copy([trip], to: backup))
        XCTAssertEqual(copy.failures, [])
        try FileManager.default.trashItem(at: trip.appendingPathComponent("IMG_0001.JPG"), resultingItemURL: nil)
        MetadataEditTests.photo(trip.appendingPathComponent("IMG_0001.JPG"), type: .jpeg, date: "2022:02:02 02:02:02")
        _ = await journal.undo(copy.id)
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: backup.appendingPathComponent("Trip").path)) ?? []
        XCTAssertEqual(kept, ["IMG_0001.JPG"])
    }

    /// S11-2 (D-147): a link measured as the largest that fails for a while fails the item; it never gives way to the
    /// smaller srcset width as done.
    func testAMeasuredLinkThatFailsForAWhileFailsTheItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15p-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try await StubSave.save(#"{"u":"/cut-3000.jpg","k":"link","g":1},{"u":"/p-1600.jpg","k":"srcset","d":"1600w","g":1}"#,
                                            in: root)
        XCTAssertNil(saved)
        XCTAssertTrue(SavePipeline.givesWay(MediaVariant(id: "d", url: URL(string: "https://e.com/a.jpg")!, format: .jpeg,
                                                          origin: .cdnRewrite)))
        XCTAssertFalse(SavePipeline.givesWay(MediaVariant(id: "l", url: URL(string: "https://e.com/b.jpg")!, format: .jpeg,
                                                           origin: .lazy)), "a lazy-load address is the element's own picture")
    }

    /// F11-2: a folder copied within an exFAT drive, holding files with extended attributes (`._` files), is copied.
    func testAFolderCopyOnAnExFATDrive() async throws {
        guard let volume = ProcessInfo.processInfo.environment["MEDIAPULL_EXFAT"] else { throw XCTSkip("needs an exFAT disk image") }
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R11F-\(UUID().uuidString)", isDirectory: true)
        let trip = root.appendingPathComponent("Trip", isDirectory: true), backup = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = trip.appendingPathComponent("DSC_0001.JPG")
        MetadataEditTests.photo(photo, type: .jpeg)
        _ = photo.withUnsafeFileSystemRepresentation { path in
            setxattr(path, "com.example.note", "x", 1, 0, 0)
        }
        let journal = OperationJournal(folder: root.appendingPathComponent("journal"))
        let copy = await journal.run(FolderOperations.copy([trip], to: backup))
        XCTAssertEqual(copy.failures, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent("Trip/DSC_0001.JPG").path))
    }
}
