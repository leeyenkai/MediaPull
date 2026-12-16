import Foundation
import ImageIO
import MediaPullCore
import MediaPullNet

/// Check Folder (R-1713): what in a folder no longer matches what was saved. Reads every file with a metadata file once to
/// compare its checksum; changes nothing.
public enum FolderCheck {
    public struct Report: Sendable, Equatable {
        public var folder: URL
        public var checked = 0
        /// Metadata files whose media file is gone.
        public var orphanedMetadata: [URL] = []
        /// Media files without a metadata file (counted in Archive folders only, where every file has one).
        public var withoutMetadata: [URL] = []
        /// Files whose checksum differs from the one recorded when they were saved: edited since, or damaged.
        public var changed: [URL] = []
        /// Files iCloud keeps only in the cloud, which could not be read.
        public var notDownloaded: [URL] = []

        public var isClean: Bool { orphanedMetadata.isEmpty && withoutMetadata.isEmpty && changed.isEmpty && notDownloaded.isEmpty }
    }

    /// `isDataless` tells which files are only in iCloud; tests pass their own, since the flag cannot be set by hand.
    public static func run(_ folder: URL, archive: Bool, isDataless: (URL) -> Bool = FileFlags.isDataless,
                           progress: @Sendable (Int, Int) -> Void = { _, _ in }) -> Report
    {
        var report = Report(folder: folder)
        let fm = FileManager.default
        var media: [URL] = []
        var metadata: [URL] = []
        let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                   options: [.skipsPackageDescendants])
        while let url = walker?.nextObject() as? URL {
            if Task.isCancelled { return report }
            let name = url.lastPathComponent
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                // Account documents are not media; hidden folders are not the person's.
                if name.hasPrefix(".") || name == SaveTarget.accountDetailsFolder { walker?.skipDescendants() }
                continue
            }
            if name.hasPrefix(".") {
                if name.hasSuffix(".icloud") {
                    let real = String(name.dropFirst().dropLast(".icloud".count))
                    report.notDownloaded.append(url.deletingLastPathComponent().appendingPathComponent(real))
                }
                continue
            }
            if Sidecar.isSidecarName(name) {
                metadata.append(url)
            } else if url.pathExtension.lowercased() != "json", MediaFormat.fromExtension(url.pathExtension) != nil {
                media.append(url)
            }
        }
        // Names are compared as the volume compares them: "Beach.jpg" renamed in the Finder still has "beach.jpg.json" as its
        // metadata file on a case-insensitive volume, and reads find it there (audit 5, C5-m7).
        let key = pathKey(for: folder)
        let placeholders = Set(report.notDownloaded.map { key($0.path) })
        let mediaPaths = Set(media.map { key($0.path) })
        for sidecar in metadata {
            let mediaPath = key(String(sidecar.path.dropLast(".json".count)))
            if !mediaPaths.contains(mediaPath), !placeholders.contains(mediaPath) { report.orphanedMetadata.append(sidecar) }
        }
        // Files saved without metadata on purpose: formats that never get one (D-56), and a video's thumbnail, named after it.
        let videoStems = Set(media.filter { MediaFormat.fromExtension($0.pathExtension)?.kind == .video }
            .map { key($0.deletingPathExtension().path) })
        func expectsMetadata(_ file: URL) -> Bool {
            guard let format = MediaFormat.fromExtension(file.pathExtension), SavePipeline.archiveFormats.contains(format) else {
                return false
            }
            return !(format.kind == .image && videoStems.contains(key(file.deletingPathExtension().path)))
        }
        let total = media.count
        for (done, file) in media.enumerated() {
            if Task.isCancelled { return report }
            if done % 20 == 0 { progress(done, total) }
            if isDataless(file) {
                report.notDownloaded.append(file)
                continue
            }
            // Reading a metadata file kept only in iCloud would download it; checking downloads nothing (audit 4, B4-m5).
            let sidecar = Sidecar.sidecarURL(for: file)
            if placeholders.contains(key(sidecar.path)) { continue }
            if isDataless(sidecar) {
                report.notDownloaded.append(sidecar)
                continue
            }
            report.checked += 1
            guard let data = try? Data(contentsOf: sidecar) else {
                if archive, expectsMetadata(file) { report.withoutMetadata.append(file) }
                continue
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let recorded = json["sha256"] as? String, !recorded.isEmpty
            else { continue }
            if let actual = try? FileHasher.sha256(of: file), actual != recorded { report.changed.append(file) }
        }
        progress(total, total)
        for key in [\Report.orphanedMetadata, \.withoutMetadata, \.changed, \.notDownloaded] {
            report[keyPath: key].sort { $0.path < $1.path }
        }
        return report
    }

    /// How the volume holding `folder` compares names: Unicode form aside always, letter case aside unless it is a
    /// case-sensitive volume.
    static func pathKey(for folder: URL) -> (String) -> String {
        let caseSensitive = (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        return caseSensitive
            ? { $0.precomposedStringWithCanonicalMapping }
            : { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }
}

/// How many media files a folder holds, with its subfolders, and their total size (R-1714).
public struct FolderStats: Sendable, Equatable {
    public var files = 0
    public var bytes: Int64 = 0

    public static func measure(_ folder: URL) -> FolderStats {
        var stats = FolderStats()
        // A package (a photo library) is one item, not a folder of the person's media (audit 4, B4-m6).
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let url = walker?.nextObject() as? URL {
            let ext = url.pathExtension.lowercased()
            guard ext != "json", MediaFormat.fromExtension(ext) != nil,
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true
            else { continue }
            stats.files += 1
            stats.bytes += Int64(values.fileSize ?? 0)
        }
        return stats
    }
}

/// Trash Extra Copies (R-3305): which file of each duplicate group stays.
public enum ExtraCopies {
    public struct Candidate: Sendable, Equatable {
        public var url: URL
        public var pixels: Int
        public var hasMetadata: Bool
        public var created: Date
        public var bytes: Int64
        /// The Instagram post the file is a picture of, when it is one of several (R-4208).
        public var post: String?
        /// The file leads a unit with other media (a Live Photo's clip, a RAW's JPEG), which go where it goes (R-4206).
        public var hasMembers: Bool

        public init(url: URL, pixels: Int, hasMetadata: Bool, created: Date, bytes: Int64, post: String? = nil,
                    hasMembers: Bool = false)
        {
            self.url = url
            self.pixels = pixels
            self.hasMetadata = hasMetadata
            self.created = created
            self.bytes = bytes
            self.post = post
            self.hasMembers = hasMembers
        }
    }

    /// The copy to keep: one that leads a unit (its clip or RAW goes wherever it goes, so a lone copy kept instead would
    /// send the only clip to the Trash: audit 2026-12-15-8, F8-2), then the most pixels, then one with a metadata file,
    /// then the oldest, then the shortest path.
    public static func keeper(_ candidates: [Candidate]) -> Candidate? {
        candidates.min { a, b in
            if a.hasMembers != b.hasMembers { return a.hasMembers }
            if a.pixels != b.pixels { return a.pixels > b.pixels }
            if a.hasMetadata != b.hasMetadata { return a.hasMetadata }
            if a.created != b.created { return a.created < b.created }
            if a.url.path.count != b.url.path.count { return a.url.path.count < b.url.path.count }
            return a.url.path < b.url.path
        }
    }

    /// What one press of Trash Extra Copies moves to the Trash, and how much space that frees. Each group is the copies in
    /// the folder shown; one of them stays.
    public static func plan(_ groups: [[URL]]) -> (trash: [URL], bytes: Int64) {
        var trash: [URL] = []
        var bytes: Int64 = 0
        for members in groups where members.count > 1 {
            let candidates = members.compactMap(candidate)
            guard candidates.count == members.count, let keep = keeper(candidates) else { continue }
            // A picture of the same post as the one kept is part of that post, not a spare copy (R-4209).
            for other in candidates where other.url != keep.url && (other.post == nil || other.post != keep.post) {
                trash.append(other.url)
                bytes += other.bytes
            }
        }
        return (trash, bytes)
    }

    static func candidate(_ url: URL) -> Candidate? {
        guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]), let size = values.fileSize
        else { return nil }
        var pixels = 0
        if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        {
            pixels = width * height
        }
        let hasMetadata = FileManager.default.fileExists(atPath: Sidecar.sidecarURL(for: url).path)
        let post = hasMetadata ? SourceInfo.read(sidecarOf: url)?.postKey : nil
        let hasMembers = UnitFiles.companions(of: url).contains { member in
            let ext = member.pathExtension.lowercased()
            return ext != "json" && !MediaUnits.sideExtensions.contains(ext)
        }
        return Candidate(url: url, pixels: pixels, hasMetadata: hasMetadata, created: values.creationDate ?? .distantFuture,
                         bytes: Int64(size), post: post, hasMembers: hasMembers)
    }
}
