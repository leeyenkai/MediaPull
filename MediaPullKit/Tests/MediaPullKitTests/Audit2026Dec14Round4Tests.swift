import Foundation
@testable import MediaPullBrowser
@testable import MediaPullCore
@testable import MediaPullDevices
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullEdit
@testable import MediaPullStore
import WebKit
import XCTest

/// Audit 2026-12-14, round 4 (D-138): one test per Major closed that the package can reach.
final class Audit2026Dec14Round4Tests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec14d-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// R4-M1 as D-143 has it: a Live Photo's clip imported after its photo (clips turned on later) joins the photo while
    /// it is in the import folder; a photo sorted elsewhere since is never followed, so the clip stays in the import
    /// folder under its own name, and no Undo of the sort can split a unit.
    func testAClipImportedAfterItsPhotoJoinsIt() async throws {
        let root = try folder()
        let card = root.appendingPathComponent("card/DCIM/100APPLE", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        MetadataEditTests.photo(card.appendingPathComponent("IMG_0001.HEIC"), type: .heic)
        try Data("clip".utf8).write(to: card.appendingPathComponent("IMG_0001.MOV"))
        let identity = DeviceIdentity(name: "Card", serial: "volume:Y", vendorID: 0, productID: 0)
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
        let photoOnly = await DeviceImporter.run(first.items, from: source, into: library, index: index) { _, _, _ in }
        XCTAssertEqual(photoOnly.placed.map(\.lastPathComponent), ["IMG_0001.HEIC"])
        // The photo is sorted into a folder of its own before the clips are imported.
        let trip = library.appendingPathComponent("Trip", isDirectory: true)
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: library.appendingPathComponent("IMG_0001.HEIC"),
                                         to: trip.appendingPathComponent("IMG_0001.HEIC"))

        let second = ImportPlan.make(entries, imported: await index.all(), offsets: await index.allOffsets(), existing: [],
                                     includeClips: true)
        XCTAssertEqual(second.items.map(\.entry.name), ["IMG_0001.MOV"])
        let clipNow = await DeviceImporter.run(second.items, from: source, into: library, index: index) { _, _, _ in }
        XCTAssertEqual(clipNow.failed.count, 0)
        XCTAssertEqual(clipNow.placed.first?.path, library.appendingPathComponent("IMG_0001.MOV").path, "in the import folder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trip.path), ["IMG_0001.HEIC"])
    }

    /// A-M1: a file moved or renamed while a scan was listing is not gone, so its analysis and faces stay.
    func testAFileThatIsThereIsNeverGone() throws {
        let root = try folder()
        let file = root.appendingPathComponent("moved here meanwhile.jpg")
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(Volumes.analysisIsGone(file.path, reachable: [root.path], unreachable: [], holding: [], keep: [], seen: [:]) { _ in
            nil
        })
        XCTAssertTrue(Volumes.analysisIsGone(root.appendingPathComponent("gone.jpg").path, reachable: [root.path], unreachable: [],
                                             holding: [], keep: [], seen: [:]) { _ in nil })
    }

    /// F-M1: a recipe whose file was renamed in the Finder by case alone follows the new name.
    func testARecipeFollowsACaseOnlyRename() async throws {
        let root = try folder()
        let old = root.appendingPathComponent("beach.jpg")
        MetadataEditTests.photo(old, type: .jpeg)
        let store = RecipeStore(folder: root.appendingPathComponent("recipes", isDirectory: true))
        let values = try old.resourceValues(forKeys: [.creationDateKey])
        var recipe = EditRecipe(source: EditSource(path: old.standardizedFileURL.path, reference: OperationJournal.reference(old.path),
                                                   created: values.creationDate, kind: .image))
        recipe.adjust.exposure = 0.5
        _ = await store.save(recipe)
        // Renamed in the Finder by case alone.
        let renamed = root.appendingPathComponent("Beach.jpg")
        try FileManager.default.moveItem(at: old, to: renamed)
        let found = await store.recipe(for: renamed)
        XCTAssertEqual(found?.adjust.exposure, 0.5, "the edit is still the file's")
    }

    // MARK: Extraction (D-139)

    /// Runs the real extraction script on a page served from nowhere (loopback port 9), runs `steps` in the page one after
    /// another, and returns the ingested items once `until` holds.
    @MainActor
    private func extract(_ html: String, steps: [String], until names: [String]) async throws -> [MediaItem] {
        var messages: [String] = []
        let handler = ExtractionMessageHandler()
        handler.onMessage = { messages.append($0.json) }
        let configuration = WebViewSetup.configuration(handler: handler, ruleList: nil)
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:9/"))
        webView.loadHTMLString(html, baseURL: base)
        for _ in 0 ..< 100 where webView.isLoading {
            try await Task.sleep(for: .milliseconds(50))
        }
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        func drain() async {
            for json in messages {
                await ingestor.ingest(json: json, frame: FrameInfo(frameURL: base, isMainFrame: true, origin: nil, pageURL: base,
                                                                   pageTitle: nil))
            }
            messages.removeAll()
        }
        try await Task.sleep(for: .milliseconds(400))
        for step in steps {
            _ = try await webView.evaluateJavaScript(step + "; true")
            try await Task.sleep(for: .milliseconds(400))
            await drain()
        }
        for _ in 0 ..< 60 {
            await drain()
            let items = await ingestor.snapshot().items
            let seen = Set(items.flatMap { $0.variants.map(\.url.lastPathComponent) })
            if names.allSatisfy(seen.contains) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        withExtendedLifetime(handler) {}
        return await ingestor.snapshot().items
    }

    private func holder(_ name: String, _ items: [MediaItem]) -> MediaItem? {
        items.first { $0.variants.contains { $0.url.lastPathComponent == name } }
    }

    @MainActor
    func testAPlayerAndARotatingBackgroundKeepEachFileApart() async throws {
        let items = try await extract("""
        <html><body><audio id="player" src="/episode-01.mp3"></audio>
        <div id="hero" style="width:200px;height:100px;background-image:url(/slide-01.jpg)"></div></body></html>
        """, steps: [
            "document.getElementById('player').src = '/episode-02.mp3'",
            "document.getElementById('hero').style.backgroundImage = 'url(/slide-02.jpg)'",
        ], until: ["episode-02.mp3", "slide-02.jpg"])
        let ids = try ["episode-01.mp3", "episode-02.mp3", "slide-01.jpg", "slide-02.jpg"].map { try XCTUnwrap(holder($0, items), $0).id }
        XCTAssertEqual(Set(ids).count, 4, "each episode and each slide is an item of its own")
    }

    @MainActor
    func testAPageThatCallsDocumentOpenIsStillScanned() async throws {
        let items = try await extract("<html><body>x</body></html>", steps: [
            "document.open(); document.write('<html><body><img src=\"/after-open.jpg\"></body></html>'); document.close()",
        ], until: ["after-open.jpg"])
        XCTAssertNotNil(holder("after-open.jpg", items))
    }

    func testThePictureBehindALazyPlaceholderIsItsBestVersion() async {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        let json = #"{"v":1,"page":"https://example.com/post/","items":[{"u":"/img/grey.gif","k":"img","w":1,"h":1,"g":1},"#
            + #"{"u":"/img/photo1.jpg","k":"lazy","g":1}]}"#
        await ingestor.ingest(json: json, frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let item = await ingestor.snapshot().items.first
        XCTAssertEqual(item?.best?.url.lastPathComponent, "photo1.jpg")
    }

    func testATemporaryProbeRefusalLeavesAVersionAsItWas() async throws {
        XCTAssertTrue(MediaProber.result(forStatus: 503).temporary)
        XCTAssertTrue(MediaProber.result(forStatus: 429).temporary)
        XCTAssertEqual(MediaProber.result(forStatus: 404).failedStatus, 404)
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        let json = #"{"v":1,"page":"https://example.com/post/","items":[{"u":"/img/big.jpg","k":"srcset","d":"2000w","g":1},"#
            + #"{"u":"/img/small.jpg","k":"img","w":400,"h":300,"g":1}]}"#
        await ingestor.ingest(json: json, frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let snapshot = await ingestor.snapshot()
        let item = try XCTUnwrap(snapshot.items.first)
        let big = try XCTUnwrap(item.variants.first { $0.url.lastPathComponent == "big.jpg" })
        await ingestor.apply(probe: MediaProber.result(forStatus: 503), itemID: item.id, variantID: big.id)
        let after = await ingestor.item(item.id)
        XCTAssertFalse(after?.variants.first { $0.id == big.id }?.hasFailed ?? true)
        XCTAssertEqual(after?.best?.url.lastPathComponent, "big.jpg")
        // What gives way when it fails for a while is now `SavePipeline.givesWay` (D-148 (2), D-149 (6)).
        let srcset = MediaVariant(id: "s", url: URL(string: "https://e.com/s.jpg")!, format: .jpeg, origin: .srcset)
        XCTAssertFalse(SavePipeline.givesWay(srcset))
    }

    /// D-140: a photo's capture date keeps the offset of the clock that wrote it, or the Mac's zone when it records none.
    func testAPhotosCaptureDateKeepsItsOwnOffset() async throws {
        let root = try folder()
        let withOffset = root.appendingPathComponent("tokyo.jpg"), without = root.appendingPathComponent("camera.jpg")
        MetadataEditTests.photo(withOffset, type: .jpeg, date: "2026:04:01 07:30:00", offset: "+09:00")
        MetadataEditTests.photo(without, type: .jpeg, date: "2026:04:01 07:30:00", offset: nil)
        let tokyo = await MediaFactsReader.facts(for: withOffset)
        XCTAssertEqual(tokyo.captureOffset, 9 * 3600)
        let camera = await MediaFactsReader.facts(for: without)
        let date = try XCTUnwrap(camera.captureDate)
        XCTAssertEqual(camera.captureOffset, TimeZone.current.secondsFromGMT(for: date), "the camera's clock, as read here")
    }
}
