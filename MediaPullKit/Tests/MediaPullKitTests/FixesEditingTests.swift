import CoreGraphics
import Foundation
import ImageIO
@testable import MediaPullAnalysis
@testable import MediaPullCore
@testable import MediaPullDevices
@testable import MediaPullEngines
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullStore
import SwiftData
import XCTest

/// Open Minors after 1.9.2 (editing, map, analysis and devices), each with the ordinary case it must not break.
final class FixesEditingTests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fixedit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // MARK: E18-1: frames of 10 ms or less play for 100 ms, as in browsers

    private func animation(_ delays: [Double], in root: URL) throws -> URL {
        let frames = try delays.enumerated().map { index, delay in
            let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(red: Double(index) / 4, green: 0.5, blue: 1 - Double(index) / 4, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
            return ImageConversion.Frame(image: try XCTUnwrap(context.makeImage()), delay: delay)
        }
        let source = root.appendingPathComponent("animated.png")
        try ImageConversion.writeAnimated(frames, plays: 0, as: .png, to: source)
        return source
    }

    func testFramesOfTenMillisecondsOrLessAreReadAsATenthOfASecond() throws {
        let root = try folder()
        let source = try animation([0.01, 0.005, 0, 0.011, 0.02, 0.05], in: root)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let read = (0 ..< CGImageSourceGetCount(image)).map { ImageConversion.delay(image, $0) }
        for (index, (got, wanted)) in zip(read, [0.1, 0.1, 0.1, 0.011, 0.02, 0.05]).enumerated() {
            XCTAssertEqual(got, wanted, accuracy: 0.0005, "frame \(index): \(read)")
        }
    }

    func testShortFramesPlayForATenthOfASecondAsGIFAndMP4() async throws {
        let tools = TestEngines.ffmpegFolder
        let ffmpeg = FFmpeg(ffmpeg: tools.appendingPathComponent("ffmpeg"), ffprobe: tools.appendingPathComponent("ffprobe"))
        try XCTSkipUnless(ffmpeg.isAvailable, "ffmpeg is not built")
        let root = try folder()
        let source = try animation([0.01, 0.05, 0.01, 0.02], in: root)
        var policy = ConversionPolicy()
        policy.animated = .gif
        let gif = try await MediaConverter(ffmpeg: ffmpeg).convert(source, policy: policy, layout: .archive,
                                                                   workDirectory: root.appendingPathComponent("gif"))
        XCTAssertEqual(gif.format, .gif)
        let written = try XCTUnwrap(CGImageSourceCreateWithURL(gif.url as CFURL, nil))
        let delays = (0 ..< CGImageSourceGetCount(written)).map { index -> Double in
            let properties = CGImageSourceCopyPropertiesAtIndex(written, index, nil) as? [CFString: Any]
            let frame = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            return (frame?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? -1
        }
        guard delays.count >= 4 else { return XCTFail("frames dropped: \(delays)") }
        for (index, wanted) in [0.1, 0.05, 0.1, 0.02].enumerated() {
            XCTAssertEqual(delays[index], wanted, accuracy: 0.011, "frame \(index): \(delays)")
        }

        policy.animated = .mp4
        let mp4 = try await MediaConverter(ffmpeg: ffmpeg).convert(source, policy: policy, layout: .archive,
                                                                   workDirectory: root.appendingPathComponent("mp4"))
        XCTAssertEqual(mp4.format, .mp4)
        let probed = try await ffmpeg.probe(mp4.url)
        let length = try XCTUnwrap(probed.duration)
        // 0.1 + 0.05 + 0.1 + 0.02 s; at the old 20 ms floor it was 0.19 s.
        XCTAssertEqual(length, 0.27, accuracy: 0.035, "MP4 length \(length)")
    }

    // MARK: E19-1: the timeline strip falls back to a coarser scale rather than stopping short

    func testATimelineThatNeedsTooManyBarsIsDrawnOneScaleCoarser() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))! }
        let cases: [(dated: [(String, Date)], wanted: Timeline.Scale, scale: Timeline.Scale, bars: Int)] = [
            // Thirty years of days (about 11,000) are drawn as months, from the first file's month to the last's.
            ([("a", day(1995, 1, 1)), ("b", day(2024, 12, 31))], .day, .month, 360),
            // An ordinary span stays at the scale chosen.
            ([("a", day(2024, 1, 1)), ("b", day(2024, 3, 1))], .day, .day, 61),
            ([("a", day(2024, 1, 1)), ("b", day(2024, 3, 1))], .year, .year, 1),
            // Exactly the most bars still fits.
            ([("a", day(2000, 1, 1)), ("b", calendar.date(byAdding: .day, value: Timeline.maxBars - 1, to: day(2000, 1, 1))!)],
             .day, .day, Timeline.maxBars),
            // A thousand years of months are drawn as years.
            ([("a", day(1024, 6, 1)), ("b", day(2024, 6, 1))], .month, .year, 1001),
        ]
        for (index, item) in cases.enumerated() {
            let dated = item.dated.map { (id: $0.0, date: $0.1) }
            let strip = Timeline.strip(dated, wanted: item.wanted, calendar: calendar)
            XCTAssertEqual(strip.scale, item.scale, "case \(index)")
            XCTAssertEqual(strip.buckets.count, item.bars, "case \(index)")
            XCTAssertEqual(Set(strip.buckets.flatMap(\.ids)), Set(dated.map(\.id)), "case \(index): every file is in the strip")
            XCTAssertEqual(Timeline.buckets(dated, scale: item.wanted, calendar: calendar).count, item.bars, "case \(index)")
        }
    }

    // MARK: Map areas across the date line (audit 2026-12-14-2)

    func testAreasAcrossTheDateLineHoldTheirPins() {
        let suva = MapClusters.Point(id: "Suva", latitude: -18.14, longitude: 178.44)
        let lau = MapClusters.Point(id: "Lau", latitude: -17.9, longitude: -178.8)
        let cairns = MapClusters.Point(id: "Cairns", latitude: -16.92, longitude: 145.77)
        let tahiti = MapClusters.Point(id: "Tahiti", latitude: -17.65, longitude: -149.4)
        let paris = MapClusters.Point(id: "Paris", latitude: 48.85, longitude: 2.35)
        let points = [suva, lau, cairns, tahiti, paris]
        func inside(_ area: MapClusters.Area) -> Set<String> {
            Set(points.filter { area.contains(latitude: $0.latitude, longitude: $0.longitude) }.map(\.id))
        }
        // Drawn from the left at 177.4 to the right at -178.4: MapKit gives both wrapped, so the west edge is the larger.
        let left = (x: 100.0, latitude: -19.0, longitude: 177.4), right = (x: 300.0, latitude: -16.0, longitude: -178.4)
        XCTAssertEqual(inside(MapClusters.Area.drawn(left, right)), ["Suva", "Lau"])
        XCTAssertEqual(inside(MapClusters.Area.drawn(right, left)), ["Suva", "Lau"], "drawn right to left")
        // An ordinary area, drawn either way.
        XCTAssertEqual(inside(MapClusters.Area.drawn((x: 0, latitude: 40, longitude: -5), (x: 50, latitude: 55, longitude: 10))), ["Paris"])
        XCTAssertEqual(inside(MapClusters.Area.drawn((x: 50, latitude: 55, longitude: 10), (x: 0, latitude: 40, longitude: -5))), ["Paris"])
        // An area as the map reports a region centred on 179.5: its east edge runs past 180.
        let shown = MapClusters.Area(south: -20.3, west: 176.7, north: -14.7, east: 182.3)
        XCTAssertEqual(Set(MapClusters.clusters(points, in: shown).flatMap(\.ids)), ["Suva", "Lau"])
        // One pin for both, drawn between them near the date line, never at their plain average near 0.
        let joined = MapClusters.clusters([suva, lau], in: shown, cells: 1)
        XCTAssertEqual(joined.count, 1)
        XCTAssertGreaterThan(abs(joined[0].longitude), 179, "\(joined)")
        XCTAssertLessThanOrEqual(abs(joined[0].longitude), 180)
        // The world, and a region wider than it, hold everything; an ordinary region holds only its own.
        XCTAssertEqual(inside(MapClusters.Area(south: -85, west: -180, north: 85, east: 180)), Set(points.map(\.id)))
        XCTAssertEqual(inside(MapClusters.Area(south: -85, west: -200, north: 85, east: 170)), Set(points.map(\.id)))
        XCTAssertEqual(inside(MapClusters.Area(south: 40, west: -10, north: 55, east: 20)), ["Paris"])
        XCTAssertEqual(MapClusters.clusters([paris], in: MapClusters.Area(south: 40, west: -10, north: 55, east: 20)).first?.longitude ?? 0,
                       2.35, accuracy: 1e-9)
    }

    // MARK: E16-1: a rename only by Unicode form keeps one analysis row

    func testARenameOnlyByUnicodeFormKeepsOneAnalysisRow() async throws {
        let decomposed = "/Pictures/Cafe\u{301}.jpg", composed = "/Pictures/Caf\u{E9}.jpg"
        XCTAssertFalse(decomposed.utf8.elementsEqual(composed.utf8))
        let store = try AnalysisStore.make(folder: nil)
        // A row written before paths were kept in one form, under the decomposed spelling.
        let context = ModelContext(store.modelContainer)
        context.insert(FilePathModel(path: decomposed, sha256: "a", size: 1, modified: Date(timeIntervalSince1970: 0)))
        try context.save()
        // The file renamed to the composed spelling, as a scan finds it.
        await store.setPath(composed, sha256: "a", size: 1, modified: Date(timeIntervalSince1970: 0))
        // Rows counted by their own spelling: Swift's dictionaries would take the two forms for one.
        func rows() throws -> [String] { try ModelContext(store.modelContainer).fetch(FetchDescriptor<FilePathModel>()).map(\.path) }
        var count = try rows().count
        XCTAssertEqual(count, 1, "one file, one row")
        await store.setPath(decomposed, sha256: "b", size: 2, modified: Date(timeIntervalSince1970: 1))
        count = try rows().count
        XCTAssertEqual(count, 1, "and back again")
        let states = await store.states(for: [composed])
        XCTAssertEqual(states[composed]?.sha256, "b")
        let all = await store.allPaths()
        XCTAssertEqual(all.count, 1)
        // Case is not folded: on a volume that tells case apart these are two files.
        await store.setPath("/Pictures/CAF\u{C9}.jpg", sha256: "c", size: 3, modified: Date(timeIntervalSince1970: 2))
        count = try rows().count
        XCTAssertEqual(count, 2)
        // Moving and forgetting find the row under either spelling.
        await store.movePaths([(from: decomposed, to: "/Pictures/Trip/Cafe\u{301}.jpg")])
        let moved = await store.states(for: ["/Pictures/Trip/Caf\u{E9}.jpg"])
        XCTAssertEqual(moved.count, 1)
        await store.forget(paths: ["/Pictures/Trip/Cafe\u{301}.jpg"])
        count = try rows().count
        XCTAssertEqual(count, 1)
    }

    // MARK: B19: device imports are not hashed

    func testImportRecordsKeepNoChecksumAndOldOnesStillRead() async throws {
        let root = try folder()
        let device = DeviceIdentity(name: "Card", serial: "volume:B19", vendorID: 0, productID: 0)
        let copy = root.appendingPathComponent("IMG_1.JPG")
        try Data("picture".utf8).write(to: copy)
        let index = ImportedIndex(folder: root.appendingPathComponent("records"), device: device)
        await index.record("n:img_1.jpg|7|-", placedAt: copy)
        await index.save()
        let stored = try XCTUnwrap(ImportedIndex.read(index.url))
        let placed = try XCTUnwrap(stored.placed?["n:img_1.jpg|7|-"])
        XCTAssertNil(placed.sha256, "nothing reads a checksum, so none is made")
        XCTAssertEqual(placed.size, 7)
        let text = try String(contentsOf: index.url, encoding: .utf8)
        XCTAssertFalse(text.contains("sha256"))
        // A record from before, with a checksum, still reads and still finds its copy.
        let old = """
        {"device":"Card","keys":["n:img_1.jpg|7|-"],"placed":{"n:img_1.jpg|7|-":{"reference":"\(placed.reference)","size":7,\
        "sha256":"00ff"}}}
        """
        try Data(old.utf8).write(to: index.url)
        let reread = try XCTUnwrap(ImportedIndex.read(index.url))
        XCTAssertEqual(reread.placed?["n:img_1.jpg|7|-"]?.sha256, "00ff")
        let again = ImportedIndex(folder: root.appendingPathComponent("records"), device: device)
        let found = await again.placedCopy(of: "n:img_1.jpg|7|-", in: root)
        XCTAssertEqual(found?.resolvingSymlinksInPath().path, copy.resolvingSymlinksInPath().path)
    }

    // MARK: E13-3: the nearest place, except a city's own parts

    func testThePlaceNameIsTheNearestPlaceUnlessItIsPartOfACity() throws {
        let table = """
        Paris\tÎle-de-France\tFrance\t48.8534\t2.3488\t2138551
        Paris 16 Passy\tÎle-de-France\tFrance\t48.8637\t2.2769\t149500
        Paris 01 Louvre\tÎle-de-France\tFrance\t48.8592\t2.3417\t15114
        Boulogne-Billancourt\tÎle-de-France\tFrance\t48.8355\t2.2413\t108782
        Versailles\tÎle-de-France\tFrance\t48.8049\t2.1204\t85416
        New York City\tNew York\tUnited States\t40.7143\t-74.0060\t8804190
        Jersey City\tNew Jersey\tUnited States\t40.7282\t-74.0776\t292449
        Big City\tNorth\tLand\t10.0000\t10.0000\t1000000
        Village\tNorth\tLand\t10.0000\t10.0900\t1200
        Town\tNorth\tLand\t10.1000\t10.0000\t20000
        San Francisco\tCalifornia\tUnited States\t37.7749\t-122.4194\t827526
        Chinatown\tCalifornia\tUnited States\t37.7941\t-122.4078\t100574
        Parkside\tCalifornia\tUnited States\t37.7509\t-122.4880\t30000
        """
        let url = try folder().appendingPathComponent("places.tsv")
        try table.write(to: url, atomically: true, encoding: .utf8)
        let geocoder = try XCTUnwrap(OfflineGeocoder(table: url))
        let cases: [(Double, Double, String?)] = [
            // Parts of a city are named by the city.
            (48.8584, 2.2945, "Paris"),
            (48.8606, 2.3376, "Paris"),
            // Places of their own are named, however near a larger one.
            (48.8355, 2.2413, "Boulogne-Billancourt"),
            (48.8049, 2.1204, "Versailles"),
            (40.7282, -74.0776, "Jersey City"),
            // The nearest place, not a larger one further away (the old lean took Big City for both).
            (10.0000, 10.0700, "Village"),
            (10.0800, 10.0000, "Town"),
            (10.0050, 10.0000, "Big City"),
            // A city centre with a large listed part: the city's reach covers the photo (E21-E1).
            (37.7880, -122.4075, "San Francisco"),
            (37.7520, -122.4860, "Parkside"),
            (0, 0, nil),
        ]
        for (lat, lon, expected) in cases {
            XCTAssertEqual(geocoder.place(latitude: lat, longitude: lon)?.city, expected, "\(lat), \(lon)")
        }
    }

    // MARK: E11-3: Sort by Date and Event say how many files were filed by their file date

    func testSortsByDateSayHowManyFilesWereFiledByTheirFileDate() {
        func entry(_ name: String, record: Bool = false, sourceDate: Bool = false) -> MediaEntry {
            var facts = MediaFacts()
            facts.captureDate = Date(timeIntervalSince1970: 1_700_000_000)
            return MediaEntry(url: URL(fileURLWithPath: "/p/\(name)"), size: 1, created: nil, modified: Date(), format: .jpeg,
                              source: sourceDate ? SourceInfo(date: Date(timeIntervalSince1970: 1_600_000_000)) : nil,
                              record: record ? AnalysisRecord(sha256: name, facts: facts) : nil)
        }
        let cases: [([MediaEntry], String?)] = [
            ([entry("a", record: true), entry("b", sourceDate: true)], nil),
            ([entry("a"), entry("b", record: true)], "1 file has no capture date yet and was sorted by file date."),
            ([entry("a"), entry("b"), entry("c", sourceDate: true)], "2 files have no capture date yet and were sorted by file date."),
            ([], nil),
        ]
        for (index, (items, note)) in cases.enumerated() {
            XCTAssertEqual(SortRules.fileDateNote(items), note, "case \(index)")
        }
    }
}
