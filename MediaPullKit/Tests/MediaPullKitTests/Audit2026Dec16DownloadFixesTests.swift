import CoreGraphics
import Foundation
import ImageIO
@testable import MediaPullCore
@testable import MediaPullEngines
@testable import MediaPullLibrary
@testable import MediaPullMedia
import UniformTypeIdentifiers
import XCTest

/// Open download Minors after 1.9.2: I19-1, I20-2, I20-3, I20-4, I16-3, I16-4, A14-3 and I14-2.
final class Audit2026Dec16DownloadFixesTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("downloads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func folder(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: I19-1

    /// An account that renamed itself keeps its folder and that folder's memory: found by the id its new name has now.
    func testARenamedAccountFindsItsFolderByItsID() {
        var record = AccountFolderRecord(account: "alice", folder: root.appendingPathComponent("lib/alice"))
        record.userID = "50"
        let cases: [(account: String, userID: String?, belongs: Bool)] = [
            ("alice", nil, true),
            ("Alice", "99", true), // the name still finds it; the pull refuses it by its id
            ("alice2", "50", true),
            ("alice2", nil, false),
            ("alice2", "", false),
            ("alice2", "99", false),
        ]
        for (account, userID, belongs) in cases {
            XCTAssertEqual(record.belongs(to: account, userID: userID), belongs, "\(account) \(userID ?? "nil")")
        }
        var unknown = record
        unknown.userID = nil
        XCTAssertFalse(unknown.belongs(to: "alice2", userID: nil), "a folder with no id is found by its name only")

        let library = root.appendingPathComponent("lib")
        let records = [record]
        XCTAssertEqual(AccountFolderStore.remembered(of: "alice2", userID: "50", around: library, in: records)?.id, record.id)
        XCTAssertEqual(AccountFolderStore.remembered(of: "alice2", userID: "50", around: library.appendingPathComponent("alice/posts"),
                                                     in: records)?.id, record.id)
        XCTAssertNil(AccountFolderStore.remembered(of: "alice2", userID: nil, around: library, in: records))
        XCTAssertNil(AccountFolderStore.remembered(of: "alice2", userID: "99", around: library, in: records))
        XCTAssertEqual(AccountFolderStore.remembered(of: "alice", userID: nil, around: library, in: records)?.id, record.id)
        // I21-3: the account's own folder, known by its id, comes before an earlier holder's of the name updated later.
        var earlier = AccountFolderRecord(account: "alice2", folder: library.appendingPathComponent("alice2"))
        earlier.userID = "70"
        earlier.lastUpdate = Date()
        XCTAssertEqual(AccountFolderStore.remembered(of: "alice2", userID: "50", around: library, in: [earlier, record])?.id, record.id)
    }

    /// The store gives the folder's own record to the new name, never a second, empty one; under the folder's own name its
    /// record comes first, so a name taken by someone else is still refused by the folder's id.
    func testTheStoreKeepsOneRecordForARenamedAccount() async throws {
        let store = AccountFolderStore(folder: root.appendingPathComponent("records"))
        let alice = try folder("lib/alice")
        let record = await store.record(account: "alice", folder: alice)
        await store.update(record.id, userID: "50")
        await store.addKeys(["ig:1", "ig:2"], to: record.id)

        let renamed = await store.record(account: "alice2", folder: alice, userID: "50")
        XCTAssertEqual(renamed.id, record.id)
        XCTAssertEqual(renamed.keys, ["ig:1", "ig:2"], "posts deleted from the folder on purpose stay deleted")
        let count = await store.all().count
        XCTAssertEqual(count, 1)

        let taken = await store.record(account: "alice", folder: alice, userID: "99")
        XCTAssertEqual(taken.id, record.id)
        XCTAssertEqual(taken.userID, "50", "the folder keeps its id, which the pull compares with the name's")

        // Without the id, as before: a record of its own for the new name.
        let other = await store.record(account: "alice2", folder: alice)
        XCTAssertNotEqual(other.id, record.id)
    }

    // MARK: I20-3

    /// Sign-in cookies are taken by the site's own domain, then the typed address's.
    func testSignInCookiesComeFromTheSitesDomain() throws {
        let cases: [(address: String, site: [String?], domains: [String])] = [
            ("https://twitter.com/someone/status/1", [".x.com", "x.com"], ["x.com", "twitter.com"]),
            ("https://youtu.be/abc", ["www.youtube.com"], ["youtube.com", "youtu.be"]),
            ("https://www.pixiv.net/en/users/1", [nil, "www.pixiv.net"], ["pixiv.net"]),
            ("https://mastodon.social/@a", ["", "mastodon.social"], ["mastodon.social"]),
            ("https://example.com/page", [], ["example.com"]),
            // B21-3: a page handed to Instagram never takes the browser's Instagram sign-in.
            ("https://blog.example.com/post", ["www.instagram.com"], ["example.com"]),
        ]
        for (address, site, domains) in cases {
            XCTAssertEqual(CookieDomains.domains(address: try XCTUnwrap(URL(string: address)), site: site), domains, address)
        }
        let site = SiteInfo(category: "twitter", subcategory: "tweet", root: URL(string: "https://x.com"), cookiesDomain: ".x.com")
        XCTAssertEqual(site.cookieDomains(for: try XCTUnwrap(URL(string: "https://twitter.com/a/status/1"))), ["x.com", "twitter.com"])

        let event = try XCTUnwrap(BridgeEvent.decode(#"""
            {"type":"supports","url":"https://twitter.com/a","supported":true,"category":"twitter","subcategory":"user",
            "basecategory":"","root":"https://x.com","cookies_domain":".x.com","choices":[],"defaults":[]}
            """#.replacingOccurrences(of: "\n", with: "")))
        guard case let .supports(parsed) = event else { return XCTFail("\(event)") }
        XCTAssertEqual(parsed?.cookiesDomain, ".x.com")
    }

    // MARK: I20-2

    func testItemRangesAreCheckedBeforeTheEngineGetsThem() {
        let gallery: [(String, ItemRange.Reading)] = [
            ("", .all), ("  ", .all),
            ("1-50", .range("1-50")), (" 1 - 5 ", .range("1-5")), ("5", .range("5")), ("20-", .range("20-")),
            ("-10", .range("-10")), ("1-3, 7-9", .range("1-3,7-9")), ("2,4,6", .range("2,4,6")),
            ("1:24:3", .range("1:24:3")), ("::2", .range("::2")), (":5", .range(":5")), ("3:", .range("3:")),
            ("abc", .notARange), ("50-1", .notARange), ("5:1", .notARange), ("3:3", .notARange), ("0-5", .notARange),
            ("0", .notARange), ("1..5", .notARange), ("1-2-3", .notARange), ("1,,2", .notARange), (",", .notARange),
            ("-", .notARange), (":", .notARange), ("+5", .notARange), ("1e3", .notARange), ("1 2", .notARange),
            ("١-٢", .notARange), ("1:5:0", .notARange), ("1:2:3:4", .notARange), ("99999999999999999999", .notARange),
        ]
        for (text, reading) in gallery {
            XCTAssertEqual(ItemRange.read(text, for: .gallery), reading, "gallery \(text)")
        }
        let video: [(String, ItemRange.Reading)] = [
            ("", .all), ("1-20", .range("1-20")), ("1-3, 7", .range("1-3,7")), ("5-", .range("5-")),
            ("-10", .notARange), ("1:10", .notARange), ("20-1", .notARange), ("x", .notARange),
        ]
        for (text, reading) in video {
            XCTAssertEqual(ItemRange.read(text, for: .video), reading, "video \(text)")
        }
        XCTAssertNil(ItemRange.Reading.notARange.value)
        XCTAssertNil(ItemRange.Reading.all.value)
        XCTAssertEqual(ItemRange.Reading.range("1-5").value, "1-5")
    }

    // MARK: I20-4

    func testAVideoDateWindowIsOrderedWhicheverWayItWasPicked() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let early = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14
        let late = Date(timeIntervalSince1970: 1_720_000_000) // 2024-07-03
        XCTAssertEqual(VideoDates.window(early, late, timeZone: utc).after, "20231114")
        XCTAssertEqual(VideoDates.window(early, late, timeZone: utc).before, "20240703")
        XCTAssertEqual(VideoDates.window(late, early, timeZone: utc).after, "20231114", "From after To is the same window")
        XCTAssertEqual(VideoDates.window(late, early, timeZone: utc).before, "20240703")
        XCTAssertEqual(VideoDates.window(early, early, timeZone: utc).after, "20231114")
    }

    // MARK: I16-3

    func testAudioOnlyIsOfferedOnlyWithAnAudioTrackOfItsOwn() {
        let video = VideoFormatInfo(id: "v", ext: "mp4", height: 720, vcodec: "avc1.64001f", acodec: "none")
        let muxed = VideoFormatInfo(id: "m", ext: "mp4", height: 360, vcodec: "avc1.42001e", acodec: "mp4a.40.2")
        let aac = VideoFormatInfo(id: "a", ext: "m4a", vcodec: "none", acodec: "mp4a.40.2")
        let opus = VideoFormatInfo(id: "o", ext: "webm", vcodec: "none", acodec: "opus")
        let locked = VideoFormatInfo(id: "d", ext: "m4a", vcodec: "none", acodec: "mp4a.40.2", drm: true)
        let cases: [([VideoFormatInfo], Bool)] = [
            ([video, aac], true), ([muxed], false), ([video, opus], false), ([video, locked], false), ([aac], true),
        ]
        for (formats, offered) in cases {
            XCTAssertEqual(VideoDownloadFormat.audioM4A.isOffered(in: formats), offered, formats.map(\.id).joined())
        }
        XCTAssertTrue(VideoDownloadFormat.bestMP4.isOffered(in: [muxed]))
        XCTAssertFalse(VideoDownloadFormat.bestMP4.isOffered(in: [aac]), "a video choice still needs a video")
        XCTAssertFalse(VideoDownloadFormat.webm.isOffered(in: [video, aac]))
    }

    // MARK: A14-3, I14-2

    func picture(_ url: URL, red: CGFloat) {
        let context = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for x in 0 ..< 32 {
            context.setFillColor(red: red, green: CGFloat(x) / 32, blue: 0.4, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: 24))
        }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
    }

    func placeOnly(_ url: URL, post: String, num: Int) throws {
        let json: [String: Any] = ["category": "instagram", "subcategory": "posts", "username": "alice", "post_id": post, "num": num]
        try JSONSerialization.data(withJSONObject: json).write(to: Sidecar.sidecarURL(for: url))
    }

    /// A file known only by its place, rated since, is the same picture as a download of its item: that download is
    /// dropped. Another picture now at its place (the post changed) is not.
    func testAPlaceOnlyFileRatedSinceStandsForItsPicture() throws {
        let account = try folder("alice")
        let held = account.appendingPathComponent("2019-05-01_old_name.jpg")
        picture(held, red: 0.9)
        try placeOnly(held, post: "300", num: 2)
        let original = try folder("staging").appendingPathComponent("download.jpg")
        try FileManager.default.copyItem(at: held, to: original)
        // Rated in place, as MediaPull does (D-125): the checksum changes, the picture does not.
        let rated = account.appendingPathComponent(".rated.jpg")
        try MetadataWriter.writeCopy(of: held, setting: MetadataValues(fields: [.rating], rating: 4), to: rated)
        try FileManager.default.removeItem(at: held)
        try FileManager.default.moveItem(at: rated, to: held)
        XCTAssertNotEqual(try Data(contentsOf: held), try Data(contentsOf: original), "a checksum no longer finds it")

        let index = AccountFolders.index(account)
        XCTAssertEqual(index.placeFiles["300"]?.map(\.lastPathComponent), ["2019-05-01_old_name.jpg"])
        XCTAssertEqual(AccountFolders.heldByPlace(post: "300", staged: original, in: index)?.lastPathComponent,
                       "2019-05-01_old_name.jpg")

        // Another item now at that place (the owner removed one before it) is another picture: saved.
        let another = root.appendingPathComponent("staging/another.jpg")
        picture(another, red: 0.1)
        XCTAssertNil(AccountFolders.heldByPlace(post: "300", staged: another, in: index))
        // Another post's download is never compared with it.
        XCTAssertNil(AccountFolders.heldByPlace(post: "301", staged: original, in: index))

        // A file with a media id is known by that, never listed by its place.
        let known = account.appendingPathComponent("2019-05-01_known.jpg")
        picture(known, red: 0.5)
        let json: [String: Any] = ["category": "instagram", "subcategory": "posts", "username": "alice", "post_id": "302", "num": 1,
                                   "media_id": "3021"]
        try JSONSerialization.data(withJSONObject: json).write(to: Sidecar.sidecarURL(for: known))
        XCTAssertNil(AccountFolders.index(account).placeFiles["302"])
    }
}
