import Foundation
import ImageIO
@testable import MediaPullCore
@testable import MediaPullEdit
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Fixes to moving, copying, renaming, trashing, Undo and Redo after 1.9.2 (docs/audits/fixes-files.md). Run on APFS,
/// exFAT and FAT32 disk images through `MEDIAPULL_TEST_VOLUME`; a test that trashes runs only there.
final class FilesFixesTests: XCTestCase {
    /// A folder for one test: on the test disk image when one is given (always for a test that trashes), else temporary.
    private func makeRoot(_ name: String, trashes: Bool = false) throws -> URL {
        let volume = ProcessInfo.processInfo.environment["MEDIAPULL_TEST_VOLUME"]
        if trashes, volume == nil { throw XCTSkip("trashes: needs a test disk image") }
        let base = volume.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func folder(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ url: URL, _ text: String) throws {
        try Data(text.utf8).write(to: url)
    }

    /// Names in a folder, without the hidden files a drive keeps (`._` files on exFAT and FAT32).
    private func names(_ url: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: url.path).filter { !$0.hasPrefix(".") })
    }

    // MARK: A18-3

    /// A18-3: Undo of a move or rename puts a photo back beside a shot of its name that was there all along; one that
    /// arrived since, or another file under its name, still keeps it where it is.
    func testUndoPutsAPhotoBackBesideAShotOfItsNameThatWasThere() async throws {
        let root = try makeRoot("A18-3")
        let journal = OperationJournal(folder: try folder(root, "journal"))
        // (case, renamed rather than moved, what happened before Undo, whether it goes back)
        let cases: [(String, Bool, String, Bool)] = [
            ("move", false, "", true), ("rename", true, "", true), ("arrived", false, "arrived", false),
            ("replaced", false, "replaced", false), ("renameArrived", true, "arrived", false),
        ]
        for (name, rename, since, back) in cases {
            let a = try folder(root, "\(name)/A"), b = try folder(root, "\(name)/B")
            try write(a.appendingPathComponent("X.jpg"), "photo")
            try write(a.appendingPathComponent("X.png"), "export")
            let plan = rename ? FolderOperations.rename(a.appendingPathComponent("X.jpg"), to: "Y")
                : FolderOperations.move([a.appendingPathComponent("X.jpg")], to: b)
            let entry = await journal.run(plan)
            XCTAssertTrue(entry.failures.isEmpty, "\(name): \(entry.failures)")
            if since == "arrived" { try write(a.appendingPathComponent("X.heic"), "another photo") }
            if since == "replaced" {
                try FileManager.default.removeItem(at: a.appendingPathComponent("X.png"))
                try write(a.appendingPathComponent("X.png"), "another export, not the one there before")
            }
            let report = await journal.undo(entry.id)
            let there = FileManager.default.fileExists(atPath: a.appendingPathComponent("X.jpg").path)
            XCTAssertEqual(there, back, "\(name): \(report.skipped)")
            // Redo and Undo again keep to the same rule.
            guard back else { continue }
            _ = await journal.redo(entry.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: a.appendingPathComponent("X.jpg").path), name)
            _ = await journal.undo(entry.id)
            XCTAssertEqual(try names(a), ["X.jpg", "X.png"], name)
        }
    }

    /// A18-3: Undo of Move to Trash puts a photo back beside a shot of its name that was there all along.
    func testUndoOfATrashPutsAPhotoBackBesideAShotOfItsName() async throws {
        let root = try makeRoot("A18-3t", trashes: true)
        let a = try folder(root, "A")
        let journal = OperationJournal(folder: try folder(root, "journal"))
        try write(a.appendingPathComponent("X.jpg"), "photo")
        try write(a.appendingPathComponent("X.png"), "export")
        let entry = await journal.run(FolderOperations.trash([a.appendingPathComponent("X.jpg")]))
        XCTAssertTrue(entry.failures.isEmpty, "\(entry.failures)")
        for _ in 0 ..< 2 {
            let report = await journal.undo(entry.id)
            XCTAssertEqual(try names(a), ["X.jpg", "X.png"], "\(report.skipped)")
            _ = await journal.redo(entry.id)
            XCTAssertEqual(try names(a), ["X.png"])
        }
    }

    // MARK: F19-1

    /// F19-1 (Undo): Undo of a same-name Replace of a Live Photo's still after its clip was trimmed puts the original back;
    /// so does the trim's Undo afterwards, and Redo of both, in any order.
    func testUndoOfAStillsReplaceAfterItsClipWasTrimmed() async throws {
        let root = try makeRoot("F19-1", trashes: true)
        let d = try folder(root, "A")
        let still = d.appendingPathComponent("X.HEIC"), clip = d.appendingPathComponent("X.MOV")
        MetadataEditTests.photo(still, type: .heic)
        try write(clip, "clip")
        let original = try Data(contentsOf: still)
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let edited = try Data(contentsOf: edit)
        let replace = try await journal.replace(still, identity: nil, with: edit, named: still, metadata: nil, title: "Edit")
        let trimmed = root.appendingPathComponent("trimmed.mov")
        try write(trimmed, "trimmed clip")
        let trim = try await journal.replace(clip, identity: nil, with: trimmed, named: clip, metadata: nil, title: "Trim")
        for _ in 0 ..< 2 {
            let first = await journal.undo(replace.id)
            XCTAssertTrue(first.skipped.isEmpty, "\(first.skipped)")
            XCTAssertEqual(try Data(contentsOf: still), original)
            let second = await journal.undo(trim.id)
            XCTAssertTrue(second.skipped.isEmpty, "\(second.skipped)")
            XCTAssertEqual(try String(contentsOf: clip, encoding: .utf8), "clip")
            XCTAssertEqual(try names(d), ["X.HEIC", "X.MOV"])
            _ = await journal.redo(trim.id)
            _ = await journal.redo(replace.id)
            XCTAssertEqual(try names(d), ["X.HEIC", "X.MOV"])
            XCTAssertEqual(try Data(contentsOf: still), edited)
            XCTAssertEqual(try String(contentsOf: clip, encoding: .utf8), "trimmed clip")
        }
    }

    // MARK: A18-4

    /// A18-4: the stem's only RAW owns its `.xmp` beside a same-name export: the RAW's edits write it, and the export
    /// neither reads it (listing, export) nor writes it. Without a RAW, shots of a stem share one as before.
    func testARAWsXMPBesideAnExportIsTheRAWsAlone() async throws {
        let names = ["IMG_1.CR3", "IMG_1.xmp", "IMG_1.tif"]
        XCTAssertTrue(MediaUnits.readsEditFiles(of: "IMG_1.CR3", in: names))
        XCTAssertFalse(MediaUnits.readsEditFiles(of: "IMG_1.tif", in: names))
        XCTAssertTrue(MediaUnits.readsEditFiles(of: "IMG_1.JPG", in: ["IMG_1.CR3", "IMG_1.JPG", "IMG_1.xmp"]), "a RAW pair's member")
        XCTAssertTrue(MediaUnits.readsEditFiles(of: "IMG_1.jpg", in: ["IMG_1.jpg", "IMG_1.png", "IMG_1.xmp"]), "no RAW")
        let at = URL(fileURLWithPath: "/L")
        XCTAssertNil(OperationJournal.sharesXMP(at.appendingPathComponent("IMG_1.CR3"), names: names))
        XCTAssertEqual(OperationJournal.sharesXMP(at.appendingPathComponent("IMG_1.tif"), names: names), "IMG_1.CR3")
        XCTAssertEqual(OperationJournal.sharesXMP(at.appendingPathComponent("IMG_1.jpg"), names: ["IMG_1.jpg", "IMG_1.png"]), "IMG_1.png")

        let root = try makeRoot("A18-4")
        let d = try folder(root, "A")
        try write(d.appendingPathComponent("IMG_1.CR3"), "raw")
        try write(d.appendingPathComponent("IMG_1.tif"), "export")
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let result = await journal.editMetadata([d.appendingPathComponent("IMG_1.CR3")], .rating(4), title: "Rate")
        XCTAssertEqual(result.changed, 1, "\(result.skipped)")
        let xmp = d.appendingPathComponent("IMG_1.xmp")
        XCTAssertEqual(MetadataWriter.values(ofXMPAt: xmp)?.rating, 4)
        var properties: [CFString: Any] = [:]
        PhotoExporter.overlayXMP(of: d.appendingPathComponent("IMG_1.tif"), on: &properties, settings: ExportSettings())
        XCTAssertNil(properties[kCGImagePropertyIPTCDictionary], "the export does not take the RAW's rating")
        PhotoExporter.overlayXMP(of: d.appendingPathComponent("IMG_1.CR3"), on: &properties, settings: ExportSettings())
        XCTAssertEqual((properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any])?[kCGImagePropertyIPTCStarRating] as? Int, 4)
    }

    // MARK: F20-2

    /// F20-2: a folder copied inside its account folder leaves its files' post identity behind, as files copied one by one
    /// do; Undo takes the copy back and Redo makes it so again.
    func testAFolderCopiedInsideItsAccountFolderLeavesThePostBehind() async throws {
        let root = try makeRoot("F20-2", trashes: true)
        let account = try folder(root, "alice"), posts = try folder(account, "Posts"), copies = try folder(account, "Copies")
        let name = "2024-01-01_100000_ABC_01.jpg"
        try write(posts.appendingPathComponent(name), "photo")
        let metadata: [String: Any] = ["category": "instagram", "username": "alice", "post_id": "7", "num": 1, "media_id": "71"]
        try JSONSerialization.data(withJSONObject: metadata).write(to: posts.appendingPathComponent(name + ".json"))
        var plan = FolderOperations.copy([posts], to: copies)
        plan.accountFolders = [account]
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let entry = await journal.run(plan)
        XCTAssertTrue(entry.failures.isEmpty, "\(entry.failures)")
        func copied() throws -> [String: Any]? {
            let url = copies.appendingPathComponent("Posts/\(name).json")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        }
        for _ in 0 ..< 2 {
            let object = try XCTUnwrap(copied())
            XCTAssertNil(object["post_id"])
            XCTAssertNil(object["media_id"])
            XCTAssertEqual(object["username"] as? String, "alice")
            let report = await journal.undo(entry.id)
            XCTAssertEqual(try names(copies), [], "\(report.skipped)")
            _ = await journal.redo(entry.id)
        }
        let source = try Data(contentsOf: posts.appendingPathComponent(name + ".json"))
        let original = try JSONSerialization.jsonObject(with: source) as? [String: Any]
        XCTAssertEqual(original?["post_id"] as? String, "7")
    }

    // MARK: A15-4

    /// A15-4: a batch rename checks the new name of every file of a unit, its members' metadata files included, so the
    /// rename never fails part way.
    func testABatchRenameChecksEveryMetadataFileOfAUnit() async throws {
        let root = try makeRoot("A15-4")
        let d = try folder(root, "A")
        for file in ["X.HEIC", "X.MOV", "X.MOV.json", "Y.MOV.json"] {
            try write(d.appendingPathComponent(file), file)
        }
        let plan = FolderOperations.batchRename([d.appendingPathComponent("X.HEIC")], pattern: "Y")
        XCTAssertEqual(plan.moves.map(\.destination.lastPathComponent), ["Y 2.HEIC"])
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let entry = await journal.run(plan)
        XCTAssertTrue(entry.failures.isEmpty, "\(entry.failures)")
        XCTAssertEqual(try names(d), ["Y 2.HEIC", "Y 2.MOV", "Y 2.MOV.json", "Y.MOV.json"])
        // An ordinary rename is as before.
        let ordinary = FolderOperations.batchRename([d.appendingPathComponent("Y 2.HEIC")], pattern: "Z")
        XCTAssertEqual(ordinary.moves.map(\.destination.lastPathComponent), ["Z.HEIC"])
    }

    // MARK: F14-2

    /// F14-2: Undo leaves a unit whole where it is when another app changed one of its files in place, keeping its number.
    func testUndoLeavesAUnitWholeWhenAMemberWasChangedInPlace() async throws {
        let root = try makeRoot("F14-2")
        let a = try folder(root, "A"), b = try folder(root, "B")
        try write(a.appendingPathComponent("X.HEIC"), "still")
        try write(a.appendingPathComponent("X.MOV"), "clip")
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let entry = await journal.run(FolderOperations.move([a.appendingPathComponent("X.HEIC")], to: b))
        XCTAssertEqual(try names(b), ["X.HEIC", "X.MOV"])
        let handle = try FileHandle(forWritingTo: b.appendingPathComponent("X.MOV"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" saved again".utf8))
        try handle.close()
        let report = await journal.undo(entry.id)
        XCTAssertEqual(try names(b), ["X.HEIC", "X.MOV"], "\(report.skipped)")
        XCTAssertEqual(try names(a), [])
        XCTAssertFalse(report.skipped.isEmpty)
    }

    // MARK: F11-3, F13-3, F14-3

    /// A recorded file passes by its number only with the size and date it had; an earlier build's record by number alone.
    func testARecordedIdentityMatchesByNumberAndStamp() {
        XCTAssertTrue(FileOps.matches("V:1#10@100", "V:1#10@100"))
        XCTAssertFalse(FileOps.matches("V:1#10@100", "V:1#12@100"), "a number reused")
        XCTAssertFalse(FileOps.matches("V:1#10@100", "V:1#10@102"), "a number reused")
        XCTAssertTrue(FileOps.matches("V:1#10@100", "V:1#12@100", byNumber: true))
        XCTAssertTrue(FileOps.matches("V:1", "V:1#12@100"), "an earlier build's record")
        XCTAssertFalse(FileOps.matches("V:1", "V:2#12@100"))
        XCTAssertTrue(FileOps.matches("V:7", "V:7"), "a folder")
    }

    /// F11-3: Undo of a copy keeps it when its original was deleted and another file took its name (on FAT32, its
    /// number too).
    func testUndoOfACopyKeepsItWhenAnotherFileTookItsOriginalsPlace() async throws {
        let root = try makeRoot("F11-3", trashes: true)
        let a = try folder(root, "A"), b = try folder(root, "B")
        try write(a.appendingPathComponent("X.jpg"), "the original")
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let entry = await journal.run(FolderOperations.copy([a.appendingPathComponent("X.jpg")], to: b))
        XCTAssertTrue(entry.failures.isEmpty, "\(entry.failures)")
        try FileManager.default.removeItem(at: a.appendingPathComponent("X.jpg"))
        try write(a.appendingPathComponent("X.jpg"), "another photo, saved under the name since")
        let report = await journal.undo(entry.id)
        XCTAssertEqual(try String(contentsOf: b.appendingPathComponent("X.jpg"), encoding: .utf8), "the original", "\(report.skipped)")
    }

    /// F14-3: Undo of a Live Photo's Replace never puts the original beside a clip that took its clip's place (on FAT32,
    /// its number too), and Redo of a lone photo's Replace never puts the edit beside an export that did.
    func testAReplaceNeverJoinsAFileThatTookAShotsPlace() async throws {
        let root = try makeRoot("F14-3", trashes: true)
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let d = try folder(root, "A")
        let still = d.appendingPathComponent("X.HEIC"), clip = d.appendingPathComponent("X.MOV")
        MetadataEditTests.photo(still, type: .heic)
        try write(clip, "clip")
        let edit = root.appendingPathComponent("edit.heic")
        MetadataEditTests.photo(edit, type: .heic, date: "2021:01:01 00:00:00")
        let edited = try Data(contentsOf: edit)
        let replace = try await journal.replace(still, identity: nil, with: edit, named: still, metadata: nil, title: "Edit")
        try FileManager.default.removeItem(at: clip)
        try write(clip, "another clip, not the Live Photo's")
        let report = await journal.undo(replace.id)
        XCTAssertFalse(report.skipped.isEmpty)
        XCTAssertEqual(try Data(contentsOf: still), edited, "the edit stays")

        let e = try folder(root, "E")
        let photo = e.appendingPathComponent("Y.jpg"), export = e.appendingPathComponent("Y.png")
        MetadataEditTests.photo(photo, type: .jpeg)
        try write(export, "export")
        let second = root.appendingPathComponent("edit.jpg")
        MetadataEditTests.photo(second, type: .jpeg, date: "2021:01:01 00:00:00")
        let lone = try await journal.replace(photo, identity: nil, with: second, named: photo, metadata: nil, title: "Edit")
        _ = await journal.undo(lone.id)
        try FileManager.default.removeItem(at: export)
        try write(export, "another export, saved since")
        _ = await journal.redo(lone.id)
        XCTAssertEqual(try names(e), ["Y.png", "Y 2.jpg"], "the edit takes a free name")
    }

    /// F13-3: Undo of a move after a rating and its Undo puts the photo back (on FAT32 the rewritten photo can get its old
    /// number back).
    func testUndoOfAMoveAfterAnUndoneRating() async throws {
        let root = try makeRoot("F13-3")
        let a = try folder(root, "A"), b = try folder(root, "B")
        MetadataEditTests.photo(a.appendingPathComponent("photo.jpg"), type: .jpeg)
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let move = await journal.run(FolderOperations.move([a.appendingPathComponent("photo.jpg")], to: b))
        let rating = await journal.editMetadata([b.appendingPathComponent("photo.jpg")], .rating(3), title: "Rate")
        let rated = try XCTUnwrap(rating.entry)
        _ = await journal.undo(rated.id)
        let report = await journal.undo(move.id)
        XCTAssertEqual(try names(a), ["photo.jpg"], "\(report.skipped)")
    }

    // MARK: F16-2

    /// F16-2: a plan refuses a name another shot took since its preview (two changes at once), its unit's other names
    /// included, and moves nothing of that item.
    func testAPlanRefusesANameAnotherShotTookSinceItsPreview() async throws {
        let root = try makeRoot("F16-2")
        let journal = OperationJournal(folder: try folder(root, "journal"))
        let a = try folder(root, "A"), b = try folder(root, "B")
        try write(a.appendingPathComponent("X.jpg"), "photo")
        let plan = FolderOperations.move([a.appendingPathComponent("X.jpg")], to: b)
        try write(b.appendingPathComponent("X.png"), "a shot moved here meanwhile")
        let entry = await journal.run(plan)
        XCTAssertEqual(entry.failures.count, 1)
        XCTAssertEqual(try names(a), ["X.jpg"])

        let c = try folder(root, "C"), e = try folder(root, "E")
        for file in ["Y.HEIC", "Y.MOV", "Y.MOV.json"] {
            try write(c.appendingPathComponent(file), file)
        }
        let unit = FolderOperations.move([c.appendingPathComponent("Y.HEIC")], to: e)
        try write(e.appendingPathComponent("Y.MOV.json"), "another file's metadata")
        let second = await journal.run(unit)
        XCTAssertEqual(second.failures.count, 1)
        XCTAssertEqual(try names(c), ["Y.HEIC", "Y.MOV", "Y.MOV.json"], "the unit stays whole")

        // A plan whose names are still free runs as before, a rename in its own folder too.
        try FileManager.default.removeItem(at: e.appendingPathComponent("Y.MOV.json"))
        let again = await journal.run(FolderOperations.move([c.appendingPathComponent("Y.HEIC")], to: e))
        XCTAssertTrue(again.failures.isEmpty, "\(again.failures)")
        let renamed = await journal.run(FolderOperations.rename(e.appendingPathComponent("Y.HEIC"), to: "y"))
        XCTAssertTrue(renamed.failures.isEmpty, "\(renamed.failures)")
        XCTAssertEqual(try names(e), ["y.HEIC", "y.MOV", "y.MOV.json"])
    }

    /// A21-1: the Details inspector shows an export beside a RAW its own values, not the RAW's `.xmp`.
    func testTheInspectorShowsAnExportItsOwnValuesBesideARAW() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("A21-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("raw".utf8).write(to: dir.appendingPathComponent("IMG_1.CR3"))
        MetadataEditTests.photo(dir.appendingPathComponent("IMG_1.tif"), type: .tiff)
        let xmp = dir.appendingPathComponent("IMG_1.xmp")
        try MetadataWriter.xmpData(setting: MetadataValues(fields: [.rating], rating: 5), over: nil).write(to: xmp)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let tif = dir.appendingPathComponent("IMG_1.tif")
        let values = OperationJournal.currentValues(of: tif, place: OperationJournal.place(of: tif, names: names))
        XCTAssertNotEqual(values.rating, 5)
    }

    /// F21-2: a swap rename whose name was taken between its plan and its run never leaves a file under its hidden name.
    func testASwapRenameRacedByANewShotLeavesNothingHidden() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("F21-\(UUID().uuidString)", isDirectory: true)
        let s = dir.appendingPathComponent("S", isDirectory: true)
        try FileManager.default.createDirectory(at: s, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        MetadataEditTests.photo(s.appendingPathComponent("1.HEIC"), type: .heic)
        try Data("clip".utf8).write(to: s.appendingPathComponent("1.MOV"))
        MetadataEditTests.photo(s.appendingPathComponent("2.HEIC"), type: .heic)
        let plan = FolderOperations.batchRename([s.appendingPathComponent("2.HEIC"), s.appendingPathComponent("1.HEIC")], pattern: "{n}")
        MetadataEditTests.photo(s.appendingPathComponent("2.png"), type: .png)
        let journal = OperationJournal(folder: dir.appendingPathComponent("journal", isDirectory: true))
        let entry = await journal.run(plan)
        let names = try FileManager.default.contentsOfDirectory(atPath: s.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".") }, "\(names) \(entry.failures)")
        XCTAssertEqual(Set(names), ["1.HEIC", "2.png", "2 2.HEIC", "2 2.MOV"], "\(entry.failures)")
        // F22-1: a note, not a failure, so Organise keeps the rename and says what it did.
        XCTAssertEqual(entry.failures, [])
        XCTAssertEqual(entry.notes?.count, 1)
    }

    /// B22-4: a swap rename of videos whose name a save took during the run leaves nothing hidden either.
    func testASwapRenameOfVideosRacedByASaveLeavesNothingHidden() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("B22-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("x.mp4"))
        try Data("c1".utf8).write(to: dir.appendingPathComponent("clip 1.mp4"))
        let plan = FolderOperations.batchRename([dir.appendingPathComponent("x.mp4"), dir.appendingPathComponent("clip 1.mp4")],
                                                pattern: "clip {n}")
        try Data("saved".utf8).write(to: dir.appendingPathComponent("clip 2.mp4"))
        let journal = OperationJournal(folder: dir.appendingPathComponent("journal", isDirectory: true))
        let entry = await journal.run(plan)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0 != "journal" }
        XCTAssertFalse(names.contains { $0.hasPrefix(".") }, "\(names) \(entry.failures)")
        XCTAssertEqual(names.count, 3, "\(names)")
    }

    /// A23-1: a raced swap's free name is never one beside another file's metadata file.
    func testASwapsFreeNameIsNeverBesideAnOrphanedMetadataFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("A23-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("x.mp4"))
        try Data("c1".utf8).write(to: dir.appendingPathComponent("clip 1.mp4"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("clip 2 2.mp4.json"))
        let plan = FolderOperations.batchRename([dir.appendingPathComponent("x.mp4"), dir.appendingPathComponent("clip 1.mp4")],
                                                pattern: "clip {n}")
        try Data("saved".utf8).write(to: dir.appendingPathComponent("clip 2.mp4"))
        let journal = OperationJournal(folder: dir.appendingPathComponent("journal", isDirectory: true))
        let entry = await journal.run(plan)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0 != "journal" }
        XCTAssertEqual(entry.notes?.count, 1, "\(names)")
        XCTAssertFalse(names.contains("clip 2 2.mp4"), "\(names) \(entry.notes ?? [])")
        XCTAssertFalse(names.contains { $0.hasPrefix(".") }, "\(names)")
    }
}
