import CoreGraphics
import Foundation
import ImageIO
@testable import MediaPullCore
@testable import MediaPullEngines
@testable import MediaPullLibrary
@testable import MediaPullMedia
@testable import MediaPullNet
import UniformTypeIdentifiers
import XCTest

/// Audit 2026-12-14, round 3 (D-137): one test per Critical and Major closed.
final class Audit2026Dec14Round3Tests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dec14c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func fixture(_ name: String) throws -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        return try XCTUnwrap(Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "Fixtures"))
    }

    // MARK: Animations keep every frame and its delay (R-1603)

    func testAnAnimationConvertedToGIFKeepsEveryFrameAndItsDelay() async throws {
        let tools = TestEngines.ffmpegFolder
        let ffmpeg = FFmpeg(ffmpeg: tools.appendingPathComponent("ffmpeg"), ffprobe: tools.appendingPathComponent("ffprobe"))
        try XCTSkipUnless(ffmpeg.isAvailable, "ffmpeg is not built")
        let root = try folder()
        let delays = [0.12, 0.02, 0.05, 0.02, 0.3, 0.07, 0.02, 0.02]
        // One size, a colour of its own for each frame, so no frame is the same picture as the one before.
        let frames = try delays.enumerated().map { index, delay in
            let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(red: Double(index) / 8, green: 0.5, blue: 1 - Double(index) / 8, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
            return ImageConversion.Frame(image: try XCTUnwrap(context.makeImage()), delay: delay)
        }
        let source = root.appendingPathComponent("animated.png")
        try ImageConversion.writeAnimated(frames, plays: 0, as: .png, to: source)
        var policy = ConversionPolicy()
        policy.animated = .gif
        let result = try await MediaConverter(ffmpeg: ffmpeg).convert(source, policy: policy, layout: .archive,
                                                                      workDirectory: root.appendingPathComponent("work"))
        XCTAssertEqual(result.format, .gif)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(result.url as CFURL, nil))
        var written: [Double] = []
        for index in 0 ..< CGImageSourceGetCount(gif) {
            let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
            let frame = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let unclamped = frame?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
            written.append(unclamped ?? (frame?[kCGImagePropertyGIFDelayTime] as? Double) ?? -1)
        }
        // Every frame, each at its own delay to the hundredth of a second; the last is listed once more for 10 ms.
        guard written.count >= delays.count else { return XCTFail("frames dropped: \(written)") }
        for (index, delay) in delays.enumerated() {
            XCTAssertEqual(written[index], delay, accuracy: 0.011, "frame \(index): \(written)")
        }
    }

    // MARK: A temporary failure of the page's own version fails the item (Retry Failed), never a silent smaller save

    func testTemporaryDownloadFailuresAreToldApart() {
        XCTAssertTrue(SavePipeline.isTemporary(GateError.truncated(received: 10, expected: 20)))
        XCTAssertTrue(SavePipeline.isTemporary(GateError.http(503)))
        XCTAssertTrue(SavePipeline.isTemporary(GateError.http(429)))
        XCTAssertTrue(SavePipeline.isTemporary(URLError(.timedOut)))
        XCTAssertTrue(SavePipeline.isTemporary(URLError(.networkConnectionLost)))
        XCTAssertFalse(SavePipeline.isTemporary(GateError.http(404)))
        XCTAssertFalse(SavePipeline.isTemporary(GateError.http(403)))
        XCTAssertFalse(SavePipeline.isTemporary(GateError.notHTTP))
        XCTAssertFalse(SavePipeline.isTemporary(URLError(.badURL)))
    }

    // MARK: Crafted files never crash the app

    /// An Indexed colour space whose base is itself recursed until the stack ran out, from any PDF a page showed.
    func testAPDFColourSpaceThatNamesItselfDoesNotRecurse() throws {
        let root = try folder()
        var objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << /XObject << /Im1 4 0 R >> >> /Contents 6 0 R >>".utf8),
        ]
        let pixels = Data((0 ..< 4096).map { UInt8($0 % 256) })
        var image = Data(("<< /Type /XObject /Subtype /Image /Width 64 /Height 64 /BitsPerComponent 8 /ColorSpace 5 0 R "
            + "/Length \(pixels.count) >>\nstream\n").utf8)
        image.append(pixels)
        image.append(Data("\nendstream".utf8))
        objects.append(image)
        objects.append(Data("[/Indexed 5 0 R 255 <\(String(repeating: "00", count: 768))>]".utf8))
        objects.append(Data("<< /Length 0 >>\nstream\n\nendstream".utf8))
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.count)
            pdf.append(Data("\(index + 1) 0 obj\n".utf8))
            pdf.append(object)
            pdf.append(Data("\nendobj\n".utf8))
        }
        let xref = pdf.count
        pdf.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets {
            pdf.append(Data(String(format: "%010d 00000 n \n", offset).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
        let url = root.appendingPathComponent("self.pdf")
        try pdf.write(to: url)
        // Reaching the end is the test: before the fix this overflowed the stack.
        _ = try? PDFImageExtractor.extract(pdf: url, to: root.appendingPathComponent("out"), baseName: "self")
    }

    /// A header claiming about 2^63 seconds trapped the Preview pane's details and both video editors.
    func testAMediaLengthBeyondBeliefIsNotBelieved() async throws {
        let huge = try fixture("huge-duration.mp4")
        let info = await LocalVideoInfo.load(huge)
        XCTAssertNil(info.duration)
        let length = await VideoTools.duration(of: huge)
        XCTAssertNil(length)
        XCTAssertNil(SafeNumber.seconds(9.223372036854776e18))
        XCTAssertNil(SafeNumber.seconds(.infinity))
        XCTAssertNil(SafeNumber.seconds(-1))
        XCTAssertEqual(SafeNumber.seconds(42.5), 42.5)
    }

    /// An M4A claiming a bit rate beyond any integer trapped analysis, which reads every file in a folder.
    func testAnAudioBitRateBeyondBeliefIsNotBelieved() async throws {
        let facts = await MediaFactsReader.facts(for: try fixture("huge-bitrate.m4a"))
        XCTAssertTrue((facts.audio?.bitrate ?? 0) <= 1_000_000_000)
    }

    // MARK: Undo takes a unit back whole, or leaves it whole

    func testUndoAfterARatingTakesThePhotoAndItsMetadataFileBack() async throws {
        let root = try folder()
        let a = root.appendingPathComponent("A", isDirectory: true), b = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let photo = a.appendingPathComponent("photo.jpg")
        MetadataEditTests.photo(photo, type: .jpeg)
        try Data(#"{"category":"example","sha256":"0"}"#.utf8).write(to: a.appendingPathComponent("photo.jpg.json"))
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let move = await journal.run(FolderOperations.move([photo], to: b))
        XCTAssertEqual(move.failures, [])
        let rating = await journal.editMetadata([b.appendingPathComponent("photo.jpg")], .rating(3), title: "Rate")
        XCTAssertEqual(rating.changed, 1, "\(rating.skipped)")
        let ratingID = try XCTUnwrap(rating.entry?.id)
        _ = await journal.undo(ratingID)
        let back = await journal.undo(move.id)
        XCTAssertEqual(back.skipped, [])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: a.path)), ["photo.jpg", "photo.jpg.json"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: b.path), [])
    }

    func testUndoLeavesAUnitWholeWhenAMemberChangedSince() async throws {
        let root = try folder()
        let a = root.appendingPathComponent("A", isDirectory: true), b = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("raw".utf8).write(to: a.appendingPathComponent("IMG_1.CR3"))
        try Data("jpeg".utf8).write(to: a.appendingPathComponent("IMG_1.JPG"))
        let journal = OperationJournal(folder: root.appendingPathComponent("journal", isDirectory: true))
        let move = await journal.run(FolderOperations.move([a.appendingPathComponent("IMG_1.CR3")], to: b))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: b.path)), ["IMG_1.CR3", "IMG_1.JPG"])
        // Another app saves the JPEG (a new file in its place).
        let saved = root.appendingPathComponent("saved.tmp")
        try Data("jpeg, edited elsewhere".utf8).write(to: saved)
        _ = try FileManager.default.replaceItemAt(b.appendingPathComponent("IMG_1.JPG"), withItemAt: saved)
        let back = await journal.undo(move.id)
        XCTAssertFalse(back.skipped.isEmpty)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: b.path)), ["IMG_1.CR3", "IMG_1.JPG"],
                       "the pair stays together where it is")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: a.path), [])
    }
}
