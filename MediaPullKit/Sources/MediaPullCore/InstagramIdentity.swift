import Foundation

/// Which Instagram item a file in a folder is, in the forms the bridge knows (D-79): `ig:<media_id>` (the engine's own key),
/// `igh:<highlight>:<media_id>` for a highlight's file (D-135) and, for a post's file, `igp:<post_id>:<num>`, held back as
/// `igpost:<post_id>:<num>` when the file also has a media id (D-148; never sent, see `sendable`). A file is recognised
/// from its name when MediaPull named it, and from its metadata file otherwise, so a folder MediaPull has no record of is
/// still understood.
public enum InstagramIdentity {
    /// The identities of one file. `metadata` is its metadata file, when there is one and the name did not say enough.
    public static func identities(fileName: String, metadata: [String: Any]? = nil) -> Set<String> {
        var out = Set<String>()
        let stem = Self.stemWithoutNumbering((fileName as NSString).deletingPathExtension)
        if let code = archiveCode(stem) {
            out.formUnion(mediaIdentities(code: code))
        } else {
            for code in plainCodes(stem) {
                out.formUnion(mediaIdentities(code: code))
            }
        }
        if let metadata, (metadata["category"] as? String) == "instagram" {
            let media = string(metadata["media_id"])
            if let media { out.insert("ig:\(media)") }
            let subcategory = metadata["subcategory"] as? String
            // D-135: a highlight's item is also known as itself, as the bridge keys it.
            if let media, !media.hasSuffix("_cover"), ["highlights", "highlight", "highlights-covers"].contains(subcategory),
               let highlight = string(metadata["post_id"])
            {
                out.insert(highlightKey(highlight: highlight, media: media))
            }
            // A post's place names a file only when nothing else does: a carousel's items move when one is removed or the
            // post is reordered, so a file with a media id is known by that alone and marks only its own place as held
            // (`igpost:<post>:<num>`, D-148 (1)).
            if positionalSubcategories.contains(subcategory ?? ""), let post = string(metadata["post_id"]),
               let num = metadata["num"] as? Int
            {
                out.insert(media != nil ? heldPlace(post: post, num: num) : "igp:\(post):\(num)")
            }
        }
        return out
    }

    /// Parts whose files have a place in a post: the bridge's `POSITIONAL_SUBCATEGORIES`, kept the same (B12-3).
    static let positionalSubcategories: Set<String> = ["posts", "post", "reels", "reel", "tagged", "reposts", "user"]

    /// A place in a post that a file with a media id holds now (`igpost:<post id>:<num>`). Never a bridge key.
    public static func heldPlace(post: String, num: Int) -> String { "igpost:\(post):\(num)" }

    /// The remembered keys to send for a folder (D-148, replacing D-144 (3) to D-147 (3) on places): a remembered place
    /// `igp:<post>:<num>` is sent unless a file the folder holds now, known by its media id, has that place; items move in
    /// a post, so that file's media id says which item it is, and the place no longer does.
    public static func sendable(recorded: Set<String>, present: Set<String>) -> Set<String> {
        recorded.filter { key in
            guard key.hasPrefix("igp:") else { return !key.hasPrefix("igpost:") }
            return !present.contains("igpost:" + key.dropFirst(4))
        }
    }

    /// The identities of a file in an account folder: its metadata's, and its name's when the metadata names no media (a
    /// file saved before 1.8). A media id read from a name is added but never stands for the file's place: a custom name
    /// template can put another id there (audit 2026-12-16-12, I12-2).
    public static func fileIdentities(fileName: String, metadata: [String: Any]?) -> Set<String> {
        guard let metadata, (metadata["category"] as? String) == "instagram" else { return identities(fileName: fileName) }
        let out = identities(fileName: "", metadata: metadata)
        guard metadata["media_id"] == nil else { return out }
        return out.union(identities(fileName: fileName))
    }

    /// The key of a highlight's item (D-135): `igh:<highlight id>:<media id>`.
    public static func highlightKey(highlight: String, media: String) -> String {
        "igh:\(highlight):\(media)"
    }

    /// The media id of an item's key, `ig:<media id>` or `igh:<highlight id>:<media id>`.
    public static func mediaID(ofKey key: String) -> String? {
        if key.hasPrefix("igh:") { return key.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) }
        if key.hasPrefix("ig:") { return String(key.dropFirst(3)) }
        return nil
    }

    /// Every highlight item of a media id in `keys` (`ig:<media id>` or `igh:<highlight id>:<media id>`) that no file in
    /// the folder holds now: a media the person deleted stays out as a highlight item too, whichever folder or highlight
    /// it was saved in (D-141, replacing D-137 (8)). Every file of a media holds `ig:<media id>`, so that is the test.
    public static func deletedHighlightKeys(_ keys: Set<String>, present: Set<String>) -> Set<String> {
        var out = Set<String>()
        for key in keys {
            guard let media = mediaID(ofKey: key), !media.isEmpty, !media.hasSuffix("_cover"),
                  !present.contains("ig:\(media)") else { continue }
            out.insert("igh:*:\(media)")
        }
        return out
    }

    /// "name 2" (a collision number) is the same item as "name".
    static func stemWithoutNumbering(_ stem: String) -> String {
        guard let range = stem.range(of: #" \d+$"#, options: .regularExpression) else { return stem }
        return String(stem[..<range.lowerBound])
    }

    /// `YYYY-MM-DD_HHMMSS_<code>_<NN>`, the archive name of an Instagram file (Naming.archiveEngine).
    static func archiveCode(_ stem: String) -> String? {
        guard let match = stem.range(of: #"^\d{4}-\d{2}-\d{2}_\d{6}_(.+)_\d{2,}$"#, options: .regularExpression) else { return nil }
        let body = stem[match]
        let afterDate = body.dropFirst(18)
        guard let last = afterDate.lastIndex(of: "_") else { return nil }
        let code = String(afterDate[..<last])
        return code.isEmpty || code == "avatar" ? nil : code
    }

    /// `<username>_<code>_<NN>`, the Plain name of an Instagram file; usernames and codes can both hold "_", so every
    /// split is tried and only codes that decode to a plausible media id are kept.
    static func plainCodes(_ stem: String) -> [String] {
        guard let last = stem.lastIndex(of: "_"), stem[stem.index(after: last)...].allSatisfy(\.isNumber),
              stem.distance(from: last, to: stem.endIndex) >= 3 else { return [] }
        let rest = stem[..<last]
        var codes: [String] = []
        var index = rest.startIndex
        while let underscore = rest[index...].firstIndex(of: "_") {
            let code = String(rest[rest.index(after: underscore)...])
            if let id = InstagramIDs.id(fromShortcode: code), let value = UInt64(id), value >= 100_000_000_000_000 {
                codes.append(code)
            }
            index = rest.index(after: underscore)
        }
        return codes
    }

    /// A media's code is its id in Instagram's base-64 alphabet; a numeric code is the id itself.
    static func mediaIdentities(code: String) -> Set<String> {
        var out = Set<String>()
        if code.allSatisfy(\.isNumber) { out.insert("ig:\(code)") }
        if let id = InstagramIDs.id(fromShortcode: code) { out.insert("ig:\(id)") }
        return out
    }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}
