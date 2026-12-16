import Foundation

/// One format a video page offers, as yt-dlp lists it (SPEC section 35).
public struct VideoFormatInfo: Codable, Hashable, Sendable {
    public var id: String
    public var ext: String
    public var height: Int?
    public var width: Int?
    public var fps: Double?
    public var vcodec: String
    public var acodec: String
    public var abr: Double?
    public var tbr: Double?
    public var size: Int64?
    public var drm: Bool

    public init(id: String, ext: String, height: Int? = nil, width: Int? = nil, fps: Double? = nil, vcodec: String, acodec: String,
                abr: Double? = nil, tbr: Double? = nil, size: Int64? = nil, drm: Bool = false)
    {
        self.id = id
        self.ext = ext
        self.height = height
        self.width = width
        self.fps = fps
        self.vcodec = vcodec
        self.acodec = acodec
        self.abr = abr
        self.tbr = tbr
        self.size = size
        self.drm = drm
    }

    public var hasVideo: Bool { vcodec != "none" && !vcodec.isEmpty }
    public var isAudioOnly: Bool { !hasVideo && acodec != "none" && !acodec.isEmpty }

    /// h264, hevc, vp9, av1 or other.
    public var codecFamily: String {
        let codec = vcodec.lowercased()
        if codec.hasPrefix("avc") || codec.hasPrefix("h264") { return "h264" }
        if codec.hasPrefix("hev") || codec.hasPrefix("hvc") || codec.hasPrefix("h265") { return "hevc" }
        if codec.hasPrefix("vp9") || codec.hasPrefix("vp09") { return "vp9" }
        if codec.hasPrefix("av01") || codec.hasPrefix("av1") { return "av1" }
        return "other"
    }
}

/// What a video page holds, from the bridge's `video_info` event.
public struct VideoInfo: Sendable, Equatable {
    public var title: String
    public var uploader: String?
    public var id: String?
    public var uploadDate: Date?
    public var webpageURL: URL
    public var extractor: String
    public var duration: Double?
    public var thumbnail: URL?
    public var description: String?
    public var formats: [VideoFormatInfo]

    public init(title: String, uploader: String?, id: String?, uploadDate: Date?, webpageURL: URL, extractor: String, duration: Double?,
                thumbnail: URL?, description: String?, formats: [VideoFormatInfo])
    {
        self.title = title
        self.uploader = uploader
        self.id = id
        self.uploadDate = uploadDate
        self.webpageURL = webpageURL
        self.extractor = extractor
        self.duration = duration
        self.thumbnail = thumbnail
        self.description = description
        self.formats = formats
    }

    /// yt-dlp's `upload_date` (YYYYMMDD) or `timestamp` (seconds since 1970).
    public static func date(uploadDate: String?, timestamp: Double?) -> Date? {
        if let timestamp { return Date(timeIntervalSince1970: timestamp) }
        guard let text = uploadDate, text.count == 8 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd"
        return formatter.date(from: text)
    }
}

/// The format a person chooses for a video download (SPEC R-3502).
public enum VideoDownloadFormat: String, CaseIterable, Sendable, Hashable {
    case bestMP4, h264MP4, originalMP4, webm, audioM4A

    public var label: String {
        switch self {
        case .bestMP4: "MP4, best quality"
        case .h264MP4: "MP4, H.264 (plays everywhere)"
        case .originalMP4: "MP4, original codec"
        case .webm: "WebM, original"
        case .audioM4A: "Audio only, M4A"
        }
    }

    public var detail: String {
        switch self {
        case .bestMP4: "Highest resolution. VP9 or AV1 video is converted to HEVC when needed, following Settings > Formats."
        case .h264MP4: "H.264 and AAC, never converted. Sites often offer H.264 only up to 1080p."
        case .originalMP4: "The best video exactly as the site sends it (often AV1 or VP9) in an MP4 file. May not play in QuickTime."
        case .webm: "VP9 or AV1 with Opus audio, exactly as sent. Saved without a metadata file in Archive folders."
        case .audioM4A: "The site's own AAC audio track, exactly as sent, with no video. Saved without a metadata file in Archive folders."
        }
    }

    public var isAudioOnly: Bool { self == .audioM4A }

    /// Formats whose file is kept exactly as downloaded; best quality follows the conversion settings.
    public var keepsDownloadedFile: Bool { self != .bestMP4 }

    /// Video formats this choice can use. "MP4, best quality" follows the video setting as its selector does (A2-m5):
    /// Highest compatible uses H.264 and HEVC when there are any; AV1 is left out on a Mac that cannot decode it.
    public func videoFormats(in formats: [VideoFormatInfo], policy: VideoCodecPolicy = .highestReencodeIfNeeded,
                             av1Decodable: Bool = true) -> [VideoFormatInfo]
    {
        let video = formats.filter { $0.hasVideo && !$0.drm && $0.height != nil }
        switch self {
        case .bestMP4:
            let compatible = video.filter { ["h264", "hevc"].contains($0.codecFamily) }
            let decodable = video.filter { $0.codecFamily != "av1" }
            switch policy {
            case .highestCompatible: return compatible.isEmpty ? video : compatible
            case .highestReencodeIfNeeded where !av1Decodable: return decodable.isEmpty ? video : decodable
            default: return video
            }
        case .originalMP4: return video
        case .h264MP4: return video.filter { $0.codecFamily == "h264" }
        case .webm: return video.filter { $0.ext == "webm" }
        case .audioM4A: return []
        }
    }

    /// Whether this choice can download anything from these formats: a video choice needs a video of its kind; audio only
    /// needs an audio track of its own in AAC, which is what its selector takes (I16-3).
    public func isOffered(in formats: [VideoFormatInfo], policy: VideoCodecPolicy = .highestReencodeIfNeeded,
                          av1Decodable: Bool = true) -> Bool
    {
        if isAudioOnly { return formats.contains { $0.isAudioOnly && !$0.drm && ($0.ext == "m4a" || $0.acodec.hasPrefix("mp4a")) } }
        return !heights(in: formats, policy: policy, av1Decodable: av1Decodable).isEmpty
    }

    /// Resolutions (heights) offered for this choice, highest first.
    public func heights(in formats: [VideoFormatInfo], policy: VideoCodecPolicy = .highestReencodeIfNeeded,
                        av1Decodable: Bool = true) -> [Int]
    {
        Array(Set(videoFormats(in: formats, policy: policy, av1Decodable: av1Decodable).compactMap(\.height))).sorted(by: >)
    }

    /// The yt-dlp format selector, sort order and merge container for a resolution (nil: the best there is). "MP4, best
    /// quality" follows the video setting (R-1607, D-32): Highest compatible takes the best H.264 or HEVC version; the
    /// re-encoding policy leaves AV1 out on a Mac that cannot decode it, so another version is chosen.
    public func selector(height: Int?, policy: VideoCodecPolicy = .highestReencodeIfNeeded, av1Decodable: Bool = true)
        -> (format: String, sort: [String], merge: String?)
    {
        let limit = height.map { "[height<=\($0)]" } ?? ""
        switch self {
        case .bestMP4:
            let any = "bv*\(limit)+ba/b\(limit)"
            let format = switch policy {
            case .highestCompatible:
                "bv*[vcodec~='^(avc1|avc3|hvc1|hev1|h264|h265|hevc)']\(limit)+ba/b[vcodec~='^(avc|hvc|hev|h26)']\(limit)/" + any
            case .highestReencodeIfNeeded where !av1Decodable:
                "bv*[vcodec!^=av01]\(limit)+ba/b[vcodec!^=av01]\(limit)/" + any
            case .highestReencodeIfNeeded, .keepOriginal:
                any
            }
            return (format, ["res", "fps", "vcodec:h265", "acodec:aac"], "mp4")
        case .h264MP4:
            // The same codec test as `codecFamily`, which fills the menu: some sites call H.264 `h264`, not `avc1`
            // (audit 2026-12-16-16, I16-2).
            return ("bv*[vcodec~='^(avc|h264)']\(limit)+ba[acodec^=mp4a]/b[vcodec~='^(avc|h264)']\(limit)", ["res", "fps", "br"], "mp4")
        case .originalMP4:
            return ("bv*\(limit)+ba/b\(limit)", ["res", "fps", "br"], "mp4")
        case .webm:
            return ("bv*[ext=webm]\(limit)+ba[ext=webm]/b[ext=webm]\(limit)", ["res", "fps", "br"], "webm")
        case .audioM4A:
            return ("ba[ext=m4a]/ba[acodec^=mp4a]", ["abr"], nil)
        }
    }

    /// The file extension the saved file will have.
    public var fileExtension: String {
        switch self {
        case .webm: "webm"
        case .audioM4A: "m4a"
        default: "mp4"
        }
    }

    /// The video format yt-dlp would pick for a resolution: the tallest at or under it, then the highest frame rate and bitrate.
    public func chosenVideo(in formats: [VideoFormatInfo], height: Int?, policy: VideoCodecPolicy = .highestReencodeIfNeeded,
                            av1Decodable: Bool = true) -> VideoFormatInfo?
    {
        videoFormats(in: formats, policy: policy, av1Decodable: av1Decodable)
            .filter { height == nil || ($0.height ?? 0) <= height! }.max { a, b in
            (a.height ?? 0, a.fps ?? 0, a.tbr ?? 0) < (b.height ?? 0, b.fps ?? 0, b.tbr ?? 0)
        }
    }

    /// The approximate size of the download: the reported size, or the bitrate times the duration.
    public func estimatedBytes(in formats: [VideoFormatInfo], height: Int?, duration: Double? = nil,
                               policy: VideoCodecPolicy = .highestReencodeIfNeeded, av1Decodable: Bool = true) -> Int64?
    {
        func bytes(_ format: VideoFormatInfo?) -> Int64? {
            guard let format else { return nil }
            if let size = format.size { return size }
            guard let duration, let rate = format.tbr ?? format.abr, rate > 0 else { return nil }
            return SafeNumber.bytes(rate * 1000 / 8 * duration)
        }
        let audio = formats.filter { $0.isAudioOnly && !$0.drm && (self == .webm ? $0.ext == "webm" : $0.ext == "m4a") }
            .max { ($0.abr ?? 0) < ($1.abr ?? 0) }
        if isAudioOnly { return bytes(audio) }
        let video = chosenVideo(in: formats, height: height, policy: policy, av1Decodable: av1Decodable)
        guard let videoSize = bytes(video) else { return nil }
        return videoSize + (bytes(audio) ?? 0)
    }

    /// Whether best quality will have to convert the video, which takes a while.
    public func needsConversion(in formats: [VideoFormatInfo], height: Int?, policy: VideoCodecPolicy = .highestReencodeIfNeeded,
                                av1Decodable: Bool = true) -> Bool
    {
        // Keep original and Highest compatible never convert.
        guard self == .bestMP4, policy == .highestReencodeIfNeeded,
              let video = chosenVideo(in: formats, height: height, policy: policy, av1Decodable: av1Decodable) else { return false }
        return !["h264", "hevc"].contains(video.codecFamily)
    }
}

/// The upload dates a playlist download keeps, as yt-dlp reads them (YYYYMMDD), whole days and the earlier first
/// whichever way round they were picked, as `InstagramDateWindow.bounds` orders a custom window (I20-4).
public enum VideoDates {
    public static func window(_ one: Date, _ other: Date, timeZone: TimeZone = .current) -> (after: String, before: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd"
        let first = formatter.string(from: one), second = formatter.string(from: other)
        return (min(first, second), max(first, second))
    }
}

/// Pages that very likely hold one video, where the browser shows a Save Video button.
public enum VideoPage {
    public static func isLikely(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        switch bare {
        case "youtube.com", "m.youtube.com", "music.youtube.com":
            return path == "/watch" || path.hasPrefix("/shorts/") || path.hasPrefix("/live/")
        case "youtu.be":
            return path.count > 1
        case "vimeo.com":
            return path.split(separator: "/").contains { $0.allSatisfy(\.isNumber) }
        case "dailymotion.com":
            return path.hasPrefix("/video/")
        case "twitch.tv":
            return path.hasPrefix("/videos/") || path.contains("/clip/")
        case "tiktok.com":
            return path.contains("/video/")
        default:
            return false
        }
    }
}

/// What a video job says at its end, worked out apart from the job so it can be tested (audit 17, A17-m1).
public enum VideoRunNotes {
    /// For each subtitle language asked for, how many saved videos came without it; "any" counts videos with none at all
    /// when "all" (or a pattern) was asked for.
    public static func missingSubtitles(asked: [String], attached: [Set<String>]) -> [String: Int] {
        let named = asked.filter { $0.lowercased() != "all" && $0.allSatisfy { $0.isLetter || $0 == "-" } }
        let anyLanguage = named.count < asked.count
        var missing: [String: Int] = [:]
        for kinds in attached {
            if anyLanguage, !kinds.contains(where: { $0.hasPrefix("subtitles.") }) { missing["any", default: 0] += 1 }
            for language in named where !kinds.contains("subtitles.\(language)") {
                missing[language, default: 0] += 1
            }
        }
        return missing
    }
}
