import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
import XCTest

/// Fixes from the eighteenth audit (docs/audits/2026-12-16-18.md, D-155).
final class Audit2026Dec16Round18Tests: XCTestCase {
    /// A18-1: Undo and Redo carry a RAW's `.xmp` written beside a same-name export since, as a move does.
    func testUndoAndRedoCarryARAWsXMPPastASameNameExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("R18-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let x = root.appendingPathComponent("X", isDirectory: true), y = root.appendingPathComponent("Y", isDirectory: true)
        try FileManager.default.createDirectory(at: x, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: y, withIntermediateDirectories: true)
        try Data("raw".utf8).write(to: x.appendingPathComponent("IMG_1.CR3"))
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let entry = await journal.run(FolderOperations.move([x.appendingPathComponent("IMG_1.CR3")], to: y))
        XCTAssertTrue(entry.failures.isEmpty, "\(entry.failures)")
        try Data("xmp".utf8).write(to: y.appendingPathComponent("IMG_1.xmp"))
        try Data("tif".utf8).write(to: y.appendingPathComponent("IMG_1.tif"))
        _ = await journal.undo(entry.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: x.path)), ["IMG_1.CR3", "IMG_1.xmp"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: y.path)), ["IMG_1.tif"])
        try FileManager.default.moveItem(at: y.appendingPathComponent("IMG_1.tif"), to: x.appendingPathComponent("IMG_1.tif"))
        _ = await journal.redo(entry.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: y.path)), ["IMG_1.CR3", "IMG_1.xmp"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: x.path)), ["IMG_1.tif"])
    }

    /// A18-5: a sound's or a `blob:` version with no format named is not a picture of unknown size.
    func testOnlyAPicturesAddressWithNoFormatIsOfUnknownSize() {
        func variant(_ url: String, _ origin: VariantOrigin) -> MediaVariant {
            MediaVariant(id: url, url: URL(string: url)!, format: nil, origin: origin)
        }
        XCTAssertTrue(variant("https://images.cdn.test/photo?w=1600", .srcset).sizeIsUnknown)
        XCTAssertFalse(variant("https://e.com/listen?id=1", .audio).sizeIsUnknown)
        XCTAssertFalse(variant("blob:https://e.com/1234", .img).sizeIsUnknown)
        // S19-1: whatever it was seen as first; a `data:` picture of an odd type too.
        var poster = variant("https://images.cdn.test/photo?w=1600", .poster)
        XCTAssertFalse(poster.sizeIsUnknown)
        poster.seenAs.insert(.srcset)
        XCTAssertTrue(poster.sizeIsUnknown)
        XCTAssertTrue(variant("data:image/x-pjpg;base64,AAAA", .picture).sizeIsUnknown)
    }

    /// F19-1: Redo of a same-name Replace of a Live Photo's still keeps the Live Photo whole after its clip was trimmed.
    func testRedoOfAStillsReplaceAfterItsClipWasTrimmedKeepsTheLivePhoto() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] == nil, "trashes: needs a test disk image")
        let volume = try XCTUnwrap(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"])
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R19-\(UUID().uuidString)", isDirectory: true)
        let d = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let still = d.appendingPathComponent("X.HEIC"), clip = d.appendingPathComponent("X.MOV")
        MetadataEditTests.photo(still, type: .heic)
        try Data("clip".utf8).write(to: clip)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let entry = try await journal.replace(still, identity: nil, with: edit, named: still, metadata: nil, title: "Edit")
        _ = await journal.undo(entry.id)
        let trimmed = root.appendingPathComponent("trimmed.mov")
        try Data("trimmed clip".utf8).write(to: trimmed)
        _ = try await journal.replace(clip, identity: nil, with: trimmed, named: clip, metadata: nil, title: "Trim")
        let report = await journal.redo(entry.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.path)), ["X.HEIC", "X.MOV"], "\(report.skipped)")
    }

    /// F20-1, A20-1: a Live Photo's clip is a member of its unit too: its Replace keeps its name, and Redo of its trim
    /// after the still was edited keeps the Live Photo whole.
    func testRedoOfAClipsTrimAfterItsStillWasEditedKeepsTheLivePhoto() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"] == nil, "trashes: needs a test disk image")
        let volume = try XCTUnwrap(ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"])
        let root = URL(fileURLWithPath: volume).appendingPathComponent("R20-\(UUID().uuidString)", isDirectory: true)
        let d = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let still = d.appendingPathComponent("X.HEIC"), clip = d.appendingPathComponent("X.MOV")
        MetadataEditTests.photo(still, type: .heic)
        try Data("clip".utf8).write(to: clip)
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        func file(_ name: String, _ text: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        let renamed = try? await journal.replace(clip, identity: nil, with: file("t0.mov", "t0"),
                                                 named: d.appendingPathComponent("N.MOV"), metadata: nil, title: "Trim")
        XCTAssertNil(renamed, "a member keeps its name")
        let trim = try await journal.replace(clip, identity: nil, with: file("t1.mov", "trimmed"), named: clip, metadata: nil,
                                             title: "Trim")
        _ = await journal.undo(trim.id)
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        _ = try await journal.replace(still, identity: nil, with: edit, named: still, metadata: nil, title: "Edit")
        let report = await journal.redo(trim.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.path)), ["X.HEIC", "X.MOV"], "\(report.skipped)")
        XCTAssertEqual(try String(contentsOf: clip, encoding: .utf8), "trimmed")
    }
}
