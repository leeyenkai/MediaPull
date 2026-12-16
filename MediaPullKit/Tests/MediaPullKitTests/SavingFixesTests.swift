import AVFoundation
import Foundation
@testable import MediaPullCore
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullNet
import XCTest

/// The open saving Minors after 1.9.2, one test (or table) per fix (docs/audits/fixes-saving.md).
final class SavingFixesTests: XCTestCase {
    static let page = URL(string: "https://example.com/post/")!

    /// The items one page's candidates make.
    static func items(_ candidates: String) async -> [MediaItem] {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + candidates + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        return await ingestor.snapshot().items
    }

    /// A PNG as an inline address, long enough to be listed (4,096 characters or more).
    static func inlinePNG(width: Int = 40, height: Int = 30) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("inline-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        // Noise, so the PNG does not compress below the length a listed inline picture needs.
        var generator = SystemRandomNumberGenerator()
        let pixels = (0 ..< width * height * 4).map { _ in UInt8.random(in: 0 ... 255, using: &generator) }
        let image = try pixels.withUnsafeBytes { buffer in
            let provider = try XCTUnwrap(CGDataProvider(data: Data(buffer) as CFData))
            return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                                         decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        try ImageWriter.write(image, type: "public.png", to: file)
        let address = "data:image/png;base64," + (try Data(contentsOf: file)).base64EncodedString()
        XCTAssertGreaterThan(address.count, 4096)
        return address
    }

    // MARK: S20-1

    /// Preview, Quick Look, Copy Image and the editors show an inline picture from its own bytes, never the page's spacer
    /// beside it.
    func testPreviewUsesAnInlinePictureNotTheSpacer() async throws {
        let inline = try Self.inlinePNG()
        let found = await Self.items(#"{"u":"/spacer.gif","k":"img","w":1,"h":1,"g":1},{"u":"\#(inline)","k":"img","g":1}"#)
        let item = try XCTUnwrap(found.first)
        XCTAssertEqual(found.count, 1)
        let variant = try XCTUnwrap(SavePipeline.previewVariant(item))
        XCTAssertEqual(variant.url.scheme, "data")
        let bytes = try XCTUnwrap(SavePipeline.decodeDataURI(variant.url.absoluteString))
        XCTAssertEqual(Sniffer.sniff(bytes).format, .png)
        // A version only an engine fetches is left to a save; its progressive fallback is shown.
        var context = EngineContext(key: "e1", category: "site", subcategory: "video")
        context.fileName = "clip.mp4"
        let engine = EngineItemInput(context: context, kind: .video, engineURL: "ytdl:https://example.com/v/1", thumbURL: nil, width: nil,
                                     height: nil, isDash: true, fallbackURL: URL(string: "https://example.com/v/1.mp4"))
            .makeItem(discoveryIndex: 0)
        XCTAssertEqual(SavePipeline.previewVariant(engine)?.url.absoluteString, "https://example.com/v/1.mp4")
    }

    // MARK: S18-1

    /// A page-made picture that could not be read is reported plainly, without asking for a reload that would make another.
    func testAnUnreadableBlobSaysSoPlainly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fix-s-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let found = await Self.items(#"{"u":"blob:https://frame.example.net/5b1d","k":"img","w":800,"h":600}"#)
        let item = try XCTUnwrap(found.first)
        let pipeline = SavePipeline(gate: NetworkGate(), converter: MediaConverter(ffmpeg: nil), index: FingerprintIndex(storeURL: nil),
                                    workDirectory: root.appendingPathComponent(".work"), engine: nil)
        let outcomes = await pipeline.save([item], target: SaveTarget(folder: root, layout: .plain, autoSubfolders: false),
                                           settings: SaveSettings(), context: SaveContext()) { _ in }
        XCTAssertEqual(outcomes[item.id], .failed("MediaPull cannot read this picture from the page."))
    }

    // MARK: S18-2

    /// A picture whose address names no format passes a Format filter until a probe names it, as an unknown size passes
    /// a minimum, unless unknown values are excluded; the spacer's format is never shown as its own.
    func testAnUnknownFormatPassesTheFormatFilterUntilProbed() async throws {
        let found = await Self.items(#"{"u":"/spacer.gif","k":"img","w":1,"h":1,"g":1},{"u":"/photo?id=7","k":"img","g":1}"#)
        var item = try XCTUnwrap(found.first)
        XCTAssertEqual(item.best?.url.path, "/photo")
        XCTAssertNil(item.displayFormat, "not the spacer's GIF")
        let context = FilterContext(currentPage: nil) { _ in .notSaved }
        let cases: [(formats: Set<MediaFormat>, excludeUnknown: Bool, probed: MediaFormat?, passes: Bool)] = [
            ([.jpeg], false, nil, true),
            ([.jpeg], true, nil, false),
            ([.gif], false, nil, true),
            ([.jpeg], false, .jpeg, true),
            ([.png], false, .jpeg, false),
            ([], true, nil, true),
        ]
        let unprobed = item
        for entry in cases {
            item = unprobed
            if let format = entry.probed, let id = item.bestID {
                item.apply(ProbeResult(format: format, pixelSize: PixelSize(width: 1600, height: 1200)), to: id)
                XCTAssertEqual(item.displayFormat, format)
            }
            var filter = MediaFilter()
            filter.formats = entry.formats
            filter.excludeUnknown = entry.excludeUnknown
            XCTAssertEqual(filter.matches(item, context: context), entry.passes, "\(entry)")
        }
    }

    // MARK: S20-2, S15-2

    /// One rule for kinds: an item's kind follows its best version once that version's format is known, named or probed,
    /// whatever was seen first.
    func testAnItemsKindFollowsItsBestVersion() async throws {
        let cases: [(candidates: String, listed: MediaKind, probed: MediaFormat?, settled: MediaKind)] = [
            // An og:video with no extension is a video once probed.
            (#"{"u":"/media/clip","k":"meta"}"#, .image, .mp4, .video),
            // A photo behind a GIF spacer is a still.
            (#"{"u":"/spacer.gif","k":"img","w":1,"h":1,"g":1},{"u":"/photo.jpg","k":"img","g":1}"#, .image, nil, .image),
            // The same, its address naming no format: a still once probed.
            (#"{"u":"/spacer.gif","k":"img","w":1,"h":1,"g":1},{"u":"/photo?id=3","k":"img","g":1}"#, .animatedImage, .jpeg, .image),
            // An animation behind an address with no format is animated once probed.
            (#"{"u":"/anim?id=4","k":"img"}"#, .image, .gif, .animatedImage),
            // A sound element's file with no format stays a sound until probed.
            (#"{"u":"/listen?id=5","k":"audio"}"#, .audio, .mp3, .audio),
            // An ordinary photo is unchanged.
            (#"{"u":"/plain.jpg","k":"img","w":800,"h":600}"#, .image, .jpeg, .image),
        ]
        for entry in cases {
            let found = await Self.items(entry.candidates)
            var item = try XCTUnwrap(found.first, entry.candidates)
            XCTAssertEqual(found.count, 1, entry.candidates)
            XCTAssertEqual(item.kind, entry.listed, entry.candidates)
            if let format = entry.probed, let id = item.bestID {
                item.apply(ProbeResult(format: format, pixelSize: PixelSize(width: 640, height: 480)), to: id)
            }
            XCTAssertEqual(item.kind, entry.settled, entry.candidates)
        }
    }

    // MARK: A17-4, B20-1

    /// Saves one page's item through the stub server, returning its outcome and the version the finished event names.
    static func save(_ candidates: String, in root: URL, index: FingerprintIndex = FingerprintIndex(storeURL: nil))
        async throws -> (item: MediaItem, outcome: SaveOutcome?, variantID: String?)
    {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let found = await items(candidates)
        let item = try XCTUnwrap(found.first)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WidthProtocol.self]
        let pipeline = SavePipeline(gate: NetworkGate(configuration: config), converter: MediaConverter(ffmpeg: nil), index: index,
                                    workDirectory: root.appendingPathComponent(".work"), engine: nil)
        let finished = Finished()
        let outcomes = await pipeline.save([item], target: SaveTarget(folder: root, layout: .plain, autoSubfolders: false),
                                           settings: SaveSettings(), context: SaveContext()) { event in
            if case let .finished(_, _, _, variantID) = event { finished.set(variantID) }
        }
        return (item, outcomes[item.id], finished.value)
    }

    final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        var value: String? { lock.withLock { stored } }
        func set(_ value: String?) { lock.withLock { stored = value } }
    }

    func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fix-s-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// The finished event names the version the save measured and saved, which the window records, not the guess it
    /// thought best when it asked.
    func testASaveReportsTheVersionItSaved() async throws {
        let root = try folder()
        let (item, outcome, variantID) = try await Self.save(#"{"u":"/l-400x300.jpg","k":"link","g":1},"#
            + #"{"u":"/big-1600x1200.jpg","k":"srcset","d":"1600w","g":1},{"u":"/t-300x200.jpg","k":"img","w":300,"h":200,"g":1}"#,
            in: root)
        XCTAssertEqual(item.best.map { URL(string: $0.id)?.lastPathComponent }, "l-400x300.jpg", "the guess ranks first")
        XCTAssertEqual(try ImageConversion.analyze(XCTUnwrap(outcome?.url))?.width, 1600)
        XCTAssertEqual(variantID.flatMap { URL(string: $0)?.lastPathComponent }, "big-1600x1200.jpg")
        // An ordinary save of a lone picture names it.
        let lone = try await Self.save(#"{"u":"/one-640x480.jpg","k":"img","w":640,"h":480}"#, in: try folder())
        XCTAssertEqual(lone.variantID, lone.item.bestID)
        // A failure names none.
        let failed = try await Self.save(#"{"u":"/gone-640x480.jpg","k":"img","w":640,"h":480}"#, in: try folder())
        XCTAssertFalse(failed.outcome?.isSuccess ?? true)
        XCTAssertNil(failed.variantID)
    }

    // MARK: S19-2

    /// A download saved converted is known by its own checksum later, in another session: saving it again finds the file
    /// converted from it rather than re-encoding a second copy; a file changed since is not taken for it.
    func testAConvertedDownloadIsFoundByItsOwnChecksumLater() async throws {
        let root = try folder()
        let store = root.appendingPathComponent(".index/fingerprints.json")
        let staging = root.appendingPathComponent(".staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let bitmap = staging.appendingPathComponent("source.bmp")
        let picture = try XCTUnwrap(ConversionTests.gradient(width: 64, height: 48, alpha: false))
        try ImageWriter.write(picture, type: "com.microsoft.bmp", to: bitmap)
        let originalSHA = try FileHasher.sha256(of: bitmap)
        let listed = await Self.items(#"{"u":"/source.bmp","k":"img","w":64,"h":48}"#)
        // The lookup is for videos and sounds (S21-7), whose re-encodes differ; a picture stands in for one here.
        var item = try XCTUnwrap(listed.first)
        item.kind = .video
        let target = SaveTarget(folder: root, layout: .plain, autoSubfolders: false)
        func saveStaged(_ index: FingerprintIndex) async throws -> SaveOutcome {
            let copy = staging.appendingPathComponent("\(UUID().uuidString).bmp")
            try FileManager.default.copyItem(at: bitmap, to: copy)
            let pipeline = SavePipeline(gate: NetworkGate(), converter: MediaConverter(ffmpeg: nil), index: index,
                                        workDirectory: root.appendingPathComponent(".work"), engine: nil)
            return await pipeline.saveStaged(copy, item: item, target: target, settings: SaveSettings(), index: 1).0
        }
        // An earlier session's re-encode, which this one's would not match byte for byte.
        let earlier = root.appendingPathComponent("earlier.png")
        try ImageWriter.write(XCTUnwrap(ConversionTests.gradient(width: 64, height: 47, alpha: false)), type: "public.png", to: earlier)
        let first = FingerprintIndex(storeURL: store)
        await first.record(earlier, sha256: try FileHasher.sha256(of: earlier), original: originalSHA)
        await first.persist()
        let outcome = try await saveStaged(FingerprintIndex(storeURL: store))
        XCTAssertEqual(outcome, .duplicate(earlier))
        // A21-2: renamed since (as Organise does, keeping content and date), it is still found.
        let renamed = root.appendingPathComponent("renamed.png")
        try FileManager.default.moveItem(at: earlier, to: renamed)
        let afterRename = try await saveStaged(FingerprintIndex(storeURL: store))
        XCTAssertEqual(afterRename.url?.resolvingSymlinksInPath(), renamed.resolvingSymlinksInPath(), "\(afterRename)")
        try FileManager.default.moveItem(at: renamed, to: earlier)
        // Changed since: no longer that download's file, so the download is saved.
        try ImageWriter.write(XCTUnwrap(ConversionTests.gradient(width: 30, height: 20, alpha: false)), type: "public.png", to: earlier)
        let later = FingerprintIndex(storeURL: store)
        let saved = try await saveStaged(later)
        guard case let .saved(placed) = saved else { return XCTFail("\(saved)") }
        XCTAssertNotEqual(placed, earlier)
        // And the file just saved is that download's from now on.
        let again = try await saveStaged(later)
        XCTAssertEqual(again, .duplicate(placed))
        let none = await later.convertedCopy(of: originalSHA, in: root.appendingPathComponent("other"), recursive: true)
        XCTAssertNil(none, "only within the save's own scope")
    }

    // MARK: S19-3

    /// A scope is listed once for a run of saves: a file MediaPull places joins the listing, and a change made outside
    /// MediaPull lists it again, so nothing is missed.
    /// S21-4: a file added outside MediaPull before a save places its own is still found: the placing never hides it.
    func testAFileAddedOutsideBeforeASavePlacesIsStillFound() async throws {
        let root = try folder()
        try Data(repeating: 1, count: 300).write(to: root.appendingPathComponent("a.jpg"))
        let index = FingerprintIndex(storeURL: nil)
        func sha(_ url: URL) throws -> String { try FileHasher.sha256(of: url) }
        _ = await index.duplicate(sha256: "none", size: 300, in: root, recursive: false)
        let outside = root.appendingPathComponent("outside.jpg")
        try Data(repeating: 2, count: 400).write(to: outside)
        let placed = root.appendingPathComponent("placed.jpg")
        try Data(repeating: 3, count: 500).write(to: placed)
        await index.record(placed, sha256: try sha(placed))
        let found = await index.duplicate(sha256: try sha(outside), size: 400, in: root, recursive: false)
        XCTAssertEqual(found?.lastPathComponent, "outside.jpg")
    }

    /// S21-3: a sound also linked is not a guess, so it never outranks the element's other sources.
    func testALinkedSoundIsNoGuess() {
        var linked = MediaVariant(id: "mp3", url: URL(string: "https://e.com/song.mp3")!, format: .mp3, origin: .audio)
        linked.seenAs.insert(.link)
        XCTAssertFalse(linked.sizeIsGuessed)
        let picture = MediaVariant(id: "p", url: URL(string: "https://e.com/full.jpg")!, format: .jpeg, origin: .link)
        XCTAssertTrue(picture.sizeIsGuessed)
    }

    func testAFolderIsListedOnceForARunOfSaves() async throws {
        let root = try folder()
        for index in 0 ..< 40 {
            try Data(repeating: UInt8(index), count: 100 + index).write(to: root.appendingPathComponent("f\(index).jpg"))
        }
        let index = FingerprintIndex(storeURL: nil)
        func sha(_ data: Data) throws -> String {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try data.write(to: file)
            return try FileHasher.sha256(of: file)
        }
        let known = Data(repeating: 7, count: 107)
        for _ in 0 ..< 3 {
            let found = await index.duplicate(sha256: try sha(known), size: 107, in: root, recursive: false)
            XCTAssertEqual(found?.lastPathComponent, "f7.jpg")
        }
        var listed = await index.listed
        XCTAssertEqual(listed, 1)
        // Placed by a save: found without listing the folder again.
        let placedData = Data(repeating: 200, count: 5000)
        let placed = root.appendingPathComponent("placed.jpg")
        try placedData.write(to: placed)
        await index.record(placed, sha256: try sha(placedData))
        let foundPlaced = await index.duplicate(sha256: try sha(placedData), size: 5000, in: root, recursive: false)
        XCTAssertEqual(foundPlaced?.lastPathComponent, "placed.jpg")
        listed = await index.listed
        XCTAssertEqual(listed, 1)
        // Added outside MediaPull: the folder's date changed, so it is listed again and the file found.
        let outsideData = Data(repeating: 201, count: 6000)
        try outsideData.write(to: root.appendingPathComponent("outside.jpg"))
        let foundOutside = await index.duplicate(sha256: try sha(outsideData), size: 6000, in: root, recursive: false)
        XCTAssertEqual(foundOutside?.lastPathComponent, "outside.jpg")
        listed = await index.listed
        XCTAssertEqual(listed, 2)
        // A whole account folder: a file added to a subfolder outside MediaPull is found too.
        let sub = root.appendingPathComponent("posts", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        _ = await index.duplicate(sha256: "none", size: 1, in: root, recursive: true)
        let deepData = Data(repeating: 202, count: 7000)
        try deepData.write(to: sub.appendingPathComponent("deep.jpg"))
        let foundDeep = await index.duplicate(sha256: try sha(deepData), size: 7000, in: root, recursive: true)
        XCTAssertEqual(foundDeep?.lastPathComponent, "deep.jpg")
        // A file deleted outside MediaPull is not reported.
        try FileManager.default.removeItem(at: root.appendingPathComponent("f7.jpg"))
        let gone = await index.duplicate(sha256: try sha(known), size: 107, in: root, recursive: false)
        XCTAssertNil(gone)
    }

    // MARK: S20-3

    /// The text filter never searches an inline picture's address, which is its whole content; its description still is.
    func testTheTextFilterLeavesInlineAddressesAlone() async throws {
        let inline = try Self.inlinePNG()
        let found = await Self.items(#"{"u":"\#(inline)","k":"img","alt":"Harbour at dawn"}"#)
        let item = try XCTUnwrap(found.first)
        XCTAssertEqual(item.best?.url.scheme, "data")
        let context = FilterContext(currentPage: nil) { _ in .notSaved }
        for (text, passes) in [("iVBORw0KGgo", false), ("harbour", true), ("image/png", false)] {
            var filter = MediaFilter()
            filter.text = text
            XCTAssertEqual(filter.matches(item, context: context), passes, text)
        }
        let plainItems = await Self.items(#"{"u":"/photos/harbour.jpg","k":"img","w":800,"h":600}"#)
        let plain = try XCTUnwrap(plainItems.first)
        var filter = MediaFilter()
        filter.text = "harbour.jpg"
        XCTAssertTrue(filter.matches(plain, context: context), "a web address is still searched")
    }

    // MARK: S14-1

    /// Whether a version's size is a guess, the Source filter's groups and the ranking's wording come from every sighting
    /// of it, in whichever order the page named it.
    func testEverySightingDecidesNotTheFirst() async throws {
        let pairs: [(String, String)] = [
            (#"{"u":"/full.jpg","k":"srcset","d":"400w","g":1}"#, #"{"u":"/full.jpg","k":"link","g":1}"#),
            (#"{"u":"/full.jpg","k":"img","g":1}"#, #"{"u":"/full.jpg","k":"lazy","g":1}"#),
            (#"{"u":"/full.jpg","k":"img","g":1}"#, #"{"u":"/full.jpg","k":"meta"}"#),
            (#"{"u":"/full.jpg","k":"picture","g":1}"#, #"{"u":"/full.jpg","k":"network"}"#),
            (#"{"u":"/full.jpg","k":"img","g":1}"#, #"{"u":"/full.jpg","k":"css","g":1}"#),
        ]
        for (a, b) in pairs {
            var seen: [(guessed: Bool, groups: Set<SourceGroup>, reason: String?)] = []
            for order in [[a, b], [b, a]] {
                let found = await Self.items(order.joined(separator: ",") + #",{"u":"/t-300.jpg","k":"img","w":300,"h":200,"g":1}"#)
                let item = try XCTUnwrap(found.first { $0.variants.contains { $0.url.path == "/full.jpg" } })
                let variant = try XCTUnwrap(item.variants.first { $0.url.path == "/full.jpg" })
                seen.append((variant.sizeIsGuessed, MediaFilter.sourceGroup(of: item), VariantRanker.reason(item.variants)))
            }
            XCTAssertEqual(seen[0].guessed, seen[1].guessed, "\(a) \(b)")
            XCTAssertEqual(seen[0].groups, seen[1].groups, "\(a) \(b)")
            XCTAssertEqual(seen[0].reason, seen[1].reason, "\(a) \(b)")
        }
        // A link is a guess whichever came first, and a listed width alone is not.
        let both = await Self.items(pairs[0].0 + "," + pairs[0].1)
        let linked = try XCTUnwrap(both.first?.variants.first { $0.url.path == "/full.jpg" })
        XCTAssertTrue(linked.sizeIsGuessed)
        let alone = await Self.items(pairs[0].0)
        let listed = try XCTUnwrap(alone.first?.variants.first)
        XCTAssertFalse(listed.sizeIsGuessed)
    }

    // MARK: B14-1, S7-5

    /// A grid check answered for a while only is tried again after a delay, a few times at most, so the item shows its size
    /// once the host recovers; a temporary answer is never kept as the version's.
    func testABusyGridCheckIsTriedAgain() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveringProtocol.self]
        let prober = MediaProber(gate: NetworkGate(configuration: config))
        let context = RequestContext(accept: RequestContext.imageAccept)
        func variant(_ name: String) -> MediaVariant {
            let url = URL(string: "https://busy.example.com/\(name)")!
            return MediaVariant(id: url.absoluteString, url: url, origin: .img)
        }
        let once = await prober.probe(variant("twice-a.jpg"), context: context)
        XCTAssertTrue(once.temporary)
        let kept = await prober.cached(variant("twice-a.jpg").id)
        XCTAssertNil(kept, "a temporary answer is not kept")
        let recovered = await prober.probe(variant("twice-b.jpg"), context: context,
                                           retryingAfter: [.milliseconds(20), .milliseconds(20), .milliseconds(20)])
        XCTAssertFalse(recovered.temporary)
        XCTAssertEqual(recovered.pixelSize, PixelSize(width: 640, height: 480))
        // A host that stays busy is asked a few times only, then left for a later look.
        let stays = await prober.probe(variant("always-c.jpg"), context: context, retryingAfter: [.milliseconds(5), .milliseconds(5)])
        XCTAssertTrue(stays.temporary)
        XCTAssertEqual(RecoveringProtocol.requests(for: "always-c.jpg"), 3)
    }

    // MARK: A15-2

    /// A15-2 taken back (round 21): a version busy at its check that could be larger holds its item for a retry, and no
    /// smaller file is saved as done (D-148 (2)); one known to be narrower than the file in hand does not.
    func testAVersionBusyAtItsCheckHoldsItsItemForARetry() async throws {
        let shown = #"{"u":"/p-1000x1000.jpg","k":"img","w":1000,"h":1000,"g":1}"#
        let cases: [(listed: String, width: Int?)] = [
            (#"{"u":"/slow-1200x900.jpg","k":"srcset","d":"1200w","g":1}"#, nil),
            (#"{"u":"/busy-1200x900.jpg","k":"srcset","d":"1200w","g":1}"#, nil),
            (#"{"u":"/slow-800x600.jpg","k":"srcset","d":"800w","g":1}"#, 1000),
            (#"{"u":"/lost-1200x900.jpg","k":"srcset","d":"1200w","g":1}"#, nil),
        ]
        for entry in cases {
            let (_, outcome, _) = try await Self.save(entry.listed + "," + shown, in: try folder())
            XCTAssertEqual(try outcome?.url.map { try XCTUnwrap(ImageConversion.analyze($0)).width }, entry.width, entry.listed)
        }
    }

    // MARK: S16-4

    /// A version a CDN rule makes for two items is checked once, and what the check learnt reaches both.
    func testAProbeOfASharedDerivedVersionReachesEveryItem() async throws {
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":[{"u":"/thumb.php?src=photos/a.jpg&w=200","k":"img","#
            + #""w":200,"h":150,"g":1},{"u":"/thumb.php?src=photos/a.jpg&w=400","k":"img","w":400,"h":300,"g":2}]}"#,
            frame: FrameInfo(frameURL: Self.page, isMainFrame: true, origin: nil, pageURL: Self.page, pageTitle: nil))
        let before = await ingestor.snapshot().items
        XCTAssertEqual(before.count, 2)
        let shared = "https://example.com/photos/a.jpg"
        XCTAssertTrue(before.allSatisfy { $0.variants.contains { $0.id == shared && $0.isDerived } })
        await ingestor.apply(probe: ProbeResult(format: .jpeg, pixelSize: PixelSize(width: 2000, height: 1500)), itemID: before[0].id,
                             variantID: shared)
        for item in await ingestor.snapshot().items {
            let variant = try XCTUnwrap(item.variants.first { $0.id == shared })
            XCTAssertEqual(variant.pixelSize, PixelSize(width: 2000, height: 1500), item.id)
            XCTAssertEqual(item.bestID, shared, item.id)
        }
    }
}

/// Answers 429 to a "twice-" address twice and to an "always-" address every time; otherwise a 640 × 480 JPEG.
final class RecoveringProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    static func requests(for name: String) -> Int { lock.withLock { counts[name] ?? 0 } }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let name = request.url?.lastPathComponent ?? ""
        let count = Self.lock.withLock {
            Self.counts[name, default: 0] += 1
            return Self.counts[name] ?? 0
        }
        if name.hasPrefix("always") || name.hasPrefix("twice") && count <= 2 {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1",
                                                                  headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("recover-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = ConversionTests.gradient(width: 640, height: 480, alpha: false)
            .flatMap { try? ImageWriter.write($0, type: "public.jpeg", to: file) }.flatMap { try? Data(contentsOf: file) } ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "image/jpeg", "Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// B21-1, S21-2: a video whose other source was busy at its check is never saved smaller as done, whichever source is the
/// larger: the item waits for a retry (D-148 (2)).
final class BusyVideoSourceTests: XCTestCase {
    static func clip(width: Int, height: Int) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        for frame in 0 ..< 3 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return try Data(contentsOf: url)
    }

    func testAVideoWithASourceBusyAtItsCheckWaitsForARetry() async throws {
        VideoProtocol.files = ["/busyv-1080.mp4": try await Self.clip(width: 1920, height: 1080),
                               "/v-720.mp4": try await Self.clip(width: 1280, height: 720)]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("R21-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ingestor = ExtractionIngestor(interval: .milliseconds(1))
        let page = URL(string: "https://example.com/post/")!
        let items = #"{"u":"/v-720.mp4","k":"video","w":1280,"h":720,"g":1},{"u":"/busyv-1080.mp4","k":"video","g":1}"#
        await ingestor.ingest(json: #"{"v":1,"page":"https://example.com/post/","items":["# + items + "]}",
                              frame: FrameInfo(frameURL: page, isMainFrame: true, origin: nil, pageURL: page, pageTitle: nil))
        let found = await ingestor.snapshot().items
        let item = try XCTUnwrap(found.first)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VideoProtocol.self]
        let pipeline = SavePipeline(gate: NetworkGate(configuration: config), converter: MediaConverter(ffmpeg: nil),
                                    index: FingerprintIndex(storeURL: nil), workDirectory: root.appendingPathComponent(".work"),
                                    engine: nil)
        let outcomes = await pipeline.save([item], target: SaveTarget(folder: root, layout: .plain, autoSubfolders: false),
                                           settings: SaveSettings(), context: SaveContext()) { _ in }
        XCTAssertNil(outcomes[item.id]?.url, "\(String(describing: outcomes[item.id]))")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".mp4") }, [])
    }
}

/// Serves `files`; a name starting with "busyv" refuses a check (a Range request) for a while and serves the whole file.
final class VideoProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var files: [String: Data] = [:]
    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let range = request.value(forHTTPHeaderField: "Range") != nil
        guard let data = Self.files[path], !(range && path.contains("busyv")) else {
            let status = Self.files[path] == nil ? 404 : 429
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                                                  headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "video/mp4", "Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
