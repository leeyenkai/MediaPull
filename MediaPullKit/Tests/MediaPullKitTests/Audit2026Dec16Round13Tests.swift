import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
import XCTest

/// Audit 2026-12-16, round 13: one test per finding closed that the package can reach.
final class Audit2026Dec16Round13Tests: XCTestCase {
    private func saved(_ candidates: String) async throws -> URL? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec16b-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try await StubSave.save(candidates, in: root)
    }

    /// S13-1 (D-149 (6)): a lightbox link to the full size holds its item when busy, even when an og:image named it first.
    func testABusyLinkFirstNamedByAMetaTagHoldsItsItem() async throws {
        let url = try await saved(#"{"u":"/busy-3000.jpg","k":"meta"},{"u":"/p-1024x682.jpg","k":"srcset","d":"1024w","g":1},"#
            + #"{"u":"/busy-3000.jpg","k":"link","g":1}"#)
        XCTAssertNil(url, "the 1024 px version is not saved as done")
        var variant = MediaVariant(id: "m", url: URL(string: "https://e.com/a.jpg")!, format: .jpeg, origin: .meta)
        XCTAssertTrue(SavePipeline.givesWay(variant))
        variant.seenAs.insert(.link)
        XCTAssertFalse(SavePipeline.givesWay(variant))
    }

    /// A14-1 (D-149 (7) withdrawn): a busy version of unknown size holds its item, whatever its density, as a <picture>'s
    /// larger source may be the one busy.
    func testABusyVersionOfUnknownSizeHoldsItsItemWhateverItsDensity() async throws {
        let url = try await saved(#"{"u":"/busy-1600.jpg","k":"picture","d":"1x","g":1},"#
            + #"{"u":"/p-800x533.jpg","k":"srcset","d":"2x","g":1}"#)
        XCTAssertNil(url)
    }

    /// F14-1: a batch rename never gives two shots one stem: only a file that keeps its name passes at it (D-151 (9)), so
    /// no photo is hidden in another's unit.
    func testABatchRenameNeverMakesAFalseUnit() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec16c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Trip.jpg", "Trip 2.jpg", "Beach.HEIC", "Beach.MOV"] {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        let files = ["Beach.HEIC", "Trip.jpg", "Trip 2.jpg"].map { folder.appendingPathComponent($0) }
        let plan = FolderOperations.batchRename(files, pattern: "Trip")
        var names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        for move in plan.moves {
            names.remove(move.source.lastPathComponent)
            names.insert(move.destination.lastPathComponent)
        }
        let units = MediaUnits.units(in: Array(names))
        XCTAssertTrue(units.allSatisfy { $0.kind != .live || $0.members.count == 1 }, "\(names.sorted())")
    }
}
