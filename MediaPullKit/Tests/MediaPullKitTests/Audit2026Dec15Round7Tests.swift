import Foundation
@testable import MediaPullCore
@testable import MediaPullDevices
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullNet
import XCTest

/// Audit 2026-12-15, round 7: one test per Major closed that the package can reach.
final class Audit2026Dec15Round7Tests: XCTestCase {
    private func ingest(_ items: String) async -> [MediaItem] {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        return await ingestor.snapshot().items
    }

    /// B7-1: a picture's full-size version first listed by a meta tag or a text link, which belong to no element, joins
    /// the picture, so saving the picture saves the full size and nothing is saved twice.
    func testAFullSizeFirstListedByAMetaTagJoinsItsPicture() async {
        let items = await ingest(#"{"u":"/photo.jpg","k":"meta"},{"u":"/photo-1024.jpg","k":"img","g":1},"#
            + #"{"u":"/photo-768.jpg","k":"srcset","d":"768w","g":1},{"u":"/photo-1024.jpg","k":"srcset","d":"1024w","g":1},"#
            + #"{"u":"/photo.jpg","k":"srcset","d":"2000w","g":1}"#)
        XCTAssertEqual(items.count, 1, "\(items.map { $0.variants.map(\.url.lastPathComponent) })")
        XCTAssertEqual(items.first?.best?.url.lastPathComponent, "photo.jpg")
    }

    /// S7-1: every address of a picture first seen with no element (a preload, network entries) still makes one item
    /// once the element lists them.
    func testAPictureWhoseAddressesWereAllSeenFirstIsOneItem() async {
        let items = await ingest(#"{"u":"/p400.jpg","k":"network"},{"u":"/p800.jpg","k":"network"},{"u":"/p1600.jpg","k":"network"},"#
            + #"{"u":"/p400.jpg","k":"img","g":1},{"u":"/p400.jpg","k":"srcset","d":"400w","g":1},"#
            + #"{"u":"/p800.jpg","k":"srcset","d":"800w","g":1},{"u":"/p1600.jpg","k":"srcset","d":"1600w","g":1}"#)
        XCTAssertEqual(items.count, 1, "\(items.map { $0.variants.map(\.url.lastPathComponent) })")
    }

    /// D-135 still holds: an address another element's picture has (a shared placeholder) never joins two pictures.
    func testASharedPlaceholderStillKeepsTwoElementsApart() async {
        let items = await ingest(#"{"u":"/blank.gif","k":"img","g":1},{"u":"/a.jpg","k":"lazy","g":1},"#
            + #"{"u":"/blank.gif","k":"img","g":2},{"u":"/b.jpg","k":"lazy","g":2}"#)
        XCTAssertEqual(Set(items.compactMap { $0.best?.url.lastPathComponent }).isSuperset(of: ["a.jpg", "b.jpg"]), true)
    }

    /// F7-2 as D-143 has it: a clip imported after its photo joins it in the import folder when the photo was renamed
    /// there. A photo rated in place is another file now, and a name alone never says it is that photo (A8-2), so its
    /// clip takes a free name of its own, in sight.
    func testAClipJoinsItsRenamedPhotoAndOneBesideARatedPhotoStandsApart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15g-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card/DCIM/100APPLE", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        MetadataEditTests.photo(card.appendingPathComponent("IMG_0001.HEIC"), type: .heic)
        try Data("clip".utf8).write(to: card.appendingPathComponent("IMG_0001.MOV"))
        MetadataEditTests.photo(card.appendingPathComponent("IMG_0002.HEIC"), type: .heic)
        try Data("clip 2".utf8).write(to: card.appendingPathComponent("IMG_0002.MOV"))
        let identity = DeviceIdentity(name: "Card", serial: "volume:R7", vendorID: 0, productID: 0)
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
        // One rated in place (written anew, as `putInPlace` does), the other renamed in the same folder.
        let rated = root.appendingPathComponent("rated.heic")
        var bytes = try Data(contentsOf: library.appendingPathComponent("IMG_0001.HEIC"))
        bytes.append(0)
        try bytes.write(to: rated)
        _ = try FileManager.default.replaceItemAt(library.appendingPathComponent("IMG_0001.HEIC"), withItemAt: rated)
        try FileManager.default.moveItem(at: library.appendingPathComponent("IMG_0002.HEIC"),
                                         to: library.appendingPathComponent("Sunset.HEIC"))

        let second = ImportPlan.make(entries, imported: await index.all(), offsets: await index.allOffsets(), existing: [],
                                     includeClips: true)
        let clip = await DeviceImporter.run(second.items, from: source, into: library, index: index) { _, _, _ in }
        XCTAssertEqual(clip.failed.count, 0)
        XCTAssertEqual(Set(clip.placed.map(\.lastPathComponent)), ["IMG_0001 2.MOV", "Sunset.MOV"])
    }

    /// A7-1 to A7-4 as D-143 has it: a guessed version (a lazy-load address with no width) is tried first, and passed over
    /// when it turns out narrower than a width the srcset lists; a full-size one is saved.
    func testAGuessedVersionNarrowerThanAListedWidthIsPassedOver() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dec15h-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WidthProtocol.self]
        let pipeline = SavePipeline(gate: NetworkGate(configuration: config), converter: MediaConverter(ffmpeg: nil),
                                    index: FingerprintIndex(storeURL: nil), workDirectory: root.appendingPathComponent(".work"),
                                    engine: nil)
        let target = SaveTarget(folder: root, layout: .plain, autoSubfolders: false)
        for (lazy, saved) in [("a-400.jpg", 1600), ("a-3000.jpg", 3000)] {
            let items = await ingest(#"{"u":"/a-800.jpg","k":"srcset","d":"800w","g":1},"#
                + #"{"u":"/a-1600.jpg","k":"srcset","d":"1600w","g":1},{"u":"/\#(lazy)","k":"lazy","g":1}"#)
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(SavePipeline.attemptOrder(item).first?.url.lastPathComponent, lazy, "a guess is tried first")
            let outcomes = await pipeline.save([item], target: target, settings: SaveSettings(), context: SaveContext()) { _ in }
            let url = try XCTUnwrap(outcomes[item.id]?.url, "\(String(describing: outcomes[item.id]))")
            XCTAssertEqual(ImageConversion.analyze(url)?.width, saved)
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// Serves a JPEG as wide as the number in its name ("a-1600.jpg" is 1600 × 8).
final class WidthProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let name = request.url?.deletingPathExtension().lastPathComponent ?? ""
        if name.hasPrefix("drop") {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        // "cut…" answers a check (a Range request) but refuses the whole file for a while.
        let refused = name.hasPrefix("cut") && request.value(forHTTPHeaderField: "Range") == nil
        // "lost…" refuses a check for a while, then the whole file is gone.
        // "deny…" refuses a check for a while, then refuses the whole file (403).
        let lost = name.hasPrefix("lost"), deny = name.hasPrefix("deny")
        // "slow…" refuses a check for a while, then serves the whole file.
        let slow = name.hasPrefix("slow") && request.value(forHTTPHeaderField: "Range") != nil
        if name.hasPrefix("gone") || name.hasPrefix("busy") || refused || lost || deny || slow {
            let range = request.value(forHTTPHeaderField: "Range") != nil
            let status = name.hasPrefix("gone") || (lost && !range) ? 404 : (deny && !range) ? 403 : 503
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                                                  headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        // "a-1600" is 1600 × 8; "crop-1200x630" is 1200 × 630.
        let size = (name.split(separator: "-").last ?? "").split(separator: "x").compactMap { Int($0) }
        let width = size.first ?? 10, height = size.count > 1 ? size[1] : 8
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("width-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        // "flat…" names serve one colour, a smaller file of the same size (a resizing service's re-encode).
        let image = name.hasPrefix("flat") ? Self.flat(width: width, height: height)
            : ConversionTests.gradient(width: width, height: height, alpha: false)
        let data = image
            .flatMap { try? ImageWriter.write($0, type: "public.jpeg", to: file) }.flatMap { try? Data(contentsOf: file) } ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "image/jpeg", "Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func flat(width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 0.5, green: 0.4, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
