import Foundation
import MediaPullCore
import MediaPullEngines
import MediaPullMedia
import MediaPullNet

public enum SaveOutcome: Sendable, Equatable {
    case saved(URL)
    case duplicate(URL)
    case skipped(String)
    case failed(String)

    public var url: URL? {
        switch self {
        case let .saved(url), let .duplicate(url): url
        default: nil
        }
    }

    public var isSuccess: Bool { url != nil }
}

public enum SaveEvent: Sendable {
    case started(itemID: String)
    case progress(itemID: String, fraction: Double?)
    /// `variantID` names the version a save measured and saved (or found already saved), which may not be the best the
    /// window knew of when it asked (A17-4, B20-1).
    case finished(itemID: String, outcome: SaveOutcome, note: String?, variantID: String? = nil)
}

/// Downloads that only an engine can do: DASH video, HLS or DASH streams, refreshed Instagram URLs.
public protocol EngineFetching: Sendable {
    /// Downloads `variant` (or, when nil, a fresh copy of the item) and returns the local file.
    func fetch(_ item: MediaItem, variant: MediaVariant?, workDirectory: URL, progress: @escaping @Sendable (Double?) -> Void)
        async throws -> URL
}

public struct SaveContext: Sendable {
    public var cookies: CookieJar
    public var userAgent: String?
    /// Bytes read inside the page for `blob:` images, by item id.
    public var inlineData: [String: Data]
    /// File names chosen by the user, by item id (without extension).
    public var nameOverrides: [String: String]

    public init(cookies: CookieJar = CookieJar(), userAgent: String? = nil, inlineData: [String: Data] = [:],
                nameOverrides: [String: String] = [:])
    {
        self.cookies = cookies
        self.userAgent = userAgent
        self.inlineData = inlineData
        self.nameOverrides = nameOverrides
    }
}

public enum SaveFailure: LocalizedError {
    case allVariantsFailed(String)
    case protected
    case needsEngine

    public var errorDescription: String? {
        switch self {
        case let .allVariantsFailed(reason): reason
        case .protected: "This media is protected (DRM or encryption) and cannot be saved."
        case .needsEngine: "This item needs the download engine, which is not available."
        }
    }
}

/// The save pipeline (SPEC section 14): resolve, download, validate, convert, hash, deduplicate,
/// name, move into place, set dates, write the sidecar.
public final class SavePipeline: Sendable {
    public let gate: NetworkGate
    public let converter: MediaConverter
    public let index: FingerprintIndex
    public let workDirectory: URL
    public let engine: (any EngineFetching)?

    /// Measures a page item's versions before it is saved (D-146).
    let prober: MediaProber

    public init(gate: NetworkGate, converter: MediaConverter, index: FingerprintIndex, workDirectory: URL, engine: (any EngineFetching)?) {
        self.prober = MediaProber(gate: gate)
        self.gate = gate
        self.converter = converter
        self.index = index
        self.workDirectory = workDirectory
        self.engine = engine
    }

    public static var defaultWorkDirectory: URL {
        (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("MediaPull/Partial", isDirectory: true)
    }

    /// Saves items with at most `concurrency` at a time. Returns outcomes by item id.
    @concurrent
    public func save(
        _ items: [MediaItem],
        target: SaveTarget,
        settings: SaveSettings,
        context: SaveContext,
        concurrency: Int = 4,
        events: @escaping @Sendable (SaveEvent) -> Void
    ) async -> [String: SaveOutcome] {
        var outcomes: [String: SaveOutcome] = [:]
        let saveDate = Date()
        await withTaskGroup(of: (String, SaveOutcome).self) { group in
            var next = 0
            func addNext() {
                guard next < items.count else { return }
                let item = items[next]
                next += 1
                group.addTask {
                    let outcome = await self.saveOne(item, index: item.discoveryIndex + 1, target: target, settings: settings,
                                                     context: context, saveDate: saveDate, events: events)
                    return (item.id, outcome)
                }
            }
            for _ in 0 ..< max(1, concurrency) {
                addNext()
            }
            for await (id, outcome) in group {
                outcomes[id] = outcome
                if Task.isCancelled { group.cancelAll(); break }
                addNext()
            }
        }
        await index.persist()
        return outcomes
    }

    /// A page item's versions not measured yet, probed before choosing which to save, as the grid does for items on screen,
    /// so the largest measured version is saved, not a guess (D-146). The six checked are those that could be the largest:
    /// sizes unknown first (guesses included), then listed widths from the widest down (D-148, A12-1). Returns the item
    /// with what was learnt, and the versions whose check failed for a while: they are not known to be smaller (D-148).
    func measured(_ item: MediaItem, context: SaveContext) async -> (item: MediaItem, busy: Set<String>) {
        guard case .web = item.source, [.image, .animatedImage, .video].contains(item.kind),
              item.variants.count(where: { !$0.hasFailed }) > 1 else { return (item, []) }
        let unmeasured = item.variants.filter { variant in
            variant.pixelSize == nil && !variant.hasFailed && !variant.requiresEngine && variant.origin != .engineThumbnail
                && ["http", "https"].contains(variant.url.scheme?.lowercased() ?? "")
        }.sorted { ($0.declaredWidth ?? .max) > ($1.declaredWidth ?? .max) }.prefix(6)
        guard !unmeasured.isEmpty else { return (item, []) }
        let results = await withTaskGroup(of: (String, ProbeResult).self) { group in
            for variant in unmeasured {
                let headers = request(for: variant, item: item, context: context).context
                group.addTask { (variant.id, await self.prober.probe(variant, context: headers)) }
            }
            return await group.reduce(into: [(String, ProbeResult)]()) { $0.append($1) }
        }
        var item = item, busy = Set<String>()
        for (id, result) in results {
            if result.temporary, let variant = item.variants.first(where: { $0.id == id }), !Self.givesWay(variant) {
                busy.insert(id)
            }
            item.apply(result, to: id)
        }
        return (item, busy)
    }

    /// A version that failed for a while and could be larger than the file about to be saved (its size unknown, or wider):
    /// then the item waits for a retry rather than saving the smaller file as done (D-148, one rule replacing D-137 (3) to
    /// D-147 (1) on this question).
    static func largerBusy(_ busy: Set<String>, in item: MediaItem, saving variant: MediaVariant, size: PixelSize?) -> Bool {
        for id in busy where id != variant.id {
            guard let other = item.variants.first(where: { $0.id == id }) else { continue }
            guard let size else { return true }
            if item.kind == .video {
                guard let pixels = other.pixelSize?.pixels, pixels <= size.pixels else { return true }
            } else {
                guard let width = other.pixelSize?.width ?? (other.sizeIsGuessed ? nil : other.declaredWidth), width <= size.width
                else { return true }
            }
        }
        return false
    }

    @concurrent
    func saveOne(_ item: MediaItem, index: Int, target: SaveTarget, settings: SaveSettings, context: SaveContext, saveDate: Date,
                 events: @escaping @Sendable (SaveEvent) -> Void) async -> SaveOutcome
    {
        events(.started(itemID: item.id))
        let (item, checkedBusy) = await measured(item, context: context)
        var busy = checkedBusy
        let job = workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: job) }
        func finish(_ outcome: SaveOutcome, _ note: String? = nil, saved variant: MediaVariant? = nil) -> SaveOutcome {
            events(.finished(itemID: item.id, outcome: outcome, note: note, variantID: outcome.isSuccess ? variant?.id : nil))
            return outcome
        }
        if item.flags.contains(.protected) { return finish(.failed(SaveFailure.protected.localizedDescription)) }
        var attempts = Self.attemptOrder(item, engineAvailable: engine != nil)
        guard !attempts.isEmpty else {
            return finish(.failed(item.variants.contains(where: \.requiresEngine) ? SaveFailure.needsEngine.localizedDescription
                : "No downloadable version was found."))
        }
        // A version whose check was busy is downloaded before it can hold its item (A15-2).
        attempts += item.variants.filter { variant in busy.contains(variant.id) && !attempts.contains { $0.id == variant.id } }
        // The widest raster version the page lists, measured or by its listed width: a guessed version that downloads
        // narrower is held and the next listed version decides (D-145 (2) below); a listed width is a promise, not a size
        // (audit 2026-12-15-8, A8-1, A8-4).
        let knownWidth = item.variants.filter { $0.origin != .engineThumbnail && !$0.hasFailed && $0.format != .svg }
            .compactMap { $0.pixelSize?.width ?? ($0.sizeIsGuessed ? nil : $0.declaredWidth) }.max()
        // A listed picture of unknown size (one chosen from an x-descriptor srcset or a <picture>) may be the larger: the
        // guess is held for it too (audit 2026-12-15-8, B8-1).
        let unknownListed = item.variants.contains(where: \.sizeIsUnknown)
        var lastError: Error = SaveFailure.allVariantsFailed("No downloadable version was found.")
        var undecodable: (file: URL, source: URL?, modified: Date?, variant: MediaVariant)?
        var inHand = false
        var held: (file: URL, source: URL?, modified: Date?, pixels: Int, width: Int, variant: MediaVariant)?
        let workDirectory = job.appendingPathComponent("convert", isDirectory: true)
        for (position, variant) in attempts.enumerated() {
            if Task.isCancelled { return finish(.failed("Cancelled.")) }
            do {
                var (file, source, modified) = try await acquire(variant, item: item, context: context, job: job) { fraction in
                    events(.progress(itemID: item.id, fraction: fraction))
                }
                // Downloaded after all: its own file says how large it is (B13-1).
                busy.remove(variant.id)
                inHand = true
                // One rule for guesses (D-145): a guess narrower than a listed width, or while a listed picture's size is
                // unknown, is held; further guesses fold into it (the larger kept); the next listed version decides.
                let analysis = variant.format == .svg ? nil : ImageConversion.analyze(file)
                // A listed picture whose size nothing told is saved as a guess is: held when narrower (D-153 (1)).
                let guessed = (variant.sizeIsGuessed || variant.sizeIsUnknown) && variant.pixelSize == nil
                if guessed, let analysis {
                    let pixels = analysis.width * analysis.height
                    if let guess = held {
                        if pixels > guess.pixels { held = (file, source, modified, pixels, analysis.width, variant) }
                        continue
                    }
                    if unknownListed || knownWidth.map({ analysis.width < $0 }) == true {
                        held = (file, source, modified, pixels, analysis.width, variant)
                        continue
                    }
                }
                var saving = variant
                // A video's own file says its size too, so a held smaller source never wins over it unmeasured (B21-1).
                var fileSize = analysis.map { PixelSize(width: $0.width, height: $0.height) }
                let isVideo = VariantRanker.isVideoSource(variant) || item.kind == .video
                if fileSize == nil, isVideo { fileSize = await LocalVideoInfo.load(file).size }
                var size = fileSize ?? variant.pixelSize
                if !guessed || analysis == nil, let guess = held {
                    held = nil
                    if (fileSize?.pixels ?? (isVideo ? .max : 0)) <= guess.pixels {
                        (file, source, modified) = (guess.file, guess.source, guess.modified)
                        saving = guess.variant
                        size = PixelSize(width: guess.width, height: guess.pixels / max(guess.width, 1))
                    }
                }
                if Self.largerBusy(busy, in: item, saving: saving, size: size) {
                    // Busy only at its check, a version still to be tried may download: the file in hand waits for it,
                    // and the larger is saved (A15-2, D-148 (2)).
                    let untried = Set(attempts[(position + 1)...].map(\.id))
                    guard let size, !Self.largerBusy(busy.subtracting(untried), in: item, saving: saving, size: size) else {
                        return finish(.failed(Self.busyMessage))
                    }
                    held = (file, source, modified, size.pixels, size.width, saving)
                    continue
                }
                let original = await convertedBefore(file, item: item, target: target, settings: settings)
                if let existing = original.existing {
                    return finish(.duplicate(existing), "Already saved as \(existing.lastPathComponent)", saved: saving)
                }
                let conversion: ConversionResult
                do {
                    conversion = try await converter.convert(file, policy: settings.conversion, layout: target.layout,
                                                             workDirectory: workDirectory)
                } catch let issue as ConversionIssue {
                    if case .cannotDecode = issue, undecodable == nil { undecodable = (file, source, modified, saving) }
                    lastError = issue
                    continue
                }
                let (outcome, note) = await finalize(conversion, item: item, sourceURL: source, lastModified: modified, target: target,
                                                     settings: settings, index: index, saveDate: saveDate,
                                                     nameOverride: context.nameOverrides[item.id], original: original.sha256.map { (file, $0) })
                return finish(outcome, note, saved: saving)
            } catch {
                if error as? GateError == .cancelled || error is CancellationError { return finish(.failed("Cancelled.")) }
                lastError = error
                // A version that failed for a while only (cut short, a limit, a server error, a lost connection) may be the
                // largest: it is remembered, and the file finally chosen is saved only if none of these could be larger
                // (`largerBusy`, D-148); a smaller one saved instead would pass as done, and Retry Failed would never fetch it
                // (D-137). Gone files, and versions that `givesWay`, are passed by.
                if !Self.givesWay(variant), Self.isTemporary(error) {
                    busy.insert(variant.id)
                } else if case let .http(status) = error as? GateError, status == 404 || status == 410 {
                    // Gone for good after a busy check: it no longer holds the item (audit 2026-12-16-15, A15-3). Only
                    // then: a refusal (401, 403) or a page in its place says nothing of whether it is there (round 16, S16-3).
                    busy.remove(variant.id)
                }
            }
        }
        // A guess held for a larger version that never came is the version to save, unless a busy one could be larger.
        if let held, Self.largerBusy(busy, in: item, saving: held.variant, size: PixelSize(width: held.width,
                                                                                         height: held.pixels / max(held.width, 1)))
        {
            return finish(.failed(Self.busyMessage))
        }
        if let held {
            let original = await convertedBefore(held.file, item: item, target: target, settings: settings)
            if let existing = original.existing {
                return finish(.duplicate(existing), "Already saved as \(existing.lastPathComponent)", saved: held.variant)
            }
            if let conversion = try? await converter.convert(held.file, policy: settings.conversion, layout: target.layout,
                                                             workDirectory: workDirectory)
            {
                let (outcome, note) = await finalize(conversion, item: item, sourceURL: held.source, lastModified: held.modified,
                                                     target: target, settings: settings, index: index, saveDate: saveDate,
                                                     nameOverride: context.nameOverrides[item.id],
                                                     original: original.sha256.map { (held.file, $0) })
                return finish(outcome, note, saved: held.variant)
            }
        }
        // Nothing converted cleanly: keep a video in its original codec rather than lose it, unless a busy version could be
        // larger (S13-3).
        if let undecodable, Self.largerBusy(busy, in: item, saving: undecodable.variant, size: undecodable.variant.pixelSize) {
            return finish(.failed(Self.busyMessage))
        }
        if let undecodable {
            var policy = settings.conversion
            policy.video = .keepOriginal
            if let conversion = try? await converter.convert(undecodable.file, policy: policy, layout: target.layout,
                                                             workDirectory: workDirectory)
            {
                var (outcome, note) = await finalize(conversion, item: item, sourceURL: undecodable.source,
                                                     lastModified: undecodable.modified, target: target, settings: settings, index: index,
                                                     saveDate: saveDate, nameOverride: context.nameOverrides[item.id])
                note = "Kept the original codec because this Mac cannot convert it" + (note.map { ". \($0)" } ?? "")
                return finish(outcome, note, saved: undecodable.variant)
            }
        }
        // The site's own reason when nothing was in hand to save instead (B13-2).
        if !busy.isEmpty, inHand { return finish(.failed(Self.busyMessage)) }
        if let issue = lastError as? ConversionIssue, issue.isSkip { return finish(.skipped(issue.localizedDescription)) }
        return finish(.failed(lastError.localizedDescription))
    }

    static func unreadableMessage(_ item: MediaItem) -> String {
        let noun = switch item.kind {
        case .image, .animatedImage, .vector: "picture"
        case .video, .stream: "video"
        case .audio: "sound"
        }
        return "MediaPull cannot read this \(noun) from the page."
    }

    static let busyMessage = "A larger version could not be fetched just now, so a smaller one was not saved instead. Try again later."

    /// Whether a version that fails for a while (its check or its download) is passed by without holding its item back:
    /// only one not measured and not shown that a CDN rule made up, or a meta tag or a fetch named, which may be another
    /// picture or a thumbnail. A link (a lightbox's full size), anything shown or measured may be the largest (D-148).
    static func givesWay(_ variant: MediaVariant) -> Bool {
        variant.pixelSize == nil && variant.seenAs.isSubset(of: [.cdnRewrite, .meta, .network])
    }

    /// The formats the Archive layout's metadata files describe (SPEC R-1502).
    static let archiveFormats: Set<MediaFormat> = [.jpeg, .png, .gif, .mp4, .mov]

    /// Whether a download failed for a while only, so trying again later can succeed (D-137).
    static func isTemporary(_ error: Error) -> Bool {
        switch error as? GateError {
        case .truncated?: return true
        case let .http(status)?: return status == 408 || status == 429 || (500 ..< 600).contains(status)
        default: break
        }
        guard let url = error as? URLError else { return false }
        // A host that refuses connections is gone, not busy (audit 2026-12-16-12, B12-1).
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet].contains(url.code)
    }

    /// Saves a file an engine already downloaded (Instagram pulls, SPEC R-1106). The staged file is gone afterwards, whatever
    /// the outcome: a converted, duplicate or failed video's original would otherwise wait in staging until its whole job
    /// ends, gigabytes at a time in a playlist (D-135).
    @concurrent
    public func saveStaged(_ file: URL, item: MediaItem, target: SaveTarget, settings: SaveSettings, index: Int,
                           nameOverride: String? = nil) async -> (SaveOutcome, String?)
    {
        let job = workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: job)
            try? FileManager.default.removeItem(at: file)
        }
        let workDirectory = job.appendingPathComponent("convert", isDirectory: true)
        let original = await convertedBefore(file, item: item, target: target, settings: settings)
        if let existing = original.existing { return (.duplicate(existing), "Already saved as \(existing.lastPathComponent)") }
        var conversion: ConversionResult
        do {
            conversion = try await converter.convert(file, policy: settings.conversion, layout: target.layout, workDirectory: workDirectory)
        } catch let issue as ConversionIssue {
            if case .cannotDecode = issue {
                var policy = settings.conversion
                policy.video = .keepOriginal
                guard let kept = try? await converter.convert(file, policy: policy, layout: target.layout, workDirectory: workDirectory)
                else {
                    return (.failed(issue.localizedDescription), nil)
                }
                conversion = kept
            } else {
                return (issue.isSkip ? .skipped(issue.localizedDescription) : .failed(issue.localizedDescription), nil)
            }
        } catch {
            return (.failed(error.localizedDescription), nil)
        }
        let result = await finalize(conversion, item: item, sourceURL: item.best?.url, lastModified: nil, target: target,
                                    settings: settings, index: index, saveDate: Date(), nameOverride: nameOverride,
                                    original: original.sha256.map { (file, $0) })
        // Batched: rewriting the whole index after every file of a long pull wrote gigabytes (audit 3, A3-m8).
        await self.index.saveSoon()
        return result
    }

    /// The download's checksum, and a file in the save's duplicate scope saved earlier from the same download with other
    /// content (converted): a re-encode is not byte-identical, so its own checksum cannot find it (S19-2).
    func convertedBefore(_ file: URL, item: MediaItem, target: SaveTarget, settings: SaveSettings) async
        -> (sha256: String?, existing: URL?)
    {
        guard let sha = try? FileHasher.sha256(of: file) else { return (nil, nil) }
        let (scope, recursive) = Self.duplicateScope(of: ArchivePlanner.folder(for: item, target: target, settings: settings),
                                                     target: target, item: item)
        return (sha, await index.convertedCopy(of: sha, in: scope, recursive: recursive))
    }

    // MARK: Acquire

    /// Downloads one version of an item, through the engine when only it can fetch it.
    func acquire(_ variant: MediaVariant, item: MediaItem, context: SaveContext, job: URL,
                 progress: @escaping @Sendable (Double?) -> Void) async throws -> (URL, URL?, Date?)
    {
        if variant.requiresEngine || variant.format?.kind == .stream {
            guard let engine else { throw SaveFailure.needsEngine }
            let file = try await engine.fetch(item, variant: variant, workDirectory: job, progress: progress)
            return (file, variant.url, nil)
        }
        let destination = job.appendingPathComponent("download-\(UUID().uuidString.prefix(8))")
        var modified: Date?
        if variant.url.scheme == "data" {
            guard let data = Self.decodeDataURI(variant.url.absoluteString) else { throw ConversionIssue.unknownFormat }
            try data.write(to: destination)
        } else if variant.url.isFileURL {
            try FileManager.default.copyItem(at: variant.url, to: destination)
        } else if variant.url.scheme == "blob" {
            // Read in the frame that made it before the save (S18-1); one revoked since, or made in a frame that is gone,
            // cannot be read at all, and reloading would make another.
            guard let data = context.inlineData[item.id] else { throw SaveFailure.allVariantsFailed(Self.unreadableMessage(item)) }
            try data.write(to: destination)
        } else {
            do {
                let response = try await gate.download(request(for: variant, item: item, context: context),
                                                       to: destination) { received, total in
                    progress(total.map { Double(received) / Double(max($0, 1)) })
                }
                modified = (response.value(forHTTPHeaderField: "Last-Modified")).flatMap(Self.parseHTTPDate)
            } catch let GateError.http(status) where item.source.engine != nil && (status == 403 || status == 410) {
                // Signed engine URLs expire; let the engine fetch a fresh one.
                guard let engine else { throw GateError.http(status) }
                let file = try await engine.fetch(item, variant: nil, workDirectory: job, progress: progress)
                return (file, variant.url, nil)
            }
        }
        let sniff = Sniffer.sniff(MediaConverter.head(of: destination))
        if sniff.isMarkup { throw ConversionIssue.notMedia }
        guard let format = sniff.format else { throw ConversionIssue.unknownFormat }
        if format.kind == .stream {
            // A playlist served without a telling extension: hand it to the stream downloader.
            guard let engine else { throw SaveFailure.needsEngine }
            var stream = variant
            stream.format = format
            let file = try await engine.fetch(item, variant: stream, workDirectory: job, progress: progress)
            return (file, variant.url, nil)
        }
        return (destination, variant.url, modified)
    }

    /// Versions of an item to try, best first.
    public static func attemptOrder(_ item: MediaItem, engineAvailable: Bool = true) -> [MediaVariant] {
        var remaining = item.variants.filter { variant in
            guard !variant.hasFailed, variant.origin != .engineThumbnail else { return false }
            if !engineAvailable, variant.requiresEngine || variant.format?.kind == .stream { return false }
            return true
        }
        var order: [MediaVariant] = []
        while !remaining.isEmpty, order.count < 6 {
            guard let id = VariantRanker.best(remaining), let index = remaining.firstIndex(where: { $0.id == id }) else { break }
            order.append(remaining.remove(at: index))
        }
        if order.isEmpty, let thumb = item.variants.first(where: { $0.origin == .engineThumbnail }) { order.append(thumb) }
        return order
    }

    /// The version Preview, Quick Look, Copy Image and the editors show: the one a save tries first, whatever its address
    /// (a `data:` or `blob:` picture too), never a placeholder after it; one only an engine fetches is left to a save (S20-1).
    public static func previewVariant(_ item: MediaItem) -> MediaVariant? {
        attemptOrder(item).first { !$0.requiresEngine }
    }

    func request(for variant: MediaVariant, item: MediaItem, context: SaveContext) -> GatedRequest {
        var headers = RequestContext(
            accept: item.kind == .image || item.kind == .animatedImage ? RequestContext.imageAccept : RequestContext.anyAccept,
            userAgent: context.userAgent
        )
        switch item.source {
        case let .web(web):
            headers.referer = URLNormalizer.referer(for: variant.url, from: web.frameURL ?? web.pageURL)
            if URLNormalizer.mayCarryCookies(variant.url, page: web.pageURL, frame: web.frameURL) {
                headers.cookieHeader = context.cookies.header(for: variant.url)
            }
        case let .engine(engine):
            for (name, value) in engine.headers {
                if name.lowercased() == "user-agent" { headers.userAgent = value } else { headers.extraHeaders[name] = value }
            }
            if !engine.isInstagram, let source = engine.sourceURL {
                headers.referer = URLNormalizer.referer(for: variant.url, from: source)
            }
        }
        return .get(variant.url, purpose: .save, context: headers)
    }

    public static func decodeDataURI(_ text: String) -> Data? {
        guard let comma = text.firstIndex(of: ",") else { return nil }
        let header = text[..<comma]
        let payload = String(text[text.index(after: comma)...])
        if header.contains(";base64") { return Data(base64Encoded: payload, options: .ignoreUnknownCharacters) }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }

    static func parseHTTPDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    // MARK: Finalize

    func finalize(_ conversion: ConversionResult, item: MediaItem, sourceURL: URL?, lastModified: Date?, target: SaveTarget,
                  settings: SaveSettings, index: Int, saveDate: Date, nameOverride: String? = nil,
                  original: (file: URL, sha256: String)? = nil) async -> (SaveOutcome, String?)
    {
        let manager = FileManager.default
        // A video or audio format chosen by hand is kept (without a metadata file); everything else follows the layout.
        let chosenByHand = settings.conversion.keepDownloadedMedia && [.video, .audio].contains(conversion.format.kind)
        guard target.layout.allows(conversion.format) || chosenByHand else {
            return (.skipped("\(conversion.format.label) files are not kept in the Archive layout."), nil)
        }
        let sha: String
        let size: Int64
        do {
            // The download's checksum when it is saved as it came, so a large video is read once.
            sha = try original.flatMap { $0.file == conversion.url ? $0.sha256 : nil } ?? FileHasher.sha256(of: conversion.url)
            size = Int64((try manager.attributesOfItem(atPath: conversion.url.path)[.size] as? NSNumber)?.int64Value ?? 0)
        } catch {
            return (.failed(error.localizedDescription), nil)
        }
        guard size > 0 else { return (.failed("The downloaded file was empty."), nil) }

        // Only folders below the chosen save folder are created. A save folder that is gone (renamed or moved in the
        // Finder, a disk that is not connected) is never made again somewhere the person would not look (R-1702).
        var isFolder: ObjCBool = false
        guard manager.fileExists(atPath: target.folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            return (.failed("The folder “\(target.folder.lastPathComponent)” is missing. Choose it again in the Library."), nil)
        }
        if target.accountFolderExisted, let account = target.accountFolder,
           !manager.fileExists(atPath: account.path, isDirectory: &isFolder) || !isFolder.boolValue || FileFlags.isInTrash(account)
        {
            return (.failed("The folder “\(account.lastPathComponent)” was moved, renamed or moved to the Trash while saving."), nil)
        }
        let folder = ArchivePlanner.folder(for: item, target: target, settings: settings)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return (.failed("The folder could not be created: \(error.localizedDescription)"), nil)
        }
        var pixelSize = conversion.pixelSize
        var duration = conversion.duration
        if pixelSize == nil || duration == nil, conversion.format.kind == .video {
            let info = await LocalVideoInfo.load(conversion.url)
            pixelSize = pixelSize ?? info.size
            duration = duration ?? info.duration
        }
        var info = FinalFileInfo(format: conversion.format, sha256: sha, pixelSize: pixelSize, duration: duration, sourceURL: sourceURL,
                                 lastModified: lastModified, originalName: nil, note: conversion.note)
        if case .engine = item.source {} else {
            info.originalName = sourceURL.flatMap { URLNormalizer.baseName(of: $0) }
        }

        // Metadata files belong to the archive's formats only (R-1502); a WebM or audio file chosen by hand goes without one.
        let writesSidecar = target.layout == .archive && Self.archiveFormats.contains(info.format)
        // An existing account folder is searched whole in either layout (D-78): its files may sit in any subfolder.
        let (scope, scopeIsAccount) = Self.duplicateScope(of: folder, target: target, item: item)
        func existingCopy() async -> (SaveOutcome, String?)? {
            guard let existing = await self.index.duplicate(sha256: sha, size: size, in: scope, recursive: scopeIsAccount)
            else { return nil }
            if writesSidecar {
                let sidecarURL = Sidecar.sidecarURL(for: existing)
                if !manager.fileExists(atPath: sidecarURL.path) {
                    let sidecar = ArchivePlanner.sidecar(for: item, info: info, target: target, settings: settings)
                    // lint:allow silent-write filling in a missing metadata file for a copy that exists is best effort
                    try? sidecar.encoded().write(to: sidecarURL, options: .atomic)
                }
            }
            return (.duplicate(existing), "Already saved as \(existing.lastPathComponent)")
        }
        if let found = await existingCopy() { return found }
        while !(await self.index.reserve(sha256: sha, in: scope)) {
            // Identical content is being placed by another save right now; it becomes this one's original.
            try? await Task.sleep(for: .milliseconds(100))
            if let found = await existingCopy() { return found }
        }
        // Another save may have placed the same content and given back its reservation between the first check and this
        // one's reservation: look once more while holding it.
        if let found = await existingCopy() {
            await self.index.unreserve(sha256: sha, in: scope)
            return found
        }
        let outcome = await placeNew()
        await self.index.unreserve(sha256: sha, in: scope)
        return outcome

        func placeNew() async -> (SaveOutcome, String?) {
            let name = ArchivePlanner.fileName(for: item, info: info, layout: target.layout, settings: settings, index: index,
                                               saveDate: saveDate, override: nameOverride)
            let placed: URL
            do {
                guard let result = try place(conversion.url, in: folder, name: name, conflict: settings.conflict) else {
                    return (.skipped("A different file named \(name) already exists."), nil)
                }
                placed = result
            } catch {
                return (.failed("The file could not be written: \(error.localizedDescription)"), nil)
            }
            let date: Date? = switch item.source {
            case let .engine(engine): engine.date
            case .web: lastModified
            }
            if settings.setFileDates, let date {
                try? manager.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: placed.path)
            }
            if settings.setWhereFroms {
                var froms: [String] = []
                if let sourceURL, sourceURL.scheme == "https" || sourceURL.scheme == "http" { froms.append(sourceURL.absoluteString) }
                if let page = item.source.pageURL { froms.append(page.absoluteString) }
                Self.setWhereFroms(froms, on: placed)
            }
            if target.layout == .archive, !writesSidecar {
                await self.index.record(placed, sha256: sha, original: original?.sha256)
                return (.saved(placed), "Saved without a metadata file: \(info.format.label) is outside the archive's formats.")
            }
            if writesSidecar {
                let sidecar = ArchivePlanner.sidecar(for: item, info: info, target: target, settings: settings)
                do {
                    try sidecar.encoded().write(to: Sidecar.sidecarURL(for: placed), options: .atomic)
                } catch {
                    return (.saved(placed), "Saved, but the metadata file could not be written.")
                }
            }
            await self.index.record(placed, sha256: sha, original: original?.sha256)
            return (.saved(placed), conversion.note)
        }
    }

    /// Where a save into `folder` looks for a copy it already has: an account or site folder is searched whole, in
    /// either layout (D-78), any other folder by itself. The app asks the same before downloading (audit 5, B5-m2).
    public static func duplicateScope(of folder: URL, target: SaveTarget, item: MediaItem? = nil) -> (folder: URL, recursive: Bool) {
        // D-135: a highlight's item belongs in its highlight's folder even when the story it came from is saved elsewhere
        // in the account folder, so only that folder is searched.
        if target.autoSubfolders, case let .engine(context)? = item?.source, context.isInstagram, context.instagramSection == "highlights" {
            return (folder, false)
        }
        if target.searchesWholeFolder {
            // Save As: the chosen folder (or the entry's folder inside it) and everything below it.
            return (target.autoSubfolders ? accountFolder(folder, target: target) : target.folder, true)
        }
        let scopeIsAccount = (target.layout == .archive && target.autoSubfolders) || target.accountFolder != nil
        return scopeIsAccount ? (accountFolder(folder, target: target), true) : (folder, false)
    }

    /// Whether a file saved earlier at `saved` is a copy a save of `item` would find (and so need not download again).
    public static func wouldFind(_ saved: URL, item: MediaItem, target: SaveTarget, settings: SaveSettings) -> Bool {
        let (scope, recursive) = duplicateScope(of: ArchivePlanner.folder(for: item, target: target, settings: settings), target: target,
                                                item: item)
        let top = scope.standardizedFileURL.path, parent = saved.deletingLastPathComponent().standardizedFileURL.path
        let key = { (path: String) in path.precomposedStringWithCanonicalMapping.lowercased() }
        return recursive ? key(parent + "/").hasPrefix(key(top + "/")) : key(parent) == key(top)
    }

    static func accountFolder(_ folder: URL, target: SaveTarget) -> URL {
        if let accountFolder = target.accountFolder {
            let base = accountFolder.standardizedFileURL.path, path = folder.standardizedFileURL.path
            if path == base || path.hasPrefix(base + "/") { return accountFolder }
        }
        // The first folder below the chosen root: the account or site folder.
        let rootComponents = target.folder.standardizedFileURL.pathComponents
        let components = folder.standardizedFileURL.pathComponents
        guard components.count > rootComponents.count else { return folder }
        return target.folder.appendingPathComponent(components[rootComponents.count], isDirectory: true)
    }

    /// "name 2.ext", shortening a name already at the length limit so the number always fits.
    static func numbered(stem: String, ext: String, attempt: Int) -> String {
        let suffix = " \(attempt)"
        var base = stem
        while !base.isEmpty {
            let name = FileNaming.fileName(stem: base + suffix, ext: ext)
            if (name as NSString).deletingPathExtension.hasSuffix(suffix) { return name }
            base.removeLast()
        }
        return FileNaming.fileName(stem: suffix.trimmingCharacters(in: .whitespaces), ext: ext)
    }

    /// Moves `file` into `folder` under `name` without ever overwriting. Returns nil when the
    /// conflict policy says to skip.
    func place(_ file: URL, in folder: URL, name: String, conflict: ConflictPolicy) throws -> URL? {
        let manager = FileManager.default
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        defer { try? manager.removeItem(at: staging) }
        let staged = staging.appendingPathComponent(name)
        try manager.moveItem(at: file, to: staged)
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        // A name another shot in the folder holds is taken too (D-120, audit 2026-11-21-11, A11-4).
        let shots = FolderOperations.shotStems(in: folder, leaving: [], isFile: MediaUnits.takesPartInUnits(name))
        for attempt in 1 ... 500 {
            let candidateName = attempt == 1 ? name : Self.numbered(stem: stem, ext: ext, attempt: attempt)
            let candidate = folder.appendingPathComponent(candidateName)
            // A metadata file left behind by a deleted file is never overwritten either (R-1402).
            if manager.fileExists(atPath: candidate.path) || manager.fileExists(atPath: Sidecar.sidecarURL(for: candidate).path)
                || shots.contains((candidateName as NSString).deletingPathExtension.lowercased())
            {
                if conflict == .skip { return nil }
                continue
            }
            // Saves run in parallel, and moveItem replaces a file another save placed after the check above;
            // an exclusive rename fails instead, so two items with the same name both keep their files.
            if renamex_np(staged.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            let code = errno
            if code == EEXIST {
                if conflict == .skip { return nil }
                continue
            }
            // Another disk, or one without exclusive renames (exFAT, FAT): a move, which fails on a name taken since
            // (audit 2026-11-21-12, A12-m2).
            guard code == EXDEV || code == ENOTSUP || code == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            do {
                try manager.moveItem(at: staged, to: candidate)
                return candidate
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    static func setWhereFroms(_ urls: [String], on file: URL) {
        guard !urls.isEmpty,
              let data = try? PropertyListSerialization.data(fromPropertyList: urls, format: .binary, options: 0)
        else { return }
        _ = data.withUnsafeBytes { buffer in
            setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", buffer.baseAddress, data.count, 0, 0)
        }
    }
}
