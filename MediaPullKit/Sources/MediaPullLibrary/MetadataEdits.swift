import Foundation
import MediaPullCore
import MediaPullMedia
import MediaPullNet

/// A file a metadata edit wrote again in place: its new content, so analysis can follow it (R-4506).
public struct RewrittenFile: Sendable, Equatable {
    public var path: String
    /// The content before, read just before it was replaced, so analysis follows the right content even when another
    /// change to the same file was under way (R-4506).
    public var previous: String?
    public var sha256: String
    public var size: Int64
    public var modified: Date
}

/// What a metadata edit did (section 45).
public struct MetadataEditResult: Sendable {
    /// Nil when nothing changed.
    public var entry: JournalEntry?
    public var rewritten: [RewrittenFile] = []
    /// `.xmp` files written, so listings read them again.
    public var xmpWritten: [String] = []
    /// One line per file left as it was, with why.
    public var skipped: [String] = []
    /// Files changed (a unit counts once).
    public var changed = 0
    /// Stopped part way (Cancel, Quit): what was done is recorded and can be undone (R-4505).
    public var stopped = false
}

public extension OperationJournal {
    /// Where an item's values live: its own file, for JPEG and HEIC with no `.xmp` beside them, else its `.xmp` (R-4502).
    struct MetadataPlace: Sendable, Equatable {
        /// The image files written in place (the lead and any image member), or none when `xmp` is used.
        public var files: [URL]
        public var xmp: URL?
        /// A MediaPull metadata file beside the item: its date is the post's (R-4504).
        public var hasMetadataFile: Bool
    }

    static func place(of lead: URL, names: [String]) -> MetadataPlace {
        let folder = lead.deletingLastPathComponent()
        let companions = MediaUnits.companions(ofLead: lead.lastPathComponent, in: names).map { folder.appendingPathComponent($0) }
        let images = [lead] + companions.filter { MediaFormat.fromExtension($0.pathExtension)?.kind == .image }
        let hasXMP = companions.contains { $0.pathExtension.lowercased() == "xmp" }
        let hasJSON = companions.contains { $0.pathExtension.lowercased() == "json" }
            || names.contains(Sidecar.sidecarURL(for: lead).lastPathComponent)
        if hasXMP || !images.allSatisfy(MetadataWriter.writesInFile) {
            return MetadataPlace(files: [], xmp: MetadataWriter.xmpURL(for: lead, existing: names), hasMetadataFile: hasJSON)
        }
        return MetadataPlace(files: images, xmp: nil, hasMetadataFile: hasJSON)
    }

    /// The values MediaPull shows for an item: its file's, with its `.xmp` over them (R-4502).
    /// `names`: the folder's names, when the caller has them (a batch lists each folder once, F22-2).
    static func currentValues(of lead: URL, place: MetadataPlace, names known: [String]? = nil) -> MetadataValues {
        let own = MetadataWriter.values(of: lead)
        guard let xmp = place.xmp else { return own }
        // A RAW's `.xmp` is the RAW's alone: an export of its name shows its own values, as the listing does (A21-1).
        let names = known ?? (try? FileManager.default.contentsOfDirectory(atPath: lead.deletingLastPathComponent().path)) ?? []
        guard MediaUnits.readsEditFiles(of: lead.lastPathComponent, in: names),
              let over = MetadataWriter.values(ofXMPAt: xmp) else { return own }
        return own.merging(over)
    }

    /// Applies `edit` to each item (a lead file; its unit comes along) as one change ⌘Z takes back (R-4501 to R-4505).
    /// Each file is written beside itself and checked before it replaces the original; an item whose file cannot be
    /// written in place losslessly gets a `.xmp` instead.
    /// `replaced` is told of each file as soon as it is replaced, so analysis follows it then, not at the end of a long
    /// batch that a crash could cut short (D-126).
    func editMetadata(_ items: [URL], _ edit: MetadataEdit, title: String,
                      progress: @Sendable (_ done: Int, _ total: Int) -> Void = { _, _ in },
                      replaced: @Sendable (RewrittenFile) -> Void = { _ in }) -> MetadataEditResult
    {
        var result = MetadataEditResult()
        let folders = Set(items.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        let root = folders.count == 1 ? folders.first! : Self.commonFolder(Array(folders))
        var entry = JournalEntry(id: UUID(), title: title, root: root, date: Date(), steps: [], failures: [], undone: false,
                                 finished: false)
        // Each folder listed once, its names by stem: an item only looks at the names that share its own.
        var listed: [String: [String: [String]]] = [:]
        for (number, lead) in items.enumerated() {
            // Stopped between photos, never part way through one (R-3807).
            if Task.isCancelled || stopsAfter.map({ number >= $0 }) == true {
                result.stopped = true
                break
            }
            progress(number, items.count)
            let folder = lead.deletingLastPathComponent()
            let byStem = listed[folder.path] ?? Dictionary(grouping: (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []) {
                Self.stem(of: $0)
            }
            listed[folder.path] = byStem
            let names = byStem[Self.stem(of: lead.lastPathComponent)] ?? []
            guard fm.fileExists(atPath: lead.path) else {
                result.skipped.append("“\(lead.lastPathComponent)” is no longer there.")
                continue
            }
            guard MediaFormat.fromExtension(lead.pathExtension)?.kind == .image, !MediaFormat.isSequenceExtension(lead.pathExtension) else {
                result.skipped.append("“\(lead.lastPathComponent)” is not a photo; only photos can be changed for now.")
                continue
            }
            let place = Self.place(of: lead, names: names)
            if edit.field == .taken, place.hasMetadataFile {
                result.skipped.append("“\(lead.lastPathComponent)” keeps the date of its post.")
                continue
            }
            if let locked = ([lead] + place.files + [place.xmp].compactMap(\.self)).first(where: Self.isLocked) {
                result.skipped.append("“\(locked.lastPathComponent)” is locked in the Finder; unlock it to change its details.")
                continue
            }
            if place.xmp != nil, let other = Self.sharesXMP(lead, names: names) {
                result.skipped.append("“\(lead.lastPathComponent)” has the same name as “\(other)”, so a .xmp beside it would belong "
                    + "to both. Rename one of them first.")
                continue
            }
            let current = Self.currentValues(of: lead, place: place, names: names)
            // Written in place, each member that holds the values is judged on its own (R-4501, audit A3-7).
            let changes = place.xmp == nil && place.files.count > 1
                ? place.files.contains { edit.apply(to: MetadataWriter.values(of: $0)) != nil }
                : edit.apply(to: current) != nil
            guard changes else {
                // Said, so a photo in a batch is never left without a word.
                if case .shiftDate = edit, current.taken?.isEmpty ?? true {
                    result.skipped.append("“\(lead.lastPathComponent)” records no date to shift.")
                } else if case .timeZone = edit, current.taken?.isEmpty ?? true {
                    result.skipped.append("“\(lead.lastPathComponent)” records no date to give a time zone.")
                }
                continue
            }
            let alreadyReplaced = result.rewritten.count
            do {
                if place.xmp == nil, try writeInPlace(place.files, edit, entry: &entry, result: &result) {
                    result.changed += 1
                    for file in result.rewritten[alreadyReplaced...] {
                        replaced(file)
                    }
                    continue
                }
                // Not written in place (the format, or the picture could not be proven the same): a `.xmp`, unless
                // another photo of this name would share it.
                if place.xmp == nil, let other = Self.sharesXMP(lead, names: names) {
                    result.skipped.append("“\(lead.lastPathComponent)” has the same name as “\(other)”, so a .xmp beside it would "
                        + "belong to both. Rename one of them first.")
                    continue
                }
                let xmp = place.xmp ?? MetadataWriter.xmpURL(for: lead, existing: names)
                // A unit that fell back to a `.xmp` because a member could not be written in place: the values of the
                // member that needed the change, when the lead did not (audit 2026-11-21-4, A4-11).
                let values = edit.apply(to: current) ?? place.files.lazy.compactMap { edit.apply(to: MetadataWriter.values(of: $0)) }.first
                if try writeXMP(xmp, values: values, entry: &entry, result: &result) { result.changed += 1 }
            } catch let partial as PartlyChanged {
                result.changed += 1
                for file in result.rewritten[alreadyReplaced...] {
                    replaced(file)
                }
                result.skipped.append("Only part of “\(lead.lastPathComponent)” was changed (\(partial.reason)); ⌘Z takes it back.")
            } catch {
                result.skipped.append("“\(lead.lastPathComponent)” was left as it was: \(error.localizedDescription)")
            }
        }
        progress(items.count, items.count)
        entry.photos = result.changed
        entry.finished = true
        // Hidden names still there (a swap that could not finish) stay recorded, so they are settled at the next launch.
        entry.swaps = entry.swaps?.filter { fm.fileExists(atPath: $0.key) }
        if entry.swaps?.isEmpty == true { entry.swaps = nil }
        saveRemade()
        guard !entry.steps.isEmpty else { return result }
        if !save(entry) { result.skipped.append(Self.unsavedNote) }
        result.entry = entry
        return result
    }

    /// A file the Finder locks (or one only appended to) cannot be replaced.
    static func isLocked(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.immutable] as? Bool) == true || (attributes?[.appendOnly] as? Bool) == true
    }

    /// A name up to its first dot, in lower case: every name an item's unit, `.xmp` and metadata files can have
    /// (`IMG_1.CR3`, `IMG_1.xmp`, `IMG_1.JPG.json`) shares it with the item, so an index by it holds all of them.
    static func stem(of name: String) -> String {
        String(name.lowercased().prefix { $0 != "." })
    }

    /// Another shot in the folder with the item's name but not of its unit (a photo, RAW file or clip; a video or audio
    /// file is none and reads no `.xmp`, D-151 (7)): a `<name>.xmp` would be read for both. None when the item's shot owns
    /// the edit files of its stem, as the stem's only RAW does beside an export (D-154 (7), A18-4).
    static func sharesXMP(_ lead: URL, names: [String]) -> String? {
        let stem = lead.deletingPathExtension().lastPathComponent.lowercased()
        let members = Set(([lead.lastPathComponent] + MediaUnits.companions(ofLead: lead.lastPathComponent, in: names)).map {
            $0.lowercased()
        })
        let others = names.filter { name in
            let lowered = name.lowercased()
            return (name as NSString).deletingPathExtension.lowercased() == stem && !members.contains(lowered)
                && MediaUnits.takesPartInUnits(name) && !MediaUnits.sideExtensions.contains((name as NSString).pathExtension.lowercased())
        }
        return MediaUnits.ownsEditFiles(members, besides: others) ? nil : others.first
    }

    /// The folder holding all of these.
    static func commonFolder(_ folders: [String]) -> String {
        var common = folders.first.map { $0.split(separator: "/").map(String.init) } ?? []
        for folder in folders.dropFirst() {
            let parts = folder.split(separator: "/").map(String.init)
            common = Array(zip(common, parts).prefix { $0 == $1 }.map(\.0))
        }
        return "/" + common.joined(separator: "/")
    }
}

extension OperationJournal {
    /// Writes each file of a unit beside itself and checks it; only when every one passed are they put in place. False
    /// (nothing changed) when one could not be written losslessly, so the caller writes a `.xmp` instead.
    func writeInPlace(_ files: [URL], _ edit: MetadataEdit, entry: inout JournalEntry, result: inout MetadataEditResult) throws -> Bool {
        var staged: [(file: URL, copy: URL, before: MetadataValues, after: MetadataValues, read: FileStamp?)] = []
        func discard() { for item in staged { try? fm.removeItem(at: item.copy) } }
        for file in files {
            let read = FileStamp(of: file)
            let current = MetadataWriter.values(of: file)
            guard let after = edit.apply(to: current) else { continue }
            let copy = Self.hiddenName(beside: file)
            do {
                try MetadataWriter.writeCopy(of: file, setting: after, to: copy)
            } catch MetadataWriter.Failure.pictureChanged, MetadataWriter.Failure.valuesNotKept {
                discard()
                return false
            } catch {
                discard()
                throw error
            }
            staged.append((file, copy, current.only(after.fields), after, read))
        }
        guard !staged.isEmpty else { return false }
        for (index, item) in staged.enumerated() {
            do {
                let written = try putInPlace(item.copy, over: item.file, step: .metadata(path: item.file.path, before: item.before,
                                                                                            after: item.after, made: false), entry: &entry,
                                             readAs: item.read)
                result.rewritten.append(written)
            } catch {
                // The ones already in place stay, recorded (⌘Z takes them back); the rest are not written.
                for rest in staged[(index + 1)...] { try? fm.removeItem(at: rest.copy) }
                try? fm.removeItem(at: item.copy)
                if index > 0 { throw PartlyChanged(reason: error.localizedDescription) }
                throw error
            }
        }
        return true
    }

    /// Writes `values` into the `.xmp` (made when there is none), as one recorded step.
    func writeXMP(_ xmp: URL, values: MetadataValues?, entry: inout JournalEntry, result: inout MetadataEditResult) throws -> Bool {
        guard let values else { return false }
        let read = FileStamp(of: xmp)
        let existing = try? Data(contentsOf: xmp)
        let before = existing.map { MetadataWriter.values(ofXMP: $0) } ?? MetadataValues()
        let data: Data
        do {
            data = try MetadataWriter.xmpData(setting: values, over: existing)
        } catch MetadataWriter.Failure.unreadable {
            // Named, so the person knows which file to look at (A6-4).
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey:
                "“\(xmp.lastPathComponent)” beside it cannot be read, so it is not written over"])
        }
        // Only the fields the `.xmp` held: Undo makes the others absent again, so the file's own values show.
        let step = JournalStep.metadata(path: xmp.path, before: before.only(values.fields), after: values, made: existing == nil)
        try writeXMPData(data, to: xmp, exists: existing != nil, step: step, entry: &entry, readAs: read)
        result.xmpWritten.append(xmp.path)
        return true
    }

    func writeXMPData(_ data: Data, to xmp: URL, exists: Bool, step: JournalStep?, entry: inout JournalEntry,
                      readAs read: FileStamp? = nil) throws
    {
        let copy = Self.hiddenName(beside: xmp)
        try FileOps.writeNew(data, to: copy)
        do {
            if exists {
                _ = try putInPlace(copy, over: xmp, step: step, entry: &entry, readAs: read)
            } else {
                if let step { record(step, entry: &entry) }
                do {
                    try FileOps.renameExclusive(copy, to: xmp)
                } catch {
                    if step != nil {
                        entry.steps.removeLast()
                        save(entry)
                    }
                    throw error
                }
                note(xmp.path, in: &entry)
            }
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
    }

    /// A new `.xmp` is placed with no swap: its record is saved now and then (a batch of thousands would otherwise
    /// rewrite it each time); a stop part way leaves only `.xmp` files the next edit overwrites.
    func record(_ step: JournalStep, entry: inout JournalEntry) {
        entry.steps.append(step)
        if Date().timeIntervalSince(lastEditSave) >= 0.5 || entry.steps.count <= 1 {
            save(entry)
            lastEditSave = Date()
        }
    }

    /// `.mediapull-edit-<id>.<ext>` beside `file`: hidden, and taken back at launch if left (R-4503).
    static func hiddenName(beside file: URL, was: Bool = false) -> URL {
        file.deletingLastPathComponent()
            .appendingPathComponent("\(editPrefix)\(UUID().uuidString)\(was ? "-was" : "").\(file.pathExtension)")
    }

    /// Puts the checked copy in the file's place (R-4503): the file's extended attributes, creation date and permissions
    /// go to the copy, the step is recorded, then the two swap names in one step where the drive can, else through a
    /// hidden name; the old bytes are then removed. Recorded before anything moves, so a stop part way is settled.
    func putInPlace(_ copy: URL, over file: URL, step: JournalStep?, entry: inout JournalEntry, readAs read: FileStamp? = nil) throws
        -> RewrittenFile
    {
        // Another app saved the file after it was read: putting the copy in its place would throw that save away, and the
        // old bytes are removed below (audit 2026-12-14-2, R2-B1, D-136).
        if let read, FileStamp(of: file) != read {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
                "“\(file.lastPathComponent)” changed while it was being edited, so it was left as it is. Try again"])
        }
        let identity = FileOps.identity(of: file)
        try Self.carryAttributes(from: file, to: copy)
        // Hashed before the swap: the copy is complete and checked; the file's own content just before it is replaced.
        let sha = try FileHasher.sha256(of: copy)
        let previous = try? FileHasher.sha256(of: file)
        let was = Self.hiddenName(beside: file, was: true)
        if entry.swaps == nil { entry.swaps = [:] }
        entry.swaps![copy.path] = file.path
        entry.swaps![was.path] = file.path
        if let step { entry.steps.append(step) }
        // A swap of names is one step: the record is saved now and then, not before every photo (a batch of thousands
        // would rewrite the whole record each time).
        if Date().timeIntervalSince(lastEditSave) >= 0.5 || entry.steps.count <= 1 {
            guard save(entry) else {
                if step != nil { entry.steps.removeLast() }
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The undo record could not be saved."])
            }
            lastEditSave = Date()
        }
        // Nothing moved after all (a rename refused): the step goes, so History never lists a change that was not made
        // (audit 2026-11-21-3, A3-6).
        func forget() {
            if step != nil { entry.steps.removeLast() }
            entry.swaps?[copy.path] = nil
            entry.swaps?[was.path] = nil
            save(entry)
        }
        let changedMeanwhile = CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
            "“\(file.lastPathComponent)” changed while it was being edited, so it was left as it is. Try again"])
        var swapped = true
        if renamex_np(copy.path, file.path, UInt32(RENAME_SWAP)) != 0 {
            swapped = false
            let code = errno
            guard code == ENOTSUP || code == EINVAL else {
                forget()
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            // exFAT, FAT: the file steps aside under a hidden name, so the record is saved first, always.
            guard save(entry) else {
                if step != nil { entry.steps.removeLast() }
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The undo record could not be saved."])
            }
            do {
                try FileOps.renameExclusive(file, to: was)
            } catch {
                forget()
                throw error
            }
            do {
                try FileOps.renameExclusive(copy, to: file)
            } catch {
                // Put back: then nothing changed. Else the swap stays recorded, to be settled. The error thrown is reported.
                if (try? FileOps.renameExclusive(was, to: file)) != nil { forget() } // lint:allow silent-write reported below
                throw error
            }
        }
        // The bytes now set aside must be the ones that were read: a save by another app between that check and the swap
        // goes back in its place, never deleted (audit 2026-12-14-3, D-137).
        if let read, FileStamp(of: swapped ? copy : was) != read {
            if swapped {
                if renamex_np(copy.path, file.path, UInt32(RENAME_SWAP)) == 0 {
                    try? fm.removeItem(at: copy)
                    forget()
                }
            } else if (try? FileOps.renameExclusive(file, to: copy)) != nil, (try? FileOps.renameExclusive(was, to: file)) != nil {
                try? fm.removeItem(at: copy)
                forget()
            }
            throw changedMeanwhile
        }
        // The old bytes (now under the copy's hidden name) go: the new file was proven to hold the same picture (D-125).
        try? fm.removeItem(at: copy)
        try? fm.removeItem(at: was)
        entry.swaps?[copy.path] = nil
        entry.swaps?[was.path] = nil
        noteReplaced(file.path, was: identity, in: &entry)
        // Its metadata file is written again too, as a new file: Undo and Redo know it by its new number as well, so it
        // goes back with its photo (audit 2026-12-14-3, D-137).
        let sidecar = Sidecar.sidecarURL(for: file)
        let sidecarWas = FileOps.identity(of: sidecar)
        Self.updateMetadataChecksum(of: file, to: sha)
        if sidecarWas != nil { noteReplaced(sidecar.path, was: sidecarWas, in: &entry) }
        // Read afresh (a URL keeps values it read before): what a scan will compare against.
        let attributes = try? fm.attributesOfItem(atPath: file.path)
        return RewrittenFile(path: file.path, previous: previous, sha256: sha, size: (attributes?[.size] as? NSNumber)?.int64Value ?? 0,
                             modified: attributes?[.modificationDate] as? Date ?? Date())
    }

    /// Finder tags and every other extended attribute, the creation date, permissions and flags travel to the new version.
    static func carryAttributes(from file: URL, to copy: URL) throws {
        let fm = FileManager.default
        let size = listxattr(file.path, nil, 0, XATTR_NOFOLLOW)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            let got = listxattr(file.path, &buffer, size, XATTR_NOFOLLOW)
            let names = got > 0
                ? buffer[0 ..< got].split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
                : []
            for name in names {
                let length = getxattr(file.path, name, nil, 0, 0, XATTR_NOFOLLOW)
                guard length >= 0 else { continue }
                var value = [UInt8](repeating: 0, count: length)
                guard getxattr(file.path, name, &value, length, 0, XATTR_NOFOLLOW) == length else { continue }
                setxattr(copy.path, name, value, length, 0, XATTR_NOFOLLOW)
            }
        }
        let attributes = try fm.attributesOfItem(atPath: file.path)
        var carried: [FileAttributeKey: Any] = [:]
        for key in [FileAttributeKey.creationDate, .posixPermissions, .immutable, .appendOnly, .extensionHidden] {
            if let value = attributes[key] { carried[key] = value }
        }
        try fm.setAttributes(carried, ofItemAtPath: copy.path)
    }

    /// A MediaPull metadata file's `sha256` follows its media's new content (R-4503); one without it is left alone.
    static func updateMetadataChecksum(of file: URL, to sha: String) {
        let sidecar = Sidecar.sidecarURL(for: file)
        guard let data = try? Data(contentsOf: sidecar),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["sha256"] is String,
              let updated = try? FileOps.metadata(of: file,
                                                  applying: FileOps.MetadataChange(values: ["sha256": .string(sha)], isCopy: false))
        else { return }
        // lint:allow silent-write Check Folder reports a checksum that did not follow
        try? updated.write(to: sidecar, options: .atomic)
    }

    /// Before anything else is done with a change: a metadata edit stopped part way is settled, so every photo is under
    /// its own name (R-4503). A photo that stepped aside comes back; leftover copies go.
    func settleSwaps(_ entry: inout JournalEntry) {
        guard let swaps = entry.swaps, !swaps.isEmpty else { return }
        // A photo that stepped aside first, so it gets its name back before a leftover copy is weighed.
        let ordered = swaps.sorted { $0.key.contains("-was.") && !$1.key.contains("-was.") }
        for (hidden, file) in ordered where fm.fileExists(atPath: hidden) {
            if hidden.contains("-was."), !fm.fileExists(atPath: file) {
                try? FileOps.renameExclusive(URL(fileURLWithPath: hidden), to: URL(fileURLWithPath: file)) // lint:allow silent-write
                // reported by the undo that follows, which finds the photo as it was
            } else if fm.fileExists(atPath: file) {
                try? fm.removeItem(atPath: hidden)
            }
        }
        entry.swaps = nil
        save(entry)
    }

    /// Undo and Redo of a metadata step: writes `values` back by the same writer and check, on the same file only
    /// (R-4505). A `.xmp` Undo leaves holding nothing goes to the Trash. `again`: Redo records the step anew.
    /// `expecting`: the values the file must still have (the step's after for Undo, its before for Redo); a file a later
    /// change gave other values is left as it is (D-93). `absent`: `.xmp` fields to leave empty again.
    func rewrite(_ path: String, with values: MetadataValues, expecting: MetadataValues, absent: Set<MetadataField> = [],
                 again: (before: MetadataValues, made: Bool)? = nil, entry: inout JournalEntry,
                 report: inout UndoReport) -> Bool
    {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        let isXMP = url.pathExtension.lowercased() == "xmp"
        // The photo a `.xmp` belongs to, by the same rule as the edit: the unit's lead among the folder's names, listed
        // once per Undo or Redo (audit 2026-11-21-5, A5-5).
        let lead: URL? = isXMP ? {
            let folder = url.deletingLastPathComponent()
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            let photos = listing(of: folder).filter { name in
                (name as NSString).deletingPathExtension.lowercased() == stem
                    && MediaFormat.fromExtension((name as NSString).pathExtension)?.kind == .image
            }
            return (MediaUnits.units(in: photos).first?.lead ?? photos.sorted().first).map { folder.appendingPathComponent($0) }
        }() : nil
        // Refused, as on the edit, when the photo or its `.xmp` is locked; checked before anything is made (A4-9, A5-4).
        if let locked = ([url] + [lead].compactMap(\.self)).first(where: Self.isLocked) {
            report.skipped.append("“\(locked.lastPathComponent)” is locked in the Finder, so it was left as it is.")
            return false
        }
        // Redo of a step whose `.xmp` Undo sent to the Trash, emptied: made again, only beside its photo (A5-3).
        if let again, again.made || again.before.isBlank, isXMP, !fm.fileExists(atPath: path) {
            guard lead != nil else {
                report.skipped.append("The photo of “\(name)” is no longer there.")
                return false
            }
            do {
                let data = try MetadataWriter.xmpData(setting: values, over: nil)
                try writeXMPData(data, to: url, exists: false, step: .metadata(path: path, before: again.before, after: values, made: true),
                                 entry: &entry)
                report.done += 1
                report.restored += 1
                return true
            } catch {
                report.skipped.append("“\(name)” was not written again: \(error.localizedDescription)")
                return false
            }
        }
        let read = FileStamp(of: url)
        let now = isXMP ? (MetadataWriter.values(ofXMPAt: url) ?? MetadataValues()) : MetadataWriter.values(of: url)
        // A Redo of a `.xmp` step whose field the `.xmp` did not hold before: it must not hold it now either, or a newer
        // edit gave it a value (audit 2026-11-21-6, A6-1).
        let added = again != nil && isXMP ? values.fields.subtracting(expecting.fields) : []
        guard isSame(path, in: entry, byNumber: true), now.agrees(with: expecting), now.fields.isDisjoint(with: added) else {
            report.skipped.append(fm.fileExists(atPath: path) ? "“\(name)” was changed since, so it was left as it is."
                : "“\(name)” is no longer there.")
            return false
        }
        do {
            if isXMP {
                let data = try MetadataWriter.xmpData(setting: values, absent: absent, over: try? Data(contentsOf: url))
                var trashed = false
                if again == nil, MetadataWriter.holdsNothing(data) {
                    // A `.xmp` that holds no tag at all now (MediaPull's or another app's) goes to the Trash, never
                    // deleted; one holding anything else is written (audit 2026-11-21-4, A4-1, A4-8). On a drive without
                    // a Trash it stays, emptied.
                    var inTrash: NSURL?
                    do {
                        try fm.trashItem(at: url, resultingItemURL: &inTrash)
                        trashed = true
                    } catch CocoaError.featureUnsupported {
                        trashed = false
                    }
                }
                if !trashed {
                    let step = again.map { JournalStep.metadata(path: path, before: $0.before, after: values, made: $0.made) }
                    try writeXMPData(data, to: url, exists: true, step: step, entry: &entry, readAs: read)
                }
            } else {
                let copy = Self.hiddenName(beside: url)
                try MetadataWriter.writeCopy(of: url, setting: values, to: copy)
                let step = again.map { JournalStep.metadata(path: path, before: $0.before, after: values, made: false) }
                do {
                    let file = try putInPlace(copy, over: url, step: step, entry: &entry, readAs: read)
                    report.rewritten.append(file)
                    onReplaced?(file)
                } catch {
                    try? fm.removeItem(at: copy)
                    throw error
                }
            }
        } catch {
            report.skipped.append("“\(name)” was left as it is: \(error.localizedDescription)")
            return false
        }
        report.done += 1
        report.restored += 1
        return true
    }
}

/// A unit whose first members were written in place before a later one failed.
struct PartlyChanged: Error {
    var reason: String
}

extension MetadataValues {
    /// The same values for exactly `wanted` fields (an absent field is a removal).
    func withFields(_ wanted: Set<MetadataField>) -> MetadataValues {
        var copy = only(wanted)
        copy.fields = wanted
        return copy
    }
}

/// What tells a file's content changed without reading it: its size, modification date and file number (a save that
/// replaces the file gives it a new number). Taken before a file is read for an edit and checked before the edit is put in
/// its place (D-136).
public struct FileStamp: Equatable, Sendable {
    let size: Int64?
    let modified: Date?
    let number: UInt64?

    public init?(of url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        size = (attributes[.size] as? NSNumber)?.int64Value
        modified = attributes[.modificationDate] as? Date
        number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}
