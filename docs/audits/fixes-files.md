# Fixes after 1.9.2: files, Undo and Redo

The open Minors of the files area after round 20 (`docs/audits/2026-12-16-*.md`), fixed for a D-158 row. Every test that
trashes runs only on a disk image (`MEDIAPULL_TEST_VOLUME`); `FilesFixesTests` ran on APFS, exFAT and FAT32 images, each
Undo test with Undo, Redo, Undo (and Redo) chains. Tests are in `MediaPullKit/Tests/MediaPullKitTests/FilesFixesTests.swift`.

## A18-3: Undo beside a same-name shot that was there all along

- **Was:** Undo of a move, rename or Move to Trash refused a photo ("another photo now has its old name") when a shot of
  its name (an export, say) had stood beside it before the change. Only a Replace recorded the shots beside its
  original (F16-1, A17-2).
- **Rule now:** a change records, as it takes each file away (a plan's move or trash, and a Replace's original), the
  shots of the file's name beside it then (photo, RAW or clip of its stem in its folder) with their identities
  (`JournalEntry.besideShots`). `anotherShot` never counts one of them while it is still that same file, for every Undo
  and Redo step; a shot that arrived since, or another file under its name, still keeps the item where it is. Recorded
  only when the change is first made, so Redo's rules (D-145 (6), D-155 (2), B18-1) are unchanged.
- **Files:** `OperationJournal.swift` (`besideShots`, `noteShotsBeside`, `anotherShot`, `run`, `replace`).
- **Tests:** `testUndoPutsAPhotoBackBesideAShotOfItsNameThatWasThere` (move, rename; arrived and replaced shots still
  refuse), `testUndoOfATrashPutsAPhotoBackBesideAShotOfItsName`.
- **Amends:** D-120's sentence "A name another shot of its stem holds is taken on Undo, Redo and putting back" (except a
  shot recorded beside it when the change was made, still the same file).

## F19-1 (Undo half): Undo of a still's Replace after its clip was trimmed

- **Was:** a trim is a Replace that gives the clip a new file number, so the still's Replace no longer knew its own clip
  and refused Undo. Out of order (the trim's Undo after the still's), the same.
- **Rule now:** when an editor Replace keeps its original's exact name (and when its Undo or Redo swaps the two again),
  the new file stands for the old one in the identities other changes recorded for shots (`shotIdentities`,
  `besideShots`), through a separate kind of pair in the journal's remade map (`remember(_:_:shot:)`, `followShot`).
  Moves and copies never follow a Replace (D-93: a file replaced since is left).
- Found on the way: a same-name Replace recorded the size and date of the original for its edit's step, because the
  URL it was given kept the original's values; Undo of such a Replace then refused the edit as "changed since"
  whenever the original and the wanted name were the same URL. `moveItem` and `moveItemExclusive` now read the values
  afresh. This matters more now that the video editor passes the original's own URL (item 4 below).
- **Files:** `OperationJournal.swift` (`remember`, `follows`, `keptName`, `followShot`, `undo`, `redo`, `replace`,
  `moveItem`, `moveItemExclusive`).
- **Test:** `testUndoOfAStillsReplaceAfterItsClipWasTrimmed` (both Undos in either order, both Redos, twice).

## A18-4: a RAW's `.xmp` beside a same-name export

- **Was:** metadata edits refused the RAW ("has the same name as IMG_1.tif"), and the listing and the photo export
  showed the RAW's rating on the export.
- **Rule now:** D-154 (7) / D-155 (1) in metadata edits, the listing and export: `sharesXMP` finds no other owner when
  the item's shot owns the edit files (`MediaUnits.ownsEditFiles`); a shot reads the `.xmp` of its stem unless another
  shot of the stem is a RAW and it holds none (`MediaUnits.readsEditFiles`). The export neither reads the RAW's `.xmp`
  nor writes it (its own edits need a writable format or are refused as before). Shots of a stem without a RAW share
  one as before.
- **Files:** `MediaUnits.swift`, `MetadataEdits.swift`, `PhotoExporter.swift`, app `Features/Analysis/MediaListing.swift`.
- **Test:** `testARAWsXMPBesideAnExportIsTheRAWsAlone`. `testAVideoOfThePhotosNameDoesNotShareItsXMP` (round 15) asserted
  the old answer for a RAW beside a PNG; it now expects none, and checks two photos of a name instead.
- **Amends:** R-4502 (which `.xmp` lies over a photo's values).

## D-157 verification Minor: Replace of a unit's file with a name the editor sanitises

- **Was:** the editors built the Replace's name with `FileNaming.sanitize`, so a name with a colon or a trailing space
  came out different and the unit's stem guard refused ("Rename it afterwards") though no rename was asked; a trailing
  space also counted as a name change.
- **Rule now:** a Replace with no new name keeps the original's exact name (the photo editor keeps the original's file
  name when the format is the same, else its exact stem with the new extension); a name change is compared with both
  names trimmed.
- **Files:** app `Features/Editor/VideoEditor.swift`, `Features/Editor/EditorModel.swift`.
- **Test:** none in the package (app code; not built here, read through). The journal side is covered by the existing
  member Replace tests and by the fresh-values fix above, which this change needs.

## F20-2: a folder copied inside its account folder

- **Was:** a folder copy inside the account folder that holds it kept its files' post identity; files copied one by one
  drop it (R-4209, D-105).
- **Rule now:** such a copy rewrites every metadata file of a media file inside it without the identity and role keys,
  before the copy is recorded, so its record holds the rewritten files and Undo takes them back with the copy. The
  entry remembers the copies made so (`withoutIdentity`), and Redo makes them so again, for a folder and for a single
  file's metadata (before, Redo of a file's copy brought the identity back).
- **Files:** `OperationJournal.swift` (`cloneItem`, `dropIdentities`, `copyWithoutIdentity`, `redo`).
- **Test:** `testAFolderCopiedInsideItsAccountFolderLeavesThePostBehind` (Undo, Redo, Undo, Redo).

## A15-4: batch rename checks every file of a unit

- **Was:** a batch rename checked only the lead's metadata name; a member's metadata file already at the new name made
  the rename fail part way and be taken back.
- **Rule now:** every member, edit file and metadata file of the unit must be free under the new name; where the lead's
  new name is one another file of the rename gives up, a companion's name must be free or given up by the rename too.
- **Files:** `FolderOperations.swift` (`batchRename`).
- **Test:** `testABatchRenameChecksEveryMetadataFileOfAUnit`.
- **Amends:** R-3808.

## F14-2: Undo split a unit changed in place by another app

- **Was:** another app saving a member in place keeps its file number, so the unit check passed, the lead went back and
  the member's own step refused it: the unit was split.
- **Rule now:** the identity rule of item 8 below. A file changed in place since (size or date) is not the same file,
  so the whole unit is left where it is with the reason, as for a member replaced since.
- **Test:** `testUndoLeavesAUnitWholeWhenAMemberWasChangedInPlace`.

## F14-3, F11-3, F13-3: file numbers reused on FAT32 (and exFAT)

- **Was:** identities were the volume UUID and file number. FAT32 gives a new file the starting cluster, so the number of
  a file just deleted: Undo of a copy trashed the last copy of a file whose original had been deleted and replaced
  under its name (F11-3, reproduced: the test fails without the fix on FAT32); Undo of a Live Photo's Replace and Redo
  of a lone photo's Replace took an unrelated clip or export for the recorded one (F14-3, reproduced on FAT32); a photo
  rewritten by MediaPull could get its old number back (F13-3).
- **Rule now:** a file's identity is its number with its size and modification time (`FileOps.identity`), a folder's its
  number alone. Every comparison of recorded identities (Undo and Redo steps, recorded shots, MediaPull's rewrites
  followed through the remade map, the editors' check of the file they opened) needs all three; an identity recorded
  by an earlier build is compared by number. Metadata steps compare by number, as before, since they compare the
  values themselves (R-4505). A file changed since is therefore "changed since" on Redo as well as on Undo (D-93 as
  written).
- **Files:** `FileOps.swift` (`identity`, `matches`, `isStill`), `OperationJournal.swift` (`note`, `isSame`, `follows`,
  `rewrittenByMediaPull`, `keptShot`), `MetadataEdits.swift` (`putInPlace`, metadata steps by number), app editors.
- **Tests:** `testARecordedIdentityMatchesByNumberAndStamp`, `testUndoOfACopyKeepsItWhenAnotherFileTookItsOriginalsPlace`,
  `testAReplaceNeverJoinsAFileThatTookAShotsPlace`, `testUndoOfAMoveAfterAnUndoneRating` (F13-3 did not reproduce on the
  image in these runs; the test passes with and without the fix), and the `replaced` case of A18-3's test.
- **Amends:** R-3806 and D-93 (what "the same file" means).

## F16-2: an Organise plan re-checked when it runs

- **Was:** a plan's names were checked only when it was made; a shot put in a destination meanwhile (two changes at
  once) was joined, and a unit's member whose new name was taken failed after its lead had moved.
- **Rule now:** as it runs, a plan refuses an item whose new name another shot of its stem took since, or whose unit's
  other new names (members, edit files, metadata files) or own metadata name are taken, before anything of it moves;
  the shots of each destination folder are listed once and kept as the plan runs (`PlacedNames`).
- **Files:** `OperationJournal.swift` (`run`, `PlacedNames`).
- **Test:** `testAPlanRefusesANameAnotherShotTookSinceItsPreview` (an ordinary move and a case-only rename still pass).
- **Amends:** R-3805 (the preview's names are kept or the item is refused, never joined to another shot).

## Not fixed

- **A16-4** (a video or audio file carrying a `.xmp` of its name): left on purpose, since other software writes `.xmp`
  files for videos.
