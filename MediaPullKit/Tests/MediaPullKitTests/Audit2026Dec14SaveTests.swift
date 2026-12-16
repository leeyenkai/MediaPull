import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullNet
import XCTest

/// Audit 2026-12-14 (V-m1, D-135): a staged download never waits in staging after it is saved, converted or found to be a copy.
final class Audit2026Dec14SaveTests: XCTestCase {
    func testStagedFilesAreGoneAfterEverySave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec14-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let image = try XCTUnwrap(ConversionTests.gradient(width: 80, height: 60, alpha: false))
        // A TIFF is converted (to PNG), so the pipeline never moves the staged file itself.
        let source = root.appendingPathComponent("source.tiff")
        try ImageWriter.write(image, type: "public.tiff", to: source)

        let pipeline = SavePipeline(gate: NetworkGate(), converter: MediaConverter(ffmpeg: nil), index: FingerprintIndex(storeURL: nil),
                                    workDirectory: root.appendingPathComponent(".work"), engine: nil)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let target = SaveTarget(folder: library, layout: .plain, autoSubfolders: true)
        var context = EngineContext(key: "gallery:1", category: "example", subcategory: "user")
        context.username = "someone"
        let item = EngineItemInput(context: context, kind: .image, engineURL: "https://example.invalid/a.tiff", thumbURL: nil, width: 80,
                                   height: 60, isDash: false, fallbackURL: nil).makeItem(discoveryIndex: 0)
        for round in 0 ..< 2 {
            let staged = staging.appendingPathComponent("\(round).tiff")
            try FileManager.default.copyItem(at: source, to: staged)
            let (outcome, _) = await pipeline.saveStaged(staged, item: item, target: target, settings: SaveSettings(), index: round)
            XCTAssertNotNil(outcome.url, "round \(round): \(outcome)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "round \(round) left its staged file")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
    }
}
