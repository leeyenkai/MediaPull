import Accelerate
import CryptoKit
import Foundation

/// Embeddings on disk: `<name>.vec` holds half-precision rows back to back, `<name>.ids` the 32-byte id of each row.
/// Appended as files are analysed, read whole for search (benchmark: 4 ms for 50,000 rows), never inside a library folder (D-60).
public actor VectorStore {
    public let dimension: Int
    let vectorURL: URL
    let idURL: URL
    let excludeFromBackup: Bool
    var ids: [Data] = []
    var rowByID: [Data: Int] = [:]
    var vectors: [UInt16] = []

    public init(folder: URL, name: String, dimension: Int, excludeFromBackup: Bool = false) {
        self.dimension = dimension
        self.excludeFromBackup = excludeFromBackup
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        vectorURL = folder.appendingPathComponent("\(name).vec")
        idURL = folder.appendingPathComponent("\(name).ids")
        let read = Self.read(idURL: idURL, vectorURL: vectorURL, dimension: dimension)
        ids = read.ids
        vectors = read.vectors
        rowByID = Dictionary(read.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { _, b in b })
        let rows = read.ids.count
        // A torn append leaves one file longer than the other; later rows must line up again.
        if read.idBytes != rows * 32 {
            Self.truncate(idURL, to: rows * 32)
        }
        if read.vectorBytes != rows * dimension * 2 {
            Self.truncate(vectorURL, to: rows * dimension * 2)
        }
        if excludeFromBackup {
            for url in [vectorURL, idURL] {
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                Self.exclude(url)
            }
        }
    }

    /// The rows both files hold, and each file's length.
    static func read(idURL: URL, vectorURL: URL, dimension: Int) -> (ids: [Data], vectors: [UInt16], idBytes: Int, vectorBytes: Int) {
        let idData = (try? Data(contentsOf: idURL)) ?? Data()
        let vecData = (try? Data(contentsOf: vectorURL)) ?? Data()
        let rows = min(idData.count / 32, vecData.count / (dimension * 2))
        var ids: [Data] = []
        ids.reserveCapacity(rows)
        for r in 0 ..< rows {
            ids.append(idData.subdata(in: r * 32 ..< (r + 1) * 32))
        }
        var vectors = [UInt16](repeating: 0, count: rows * dimension)
        vectors
            .withUnsafeMutableBytes { dst in vecData.withUnsafeBytes { src in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[0 ..< rows * dimension * 2]))
            } }
        return (ids, vectors, idData.count, vecData.count)
    }

    static func exclude(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }

    static func truncate(_ url: URL, to length: Int) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        try? handle.truncate(atOffset: UInt64(length))
        try? handle.close()
    }

    public static func id(_ key: String) -> Data {
        Data(SHA256.hash(data: Data(key.utf8)))
    }

    public var count: Int {
        ids.count
    }

    public func contains(_ key: String) -> Bool {
        rowByID[Self.id(key)] != nil
    }

    /// Adds or replaces the vector for `key`, returning its row; nil when a new row could not be written (a full disk), so
    /// nothing points at a row that would be empty after the next launch.
    @discardableResult
    public func put(_ key: String, _ vector: [Float]) -> Int? {
        precondition(vector.count == dimension)
        let id = Self.id(key)
        let half = Half.bits(vector)
        if let row = rowByID[id] {
            vectors.replaceSubrange(row * dimension ..< (row + 1) * dimension, with: half)
            // In place: Analyse Again replaces every face vector, and rewriting the whole file for each would not scale.
            if !write(half.withUnsafeBufferPointer { Data(buffer: $0) }, to: vectorURL, at: row * dimension * 2) {
                rewrite()
            }
            return row
        }
        let row = ids.count
        guard append(row: row, id: id, vector: half) else { return nil }
        ids.append(id)
        vectors.append(contentsOf: half)
        rowByID[id] = row
        return row
    }

    public func vector(_ key: String) -> [Float]? {
        guard let row = rowByID[Self.id(key)] else { return nil }
        return vector(row: row)
    }

    public func vector(row: Int) -> [Float]? {
        guard row >= 0, row < ids.count else { return nil }
        return vectors.withUnsafeBytes { Half.floats($0.baseAddress! + row * dimension * 2, count: dimension) }
    }

    /// Cosine similarity of every stored row to `query` (rows and query are unit length), keyed by row.
    public func similarities(to query: [Float]) -> [Float] {
        let rows = ids.count
        guard rows > 0, query.count == dimension else { return [] }
        var out = [Float](repeating: 0, count: rows)
        let chunk = 4096
        var buffer = [Float](repeating: 0, count: chunk * dimension)
        var start = 0
        while start < rows {
            let n = min(chunk, rows - start)
            vectors.withUnsafeBufferPointer { half in
                buffer.withUnsafeMutableBufferPointer { full in
                    var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: half.baseAddress! + start * dimension), height: 1,
                                            width: vImagePixelCount(n * dimension), rowBytes: n * dimension * 2)
                    var dst = vImage_Buffer(
                        data: full.baseAddress!,
                        height: 1,
                        width: vImagePixelCount(n * dimension),
                        rowBytes: n * dimension * 4
                    )
                    vImageConvert_Planar16FtoPlanarF(&src, &dst, 0)
                }
            }
            out.withUnsafeMutableBufferPointer { o in
                vDSP_mmul(buffer, 1, query, 1, o.baseAddress! + start, 1, vDSP_Length(n), 1, vDSP_Length(dimension))
            }
            start += n
        }
        return out
    }

    /// Similarity of `query` to each key that has a vector.
    public func similarities(to query: [Float], keys: [String]) -> [String: Float] {
        let all = similarities(to: query)
        var out: [String: Float] = [:]
        for key in keys {
            if let row = rowByID[Self.id(key)], row < all.count {
                out[key] = all[row]
            }
        }
        return out
    }

    /// Removes the rows for `keys` and rewrites both files without them (files that are gone, D-60, D-61).
    public func remove(_ keys: [String]) {
        let doomed = Set(keys.map(Self.id)).intersection(rowByID.keys)
        guard !doomed.isEmpty else { return }
        var keptIDs: [Data] = []
        var keptVectors: [UInt16] = []
        keptIDs.reserveCapacity(ids.count - doomed.count)
        keptVectors.reserveCapacity((ids.count - doomed.count) * dimension)
        for (row, id) in ids.enumerated() where !doomed.contains(id) {
            keptIDs.append(id)
            keptVectors.append(contentsOf: vectors[row * dimension ..< (row + 1) * dimension])
        }
        ids = keptIDs
        vectors = keptVectors
        rowByID = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { _, b in b })
        rewrite()
    }

    public func deleteAll() {
        ids = []
        vectors = []
        rowByID = [:]
        try? FileManager.default.removeItem(at: vectorURL)
        try? FileManager.default.removeItem(at: idURL)
    }

    /// Writes row `row` at its own offset in both files, so rows stay aligned even after an earlier write failed.
    /// When the vector cannot be written, the id is taken back so the files never disagree.
    func append(row: Int, id: Data, vector: [UInt16]) -> Bool {
        guard write(id, to: idURL, at: row * 32) else {
            Self.truncate(idURL, to: row * 32)
            return false
        }
        if !write(vector.withUnsafeBufferPointer { Data(buffer: $0) }, to: vectorURL, at: row * dimension * 2) {
            Self.truncate(idURL, to: row * 32)
            Self.truncate(vectorURL, to: row * dimension * 2)
            return false
        }
        return true
    }

    func write(_ data: Data, to url: URL, at offset: Int) -> Bool {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return false }
            // Face files lose the exclusion whenever they are made again (D-61).
            if excludeFromBackup {
                Self.exclude(url)
            }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    func rewrite() {
        // Both files are written beside the old ones first and replace them only when both are whole, so a full disk never
        // leaves new ids with old vectors, every row then taking a neighbour's vector (audit 2026-12-16-12, E12-1). The
        // ids are joined once, not added one by one to a growing copy (E11-1).
        let newIDs = idURL.appendingPathExtension("new"), newVectors = vectorURL.appendingPathExtension("new")
        do {
            try vectors.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: newVectors)
            try Data(ids.joined()).write(to: newIDs)
            guard rename(newVectors.path, vectorURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            // lint:allow silent-write a rename within one folder needs no space, so it does not fail where the writes succeeded
            _ = rename(newIDs.path, idURL.path)
        } catch {
            // lint:allow silent-write a failed rewrite keeps the old files, which load aligned (see init); vectors are made again
            try? FileManager.default.removeItem(at: newVectors)
            // lint:allow silent-write as above
            try? FileManager.default.removeItem(at: newIDs)
            // Memory follows the files kept, so later rows are written where the files have them (audit 2026-12-16-13,
            // E13-2). The rows not removed stay as orphans no key reaches, until Delete All (E14-2).
            let kept = Self.read(idURL: idURL, vectorURL: vectorURL, dimension: dimension)
            ids = kept.ids
            vectors = kept.vectors
            rowByID = Dictionary(kept.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { _, b in b })
        }
        // An atomic write replaces the file, and the exclusion with it.
        if excludeFromBackup {
            Self.exclude(idURL)
            Self.exclude(vectorURL)
        }
    }
}
