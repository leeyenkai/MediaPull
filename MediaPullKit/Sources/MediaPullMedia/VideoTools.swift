import AVFoundation
import CoreGraphics
import Foundation
import MediaPullCore

public enum VideoToolsError: LocalizedError {
    case unreadable
    case cannotTrim(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable: "This video could not be opened."
        case let .cannotTrim(reason): "The video could not be trimmed: \(reason)"
        }
    }
}

/// Frame grabs and trimming for local video files (SPEC section 34). Trimming never re-encodes: the
/// samples are copied and the cut points are kept exact with an edit list.
public enum VideoTools {
    public static func duration(of url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return nil }
        return SafeNumber.seconds(duration.seconds)
    }

    /// The frame shown at `seconds`, at the video's full resolution with its rotation applied.
    public static func frame(of url: URL, at seconds: Double) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = .zero
        do {
            return try await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 60000)).image
        } catch {
            throw VideoToolsError.unreadable
        }
    }

    /// Writes the part of `url` between `start` and `end` seconds to `output` (MP4 or MOV, matching the source).
    public static func trim(_ url: URL, from start: Double, to end: Double, output: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard end > start else { throw VideoToolsError.cannotTrim("the selection is empty") }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw VideoToolsError.cannotTrim("this video cannot be copied without re-encoding")
        }
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 60000),
            end: CMTime(seconds: end, preferredTimescale: 60000)
        )
        session.shouldOptimizeForNetworkUse = true
        // The capture date and place go along, a movie header's date included (audit 2026-12-14-5, E1).
        session.metadata = await keptMetadata(asset)
        // A `.qt` movie is a QuickTime movie too: it stays one (audit 2026-12-15-7, E7-4).
        let type: AVFileType = MediaFormat.fromExtension(output.pathExtension.lowercased()) == .mov ? .mov : .mp4
        try? FileManager.default.removeItem(at: output)
        do {
            try await session.export(to: output, as: type)
        } catch {
            throw VideoToolsError.cannotTrim(error.localizedDescription)
        }
    }

    /// The original's metadata to keep, with what `metadata` leaves out of an MP4: the capture date of the movie header and
    /// a location in user data (as Android phones write it), so an edited copy keeps its date (audit 2026-11-21-3, C3-6).
    public static func keptMetadata(_ asset: AVURLAsset) async -> [AVMetadataItem] {
        var kept = (try? await asset.load(.metadata)) ?? []
        let identifiers = Set(kept.compactMap(\.identifier))
        if let formats = try? await asset.load(.availableMetadataFormats), formats.contains(.quickTimeUserData) {
            let userData = (try? await asset.loadMetadata(for: .quickTimeUserData)) ?? []
            kept += userData.filter { item in
                guard let identifier = item.identifier, !identifiers.contains(identifier) else { return false }
                return identifier == .quickTimeUserDataLocationISO6709
            }
        }
        if !kept.contains(where: { $0.commonKey == .commonKeyCreationDate }), let date = try? await asset.load(.creationDate),
           let value = try? await date.load(.value)
        {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierCreationDate
            item.value = value
            kept.append(item)
        }
        return kept
    }
}
