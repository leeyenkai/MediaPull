import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
import XCTest

/// Fixes from the seventeenth audit (docs/audits/2026-12-16-17.md, D-154).
final class Audit2026Dec16Round17Tests: XCTestCase {
    private func volumeFolder() throws -> URL {
        try XCTSkipIf(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] == nil, "needs a test disk image")
        let volume = try XCTUnwrap(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"])
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R17-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A17-1: an image service's address with no extension, beside a measured spacer, is still the photo: it ranks above
    /// the spacer and the item is shown with no size until measured.
    func testAnAddressWithNoExtensionOutranksAMeasuredSpacer() async throws {
        for items in [#"{"u":"/img/spacer.gif","k":"img","w":1,"h":1,"g":1},"#
            + #"{"u":"https://images.cdn.test/photo-1?w=800","k":"srcset","d":"1x","g":1},"#
            + #"{"u":"https://images.cdn.test/photo-1?w=1600","k":"srcset","d":"2x","g":1}"#,
            #"{"u":"https://images.cdn.test/photo-2?w=1600","k":"picture","g":1},{"u":"/img/spacer.gif","k":"img","w":1,"h":1,"g":1}"#]
        {
            let ingestor = ExtractionIngestor(interval: .milliseconds(1))
            let page = URL(string: "https://example.com/post/")!
            await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                                  frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
            let found = await ingestor.snapshot().items
            let item = try XCTUnwrap(found.first)
            XCTAssertEqual(item.best?.url.host, "images.cdn.test", items)
            XCTAssertNil(item.displaySize, items)
            XCTAssertTrue(MediaFilter().matches(item, context: FilterContext(currentPage: nil, stateOf: { _ in .notSaved })), items)
        }
    }

    /// A17-2: Undo of a Replace made under a new name puts the original back though an export of its name was beside it
    /// all along.
    func testUndoOfAReplaceUnderANewNameBesideAnExport() async throws {
        let root = try volumeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let d = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let original = d.appendingPathComponent("IMG_0001.HEIC")
        MetadataEditTests.photo(original, type: .heic)
        let originalBytes = try Data(contentsOf: original)
        MetadataEditTests.photo(d.appendingPathComponent("IMG_0001.jpg"), type: .jpeg)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let entry = try await journal.replace(original, identity: nil, with: edit, named: d.appendingPathComponent("IMG_0001 edited.HEIC"),
                                              metadata: nil, title: "Edit")
        let report = await journal.undo(entry.id)
        XCTAssertEqual(report.skipped, [])
        XCTAssertEqual(try? Data(contentsOf: original), originalBytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.path)), ["IMG_0001.HEIC", "IMG_0001.jpg"])
        // B18-1: a video of the edit's new name that arrived since never joins the edit at Redo.
        try Data("clip".utf8).write(to: d.appendingPathComponent("IMG_0001 edited.MOV"))
        _ = await journal.redo(entry.id)
        let names = try FileManager.default.contentsOfDirectory(atPath: d.path)
        XCTAssertFalse(names.contains("IMG_0001 edited.HEIC"), "the edit takes a free name: \(names)")
        XCTAssertTrue(names.contains("IMG_0001 edited.MOV"))
    }

    /// A17-3: on a drive, a folder renamed by case leaves no analysis under its old spelling.
    func testAFolderRenamedByCaseOnADriveLeavesNoStaleAnalysis() throws {
        let root = try volumeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let mount = try XCTUnwrap(Volumes.mountPoint(of: root.path), "the test disk image is under /Volumes")
        let old = root.appendingPathComponent("dcim", isDirectory: true), new = root.appendingPathComponent("DCIM", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: old.appendingPathComponent("x.jpg"))
        try FileManager.default.moveItem(at: old, to: new)
        let seen = [mount: Set(["U"])]
        XCTAssertTrue(Volumes.analysisIsGone(old.appendingPathComponent("x.jpg").path, reachable: [root.path], unreachable: [],
                                             holding: [], keep: [], seen: seen, mountedUUID: { _ in "U" }))
        XCTAssertFalse(Volumes.analysisIsGone(new.appendingPathComponent("x.jpg").path, reachable: [root.path], unreachable: [],
                                              holding: [], keep: [], seen: seen, mountedUUID: { _ in "U" }))
    }

    /// F17-1: a RAW's `.xmp` goes with the RAW, never with a same-name export beside it, whichever is moved first.
    func testARAWsXMPGoesWithTheRAWNotASameNameExport() async throws {
        let names = ["IMG_1234.CR3", "IMG_1234.xmp", "IMG_1234.tif"]
        XCTAssertEqual(MediaUnits.companions(ofLead: "IMG_1234.CR3", in: names), ["IMG_1234.xmp"])
        XCTAssertEqual(MediaUnits.companions(ofLead: "IMG_1234.tif", in: names), [])
        XCTAssertEqual(MediaUnits.companions(ofLead: "P.png", in: ["P.png", "P.xmp", "P.jpg"]), [], "no RAW: stays (A14-2)")
        for tiffFirst in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("R17-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let x = root.appendingPathComponent("X", isDirectory: true), y = root.appendingPathComponent("Y", isDirectory: true)
            try FileManager.default.createDirectory(at: x, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: y, withIntermediateDirectories: true)
            for name in names {
                try Data(name.utf8).write(to: x.appendingPathComponent(name))
            }
            let raw = x.appendingPathComponent("IMG_1234.CR3"), tiff = x.appendingPathComponent("IMG_1234.tif")
            let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
            let entry = await journal.run(FolderOperations.move(tiffFirst ? [tiff, raw] : [raw, tiff], to: y))
            XCTAssertTrue(entry.failures.isEmpty, "\(entry.failures)")
            let moved = try FileManager.default.contentsOfDirectory(atPath: y.path)
            let rawName = try XCTUnwrap(moved.first { $0.hasSuffix(".CR3") })
            let xmp = try XCTUnwrap(moved.first { $0.hasSuffix(".xmp") }, "\(moved)")
            XCTAssertEqual((xmp as NSString).deletingPathExtension, (rawName as NSString).deletingPathExtension, "\(moved)")
            XCTAssertEqual(try String(contentsOf: y.appendingPathComponent(xmp), encoding: .utf8), "IMG_1234.xmp")
        }
    }
}
