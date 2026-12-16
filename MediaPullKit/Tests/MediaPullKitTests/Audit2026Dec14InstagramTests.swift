import Foundation
@testable import MediaPullCore
@testable import MediaPullEngines
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullNet
import XCTest

/// Audit 2026-12-14 (D-135). I-M2: re-fetching a scanned Instagram item picks it by media id, never by its place. I-M1: a
/// highlight's item reaches its highlight folder even when its story was saved. I-M3: stories and highlights are not posts.
final class Audit2026Dec14InstagramTests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec14-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// A stand-in bridge that lists a highlight the way the engine does without covers (items 11 and 12, numbered 1
    /// and 2) and applies the request's filter as the engine's image-filter does: a Python expression over each file.
    private let standIn = #"""
    json, os, sys = __import__("json"), __import__("os"), __import__("sys")
    request = json.loads(sys.stdin.read() or "{}")
    seq = 0
    def emit(kind, **fields):
        global seq
        seq += 1
        sys.stdout.write(json.dumps({"v": 1, "seq": seq, "type": kind, **fields}) + "\n")
        sys.stdout.flush()
    emit("hello", python=sys.version.split()[0], protocol=1)
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "asked.json"), "w") as handle:
        json.dump(request, handle)
    for num, media_id in ((1, "11"), (2, "12")):
        kwdict = {"num": num, "media_id": media_id, "category": "instagram", "subcategory": "highlights"}
        if request.get("filter") and not eval(request["filter"], {}, kwdict):
            continue
        path = os.path.join(request["staging"], media_id + ".jpg")
        with open(path, "w") as handle:
            handle.write(media_id)
        emit("file", key="ig:" + media_id, path=path, bytes=2, subcategory="highlights", meta={"num": num})
    emit("done", status="completed", counts={})
    """#

    func testAHighlightItemScannedWithItsCoverIsFetchedByMediaID() async throws {
        let python = TestEngines.cache.appendingPathComponent("engines/python/bin/python3")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: python.path),
                          "Engines are not installed; run scripts/fetch-engines.sh")
        let bridge = try folder()
        try Data(standIn.utf8).write(to: bridge.appendingPathComponent("mediapull_bridge.py"))
        let work = try folder()
        let paths = EnginePaths(python: python, bridgeDirectory: bridge, baselineSitePackages: bridge, helpers: bridge, support: work)
        let fetcher = BridgeEngineFetcher(client: BridgeClient(paths: paths), video: .highestCompatible, userAgent: nil,
                                          cookies: { _ in [] })

        // The scan listed the highlight with its cover first, so item 11 was number 2 there.
        var context = EngineContext(key: "ig:11", category: "instagram", subcategory: "highlights")
        context.postURL = URL(string: "https://www.instagram.com/stories/highlights/1799/")
        context.num = 2
        let url = try XCTUnwrap(URL(string: "https://scontent.cdninstagram.com/v/a.jpg"))
        let variant = MediaVariant(id: url.absoluteString, url: url, format: .jpeg, origin: .img)
        let item = MediaItem(id: "ig:11", kind: .image, variants: [variant],
                             source: .engine(context), discoveryIndex: 0, group: "g", groupTitle: "t")
        let file = try await fetcher.fetch(item, variant: nil, workDirectory: work) { _ in }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "11", "the item's own file, not the one now at its number")
        let asked = try JSONSerialization.jsonObject(with: Data(contentsOf: bridge.appendingPathComponent("asked.json"))) as? [String: Any]
        XCTAssertEqual(asked?["filter"] as? String, "str(media_id) == '11'")

        // A file that is gone (an expired story) is reported, never replaced by whichever file is left.
        context.key = "ig:99"
        let gone = MediaItem(id: "ig:99", kind: .image, variants: item.variants, source: .engine(context), discoveryIndex: 0,
                             group: "g", groupTitle: "t")
        do {
            _ = try await fetcher.fetch(gone, variant: nil, workDirectory: work) { _ in }
            XCTFail("another item's file was taken")
        } catch {}

        // A cover is only listed when highlights are asked for, so its re-fetch asks for them.
        context.key = "ig:1799_cover"
        let cover = MediaItem(id: "ig:1799_cover", kind: .image, variants: item.variants, source: .engine(context), discoveryIndex: 0,
                              group: "g", groupTitle: "t")
        _ = try? await fetcher.fetch(cover, variant: nil, workDirectory: work) { _ in }
        let coverRequest = try Data(contentsOf: bridge.appendingPathComponent("asked.json"))
        let coverAsked = try JSONSerialization.jsonObject(with: coverRequest) as? [String: Any]
        XCTAssertEqual(coverAsked?["include"] as? [String], ["highlights"])
        XCTAssertEqual(coverAsked?["filter"] as? String, "str(media_id) == '1799_cover'")
    }

    func testOnlyPlainMediaIDsGoIntoTheFilter() {
        XCTAssertEqual(BridgeEngineFetcher.instagramMediaID("ig:3512345678901234567"), "3512345678901234567")
        XCTAssertEqual(BridgeEngineFetcher.instagramMediaID("ig:1799_cover"), "1799_cover")
        XCTAssertNil(BridgeEngineFetcher.instagramMediaID("ig:1' or True or '"))
        XCTAssertNil(BridgeEngineFetcher.instagramMediaID("igp:3001:2"))
        XCTAssertNil(BridgeEngineFetcher.instagramMediaID("ig:"))
    }

    private func storyContext(_ subcategory: String, key: String, post: String) -> EngineContext {
        var context = EngineContext(key: key, category: "instagram", subcategory: subcategory)
        context.username = "acct"
        context.postID = post
        context.mediaID = "3512345678901234567"
        context.num = 1
        context.count = 4
        context.date = Date(timeIntervalSince1970: 1_763_000_000)
        if subcategory == "highlights" { context.highlightTitle = "Trips" }
        return context
    }

    func testAHighlightItemSavedAsAStoryFirstStillReachesItsHighlightFolder() async throws {
        let root = try folder()
        let image = try XCTUnwrap(ConversionTests.gradient(width: 80, height: 60, alpha: false))
        let source = root.appendingPathComponent("source.jpg")
        try ImageWriter.write(image, type: "public.jpeg", to: source)
        let pipeline = SavePipeline(gate: NetworkGate(), converter: MediaConverter(ffmpeg: nil), index: FingerprintIndex(storeURL: nil),
                                    workDirectory: root.appendingPathComponent(".work"), engine: nil)
        let target = SaveTarget(folder: root, layout: .archive, autoSubfolders: true, accountUsername: "acct")
        func save(_ context: EngineContext) async throws -> SaveOutcome {
            let staged = root.appendingPathComponent(UUID().uuidString + ".jpg")
            try FileManager.default.copyItem(at: source, to: staged)
            let item = EngineItemInput(context: context, kind: .image, engineURL: "https://example.invalid/a.jpg", thumbURL: nil, width: 80,
                                       height: 60, isDash: false, fallbackURL: nil).makeItem(discoveryIndex: 0)
            return await pipeline.saveStaged(staged, item: item, target: target, settings: SaveSettings(), index: 1).0
        }
        let story = try await save(storyContext("stories", key: "ig:3512345678901234567", post: "500"))
        XCTAssertEqual(story.url?.deletingLastPathComponent().lastPathComponent, "stories")
        let highlight = try await save(storyContext("highlights", key: "igh:1799:3512345678901234567", post: "1799"))
        guard case let .saved(url) = highlight else { return XCTFail("the highlight's item was not saved: \(highlight)") }
        XCTAssertEqual(url.deletingLastPathComponent().pathComponents.suffix(2), ["highlights", "Trips"])
        // A second save of the same highlight item is a copy it already has.
        guard case .duplicate = try await save(storyContext("highlights", key: "igh:1799:3512345678901234567", post: "1799")) else {
            return XCTFail("saved twice into its highlight folder")
        }
        // The folder now knows the highlight item as itself, so an Update does not fetch it again.
        let identities = AccountFolders.index(root.appendingPathComponent("acct")).identities
        XCTAssertTrue(identities.contains("igh:1799:3512345678901234567"), "\(identities)")
    }

    func testDeletedMediaKeepsItsHighlightItemsDeleted() {
        let recorded = Set(["ig:1", "ig:2", "ig:9_cover", "igp:5:1"])
        XCTAssertEqual(InstagramIdentity.deletedHighlightKeys(recorded, present: ["ig:2"]), ["igh:*:1"])
        XCTAssertEqual(InstagramIdentity.mediaID(ofKey: "igh:1799:42"), "42")
        XCTAssertEqual(InstagramIdentity.mediaID(ofKey: "ig:42"), "42")
        XCTAssertEqual(BridgeEngineFetcher.instagramMediaID("igh:1799:42"), "42")
    }

    func testStoriesAndHighlightsAreNotPosts() {
        let post = SourceInfo(category: "instagram", subcategory: "posts", username: "acct", postID: "3001", num: 2, count: 3)
        XCTAssertNotNil(post.postKey)
        XCTAssertEqual(post.postPlace, "2 of 3")
        for part in ["stories", "stories-tray", "highlights"] {
            let tray = SourceInfo(category: "instagram", subcategory: part, username: "acct", postID: "500", num: 2, count: 9)
            XCTAssertNil(tray.postKey, part)
            XCTAssertNil(tray.postPlace, part)
        }
        func entry(_ name: String, _ part: String, day: Double) -> MediaEntry {
            MediaEntry(url: URL(fileURLWithPath: "/acct/\(part)/\(name)"), size: 1, created: nil, modified: .distantPast, format: .jpeg,
                       source: SourceInfo(category: "instagram", subcategory: part, username: "acct", postID: "500",
                                          date: Date(timeIntervalSince1970: day * 86400), num: 1, count: 3))
        }
        let a = entry("a.jpg", "stories", day: 1), b = entry("b.jpg", "stories", day: 90)
        let sorted = PostGroups.keepTogether([a, b], assignment: [a.path: [["January"]], b.path: [["April"]]], byMajority: false)
        XCTAssertEqual(sorted.posts, 0)
        XCTAssertEqual(sorted.assignment[b.path], [["April"]], "each story goes where its own date says")
    }
}
