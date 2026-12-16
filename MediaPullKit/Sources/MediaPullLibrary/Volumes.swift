import Foundation

/// A drive plugged into the Mac (R-4301).
public struct DriveInfo: Sendable, Hashable, Identifiable {
    public var url: URL
    public var name: String
    /// The volume's UUID; exFAT and FAT cards have one too (spike S3).
    public var uuid: String?
    public var isReadOnly: Bool
    /// A camera card: a `DCIM` folder at its top (R-4303).
    public var isCameraCard: Bool

    public var id: String { uuid ?? url.path }

    public init(url: URL, name: String, uuid: String?, isReadOnly: Bool, isCameraCard: Bool) {
        self.url = url
        self.name = name
        self.uuid = uuid
        self.isReadOnly = isReadOnly
        self.isCameraCard = isCameraCard
    }
}

/// Mounted volumes, told apart by UUID, never by name (R-4305).
public enum Volumes {
    static let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeUUIDStringKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey,
        .volumeIsLocalKey, .volumeIsBrowsableKey, .volumeIsReadOnlyKey, .volumeIsRootFileSystemKey,
    ]

    /// Drives a person plugs in: ejectable, removable or external, local and browsable, never the startup disk.
    public static func drives() -> [DriveInfo] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap(drive).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func drive(_ url: URL) -> DriveInfo? {
        guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsRootFileSystem != true,
              values.volumeIsLocal != false, values.volumeIsBrowsable != false,
              values.volumeIsEjectable == true || values.volumeIsRemovable == true || values.volumeIsInternal == false
        else { return nil }
        var isFolder: ObjCBool = false
        let dcim = url.appendingPathComponent("DCIM").path
        let card = FileManager.default.fileExists(atPath: dcim, isDirectory: &isFolder) && isFolder.boolValue
        return DriveInfo(url: url, name: values.volumeName ?? url.lastPathComponent, uuid: values.volumeUUIDString,
                         isReadOnly: values.volumeIsReadOnly == true, isCameraCard: card)
    }

    /// The UUID of the volume `url` is on, or nil when it is not there.
    public static func uuid(of url: URL) -> String? {
        (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }

    /// `/Volumes/<name>` for a path on a mounted or unmounted drive, or nil for the startup disk.
    public static func mountPoint(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.first == "Volumes", parts.count > 1 else { return nil }
        return "/Volumes/\(parts[1])"
    }

    /// Whether a file the analysis knows, missing from its scanned listing, is gone for good. Under a folder that was listed,
    /// yes, but on a drive only when the drive mounted there is the one drive ever seen there: a card of the same name
    /// (every Canon card is EOS_DIGITAL) lists without the first card's files (R-4305, audit 2026-12-14-2, R2-M1). A folder
    /// that cannot be listed proves nothing; outside every scanned folder, only recent folders are remembered.
    public static func analysisIsGone(_ path: String, reachable: [String], unreachable: [String], holding: [String],
                                      keep: [String], seen: [String: Set<String>], mountedUUID: (String) -> String?) -> Bool
    {
        let onDrive = mountPoint(of: path) != nil
        if reachable.contains(where: { path.hasPrefix($0 + "/") }) {
            // Off the drives, a file the listing missed is gone only if it is not there now: a move or rename made while
            // the scan was listing puts the analysis under a path the listing never saw (audit 2026-12-14-4, D-138).
            let root = reachable.filter { path.hasPrefix($0 + "/") }.max { $0.count < $1.count }
            return onDrive ? isGone(path, seen: seen, mountedUUID: mountedUUID) : !existsAsSpelled(path, below: root)
        }
        if unreachable.contains(where: { path.hasPrefix($0 + "/") }) { return false }
        if holding.contains(where: { path.hasPrefix($0 + "/") }) { return false }
        guard keep.contains(where: { path.hasPrefix($0 + "/") }) else { return true }
        return isGone(path, seen: seen, mountedUUID: mountedUUID)
    }

    /// Whether a path that is missing is gone for good (R-4305): only when the drive mounted where it was is the one drive
    /// ever seen there; with another drive of the same name, or one never seen, it is kept. Off the drives, it is gone.
    public static func isGone(_ path: String, seen: [String: Set<String>], mountedUUID: (String) -> String?) -> Bool {
        // On a drive, every folder below the mount point is spelled as it is now, as off the drives (A17-3).
        if existsAsSpelled(path, below: mountPoint(of: path)) { return false }
        guard let mount = mountPoint(of: path) else { return true }
        guard let current = mountedUUID(mount) else { return false }
        return seen[mount] == [current]
    }
}

extension Volumes {
    /// Whether a file is there under this very name: on a volume that ignores case, a file renamed `Beach.JPG` → `beach.jpg`
    /// still answers to the old spelling, and its analysis would stay under both (audit 2026-12-16-15, B15-1). With `root`,
    /// every folder below it is checked too, for a folder renamed by case (round 16, B16-1); never the root and above, whose
    /// names (a drive's mount point) need not be what they are called.
    static func existsAsSpelled(_ path: String, below root: String? = nil) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        var url = URL(fileURLWithPath: path)
        let stop = root.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        repeat {
            if let name = (try? url.resourceValues(forKeys: [.nameKey]))?.name, name != url.lastPathComponent { return false }
            url = url.deletingLastPathComponent()
        } while stop.map { url.standardizedFileURL.path.count > $0.count && url.path != "/" } ?? false
        return true
    }
}

/// The volumes seen at each mount point (`/Volumes/<name>` → UUIDs), kept in Application Support (R-4305).
public final class VolumeTable: @unchecked Sendable {
    private let url: URL?
    private let lock = NSLock()
    private var seen: [String: Set<String>]

    public init(url: URL?) {
        self.url = url
        seen = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: Set<String>].self, from: $0) } ?? [:]
    }

    public var snapshot: [String: Set<String>] {
        lock.withLock { seen }
    }

    /// Notes the drives mounted now.
    public func note(_ drives: [DriveInfo]) {
        let changed = lock.withLock { () -> Bool in
            var changed = false
            for drive in drives {
                guard let uuid = drive.uuid else { continue }
                changed = seen[drive.url.path, default: []].insert(uuid).inserted || changed
            }
            return changed
        }
        guard changed, let url, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // lint:allow silent-write MediaPull's own table; without it nothing is pruned on drives
        try? data.write(to: url, options: .atomic)
    }
}
