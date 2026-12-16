import Foundation
import MediaPullCore
import MediaPullNet

/// Finds files with identical content in a folder. Only files of the same byte size are ever
/// hashed, and hashes are cached by path, size and modification date across launches.
public actor FingerprintIndex {
    struct Entry: Codable {
        var size: Int64
        var modified: Double
        var sha256: String
        /// For a file saved with other content than was downloaded (converted): the download's checksum. A re-encode is not
        /// byte-identical, so only this says a later save of the same download has nothing new to keep (S19-2).
        var original: String?
    }

    /// A scope's media files by size, so a save into a folder of thousands of files does not list it each time (S19-3).
    /// It holds while every folder listed keeps its modification date, for a minute at most: a change made outside
    /// MediaPull lists the scope again, and a missed one (a file rewritten in place, a FAT disk's two-second dates)
    /// can only save a second copy, never lose a file.
    struct Listing {
        var folder: String
        var recursive: Bool
        var bySize: [Int64: [String]]
        var folders: [String: Double]
        var made: Date
    }

    private var entries: [String: Entry] = [:]
    /// Paths by the checksum of the download they were converted from.
    private var converted: [String: Set<String>] = [:]
    private var listings: [String: Listing] = [:]
    /// How many times a scope was listed, for tests.
    private(set) var listed = 0
    private let storeURL: URL?
    private var dirty = false
    private var saveScheduled = false

    public init(storeURL: URL?) {
        self.storeURL = storeURL
        if let storeURL, let data = try? Data(contentsOf: storeURL),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        {
            entries = decoded
            for (path, entry) in decoded {
                if let original = entry.original { converted[original, default: []].insert(path) }
            }
        }
    }

    static let mediaExtensions: Set<String> = MediaFormat.knownExtensions
    static let listingKeys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]

    /// An existing file in `folder` (and, if `recursive`, its subfolders) with this content.
    public func duplicate(sha256: String, size: Int64, in folder: URL, recursive: Bool) -> URL? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        for path in listing(of: folder, recursive: recursive).bySize[size] ?? [] {
            let url = URL(fileURLWithPath: path)
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let fileSize = values.fileSize, Int64(fileSize) == size
            else { continue }
            let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let entry = entries[url.path], entry.size == size, entry.modified == modified {
                if entry.sha256 == sha256 { return url }
                continue
            }
            // A file kept only in iCloud would be downloaded by reading it.
            guard !FileFlags.isDataless(url), let hash = try? FileHasher.sha256(of: url) else { continue }
            entries[url.path] = Entry(size: size, modified: modified, sha256: hash)
            dirty = true
            if hash == sha256 { scheduleSave(); return url }
        }
        scheduleSave()
        return nil
    }

    /// A file in `folder` (and, if `recursive`, below it) saved earlier from a download with this checksum, and not
    /// changed since (S19-2).
    public func convertedCopy(of original: String, in folder: URL, recursive: Bool) -> URL? {
        let top = folder.standardizedFileURL.path
        for path in converted[original] ?? [] {
            guard let entry = entries[path], entry.original == original else { continue }
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent().standardizedFileURL.path
            guard parent == top || recursive && parent.hasPrefix(top.hasSuffix("/") ? top : top + "/") else { continue }
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, values.fileSize.map(Int64.init) == entry.size,
                  (values.contentModificationDate?.timeIntervalSince1970 ?? 0) == entry.modified
            else { continue }
            return url
        }
        // Moved or renamed since inside the scope (Organise keeps a file's content and modification date): found among the
        // files of its size and date, by its own checksum (A21-2).
        let recorded = (converted[original] ?? []).compactMap { entries[$0] }.filter { $0.original == original }
        guard !recorded.isEmpty else { return nil }
        let listed = listing(of: folder, recursive: recursive)
        for entry in recorded {
            for path in listed.bySize[entry.size] ?? [] where entries[path]?.sha256 != entry.sha256 || entries[path]?.original == nil {
                let url = URL(fileURLWithPath: path)
                guard (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?
                    .timeIntervalSince1970 == entry.modified, !FileFlags.isDataless(url),
                    let hash = try? FileHasher.sha256(of: url), hash == entry.sha256 else { continue }
                entries[path] = Entry(size: entry.size, modified: entry.modified, sha256: hash, original: original)
                converted[original, default: []].insert(path)
                dirty = true
                scheduleSave()
                return url
            }
        }
        return nil
    }

    private func listing(of folder: URL, recursive: Bool) -> Listing {
        let top = folder.standardizedFileURL.path
        let key = top + (recursive ? "\u{0}r" : "\u{0}")
        if let listing = listings[key], Date().timeIntervalSince(listing.made) < 60,
           listing.folders.allSatisfy({ Self.modified($0.key) == $0.value })
        {
            return listing
        }
        listed += 1
        let manager = FileManager.default
        var listing = Listing(folder: top, recursive: recursive, bySize: [:], folders: [top: Self.modified(top) ?? 0], made: Date())
        let base = URL(fileURLWithPath: top, isDirectory: true)
        var found: [URL] = []
        if recursive {
            if let enumerator = manager.enumerator(at: base, includingPropertiesForKeys: Self.listingKeys,
                                                   options: [.skipsHiddenFiles, .skipsPackageDescendants])
            {
                for case let url as URL in enumerator {
                    found.append(url)
                }
            }
        } else {
            found = (try? manager.contentsOfDirectory(at: base, includingPropertiesForKeys: Self.listingKeys,
                                                      options: [.skipsHiddenFiles])) ?? []
        }
        for url in found {
            guard let values = try? url.resourceValues(forKeys: Set(Self.listingKeys)) else { continue }
            if values.isDirectory == true {
                if recursive { listing.folders[url.standardizedFileURL.path] = values.contentModificationDate?.timeIntervalSince1970 ?? 0 }
                continue
            }
            guard Self.mediaExtensions.contains(url.pathExtension.lowercased()), values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            listing.bySize[Int64(size), default: []].append(url.path)
        }
        // A handful of scopes at a time: each holds a path per file.
        if listings.count >= 8, let oldest = listings.min(by: { $0.value.made < $1.value.made })?.key { listings[oldest] = nil }
        listings[key] = listing
        return listing
    }

    private static func modified(_ path: String) -> Double? {
        (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970
    }

    private var reserved = Set<String>()

    /// Claims the right to place content with this checksum in `folder`, so two concurrent saves of
    /// identical content cannot both write a file. Returns false while another save holds it.
    public func reserve(sha256: String, in folder: URL) -> Bool {
        reserved.insert(folder.standardizedFileURL.path + "\u{0}" + sha256).inserted
    }

    public func unreserve(sha256: String, in folder: URL) {
        reserved.remove(folder.standardizedFileURL.path + "\u{0}" + sha256)
    }

    /// A file MediaPull has just placed: its checksum, and the download's when it was saved with other content (S19-2). It
    /// joins the listings it falls in, and its folder's new date is theirs, so the next save need not list it again.
    public func record(_ url: URL, sha256: String, original: String? = nil) {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize
        else { return }
        let original = original == sha256 ? nil : original
        entries[url.path] = Entry(size: Int64(size), modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0, sha256: sha256,
                                  original: original)
        if let original { converted[original, default: []].insert(url.path) }
        let parent = url.deletingLastPathComponent().standardizedFileURL.path
        for (key, listing) in listings {
            let top = listing.folder.hasSuffix("/") ? listing.folder : listing.folder + "/"
            guard parent == listing.folder || listing.recursive && parent.hasPrefix(top) else { continue }
            if !(listings[key]?.bySize[Int64(size)]?.contains(url.path) ?? false) {
                listings[key]?.bySize[Int64(size), default: []].append(url.path)
            }
            // The folder's new date is taken only when the file just placed is the one media file it gained since it was
            // listed; any other change lists the scope again (S21-4). Metadata files and folders are not listed.
            guard listing.folders[parent] != nil else { continue }
            // A listing's paths and the placed file's folder may be spelled through /private or not: the folder is resolved
            // once, never each path, so a large folder stays cheap (S19-3).
            var parents: Set<String> = [parent, URL(fileURLWithPath: parent).resolvingSymlinksInPath().path]
            parents.insert(parent.hasPrefix("/private/") ? String(parent.dropFirst("/private".count)) : "/private" + parent)
            let known = Set((listings[key]?.bySize.values.joined() ?? listing.bySize.values.joined())
                .filter { parents.contains(($0 as NSString).deletingLastPathComponent) }.map { ($0 as NSString).lastPathComponent })
            let now = Set(((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [])
                .filter { !$0.hasPrefix(".") && Self.mediaExtensions.contains(($0 as NSString).pathExtension.lowercased()) })
            if now == known.union([url.lastPathComponent]) {
                listings[key]?.folders[parent] = Self.modified(parent)
            } else {
                listings[key] = nil
            }
        }
        dirty = true
        scheduleSave()
    }

    /// Saves within two seconds, once for a burst of changes (a pull saving file after file).
    public func saveSoon() {
        scheduleSave()
    }

    private func scheduleSave() {
        guard dirty, !saveScheduled, storeURL != nil else { return }
        saveScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            self.persist()
        }
    }

    private var prunedAt = 0

    public func persist() {
        saveScheduled = false
        guard dirty, let storeURL else { return }
        // Forget files that no longer exist, so the cache does not grow forever. Checking every entry is slow, so it
        // happens when the cache has grown by a tenth since the last check, not at every save.
        if entries.count > 50000, entries.count > prunedAt + prunedAt / 10 {
            entries = entries.filter { FileManager.default.fileExists(atPath: $0.key) }
            prunedAt = entries.count
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: storeURL, options: .atomic) // lint:allow silent-write a cache; lost, it is worked out again
            dirty = false
        }
    }
}
