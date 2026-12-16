# Fixes after 1.9.2: saving

Twelve open saving Minors from rounds 7 to 20 (`2026-12-15-7.md` to `2026-12-16-20.md`), each fixed with one rule and a
test in `MediaPullKit/Tests/MediaPullKitTests/SavingFixesTests.swift`. The rules below are written to become part of a
D-158 row; none contradicts an earlier decision. App-target changes were type-checked by reading only (no app build).

## S20-1: Preview of an inline or page-made picture

- **Wrong:** `WindowModel.previewFile` took the first `http(s)` version in save order, so an item whose best version is a
  `data:` or `blob:` picture showed the page's spacer in Preview, Quick Look, Copy Image and the editors.
- **Rule:** Preview, Quick Look, Copy Image and the editors show the version a save tries first (`SavePipeline.previewVariant`),
  whatever its address: a `data:` version from its decoded bytes, a `blob:` version from the bytes read in the page (in
  its frame, S18-1); a version only an engine fetches is left to a save. When that version cannot be read, nothing is
  shown; a placeholder after it never is.
- **Files:** `MediaPullLibrary/SavePipeline.swift` (`previewVariant`, `decodeDataURI` public), `MediaPull/App/WindowModel.swift`
  (`previewFile`).
- **Test:** `testPreviewUsesAnInlinePictureNotTheSpacer`.
- **Amends:** R-1010 (Quick Look "downloads the best variant": a `data:` or `blob:` best is written from its bytes).

## S18-1: A `blob:` picture in another site's frame, or revoked

- **Wrong:** `blob:` bytes were read in the main frame only, so a picture made inside a cross-origin frame could never be
  saved, and the message asked for a reload (which makes a new `blob:` address, never this one).
- **Rule:** A `blob:` picture is read in the frame its item came from (the frame that sent its batch, known by its
  address until the page changes), then in the page itself. One that still cannot be read (revoked, or its frame gone)
  fails with "MediaPull cannot read this picture from the page." ("video" or "sound" for those), with no reload advice.
- **Files:** `MediaPullBrowser/WebViewSetup.swift` (`ExtractionMessageHandler` keeps the frames, `frame(at:)`,
  `forgetFrames`), `MediaPull/Features/Browser/BrowserController.swift` (`readBlob(_:frameURL:)`, frames forgotten on
  commit), `MediaPull/App/WindowModel.swift` (`readBlob(_:of:)`, `blobData`), `MediaPullLibrary/SavePipeline.swift`
  (`unreadableMessage`).
- **Test:** `testAnUnreadableBlobSaysSoPlainly` (the frame reading itself is WebKit and needs the app).
- **Amends:** R-919 ("`blob:` images are read inside the page context": in the frame that made them).

## S18-2: Format filter and the shown format

- **Wrong:** the Format filter hid an item whose format was unknown until probed, and hidden items are never probed;
  `displayFormat` fell back to any version's format, so a placeholder's GIF was shown as the photo's.
- **Rule:** An item's format is its best version's, unknown until named or probed, never another version's. An unknown
  format passes the Format filter, as an unknown size passes a minimum, unless the person excludes unknown values.
- **Files:** `MediaPullCore/MediaTypes.swift` (`displayFormat`), `MediaPullCore/MediaFilter.swift`.
- **Test:** `testAnUnknownFormatPassesTheFormatFilterUntilProbed` (table).
- **Amends:** R-1006 (the "Exclude unknown sizes" toggle covers an unknown format too).

## S20-2, S15-2: An item's kind

- **Wrong:** the kind came from the first sighting (an extension-less `og:video` stayed Image, so its preview never
  ended; a photo behind a GIF spacer was listed as Animated); only a probed GIF could change it.
- **Rule:** A page item's kind follows its best version once that version's format is known, named by its address or
  type or found by a probe: a video, sound, stream or drawing format gives that kind, a GIF Animated, any other picture
  format Image. Until then the kind is the first sighting's. An engine's items keep the kind the engine gives.
- **Files:** `MediaPullCore/ExtractionIngestor.swift` (`MediaItem.rank()`, used wherever the best is chosen again).
- **Test:** `testAnItemsKindFollowsItsBestVersion` (table, including an ordinary photo and a sound).

## A17-4, B20-1: The version recorded as saved (amended by D-159 (2): the window records the saved version and the best the save was asked for)

- **Wrong:** the window recorded `item.bestID` (what it thought best when it asked), not the version the save measured
  and saved, so Preview could fetch again and a later Save skipped or re-fetched on the wrong version.
- **Rule:** A save's finished event names the version it saved, or whose content it found already saved; the window
  records that one.
- **Files:** `MediaPullLibrary/SavePipeline.swift` (`SaveEvent.finished(..., variantID:)`), `MediaPull/App/WindowModel.swift`
  (`apply`), `MediaPull/App/AppModel.swift` (the old `bestID` record removed).
- **Test:** `testASaveReportsTheVersionItSaved`.

## S19-2: A converted download saved again later

- **Wrong:** a re-encode is not byte-identical, so saving a converted video again in a later session made a new copy
  each time.
- **Rule:** A file saved with other content than was downloaded (converted) is recorded with the download's checksum
  too, and a save looks the download up before converting: a file in the save's duplicate scope converted from the same
  download, unchanged since (size and date), is the item's copy ("Already saved as …"). A download saved as it came is
  hashed once.
- **Files:** `MediaPullLibrary/FingerprintIndex.swift` (`Entry.original`, `convertedCopy`, `record(_:sha256:original:)`),
  `MediaPullLibrary/SavePipeline.swift` (`convertedBefore`, used before every conversion in `saveOne` and `saveStaged`;
  `finalize` records the original).
- **Test:** `testAConvertedDownloadIsFoundByItsOwnChecksumLater` (an earlier session's re-encode, a later session, a file
  changed since, a scope elsewhere).
- **Amends:** R-1401 step 6 (deduplicate also by the download's checksum for converted files).
- **Note:** the lookup does not include the conversion settings: a download converted under one policy is found again
  after the policy changes. Saving it again under the new policy means removing the old file first.

## S19-3: The duplicate check listed the folder on every save (taken back by D-160: every look-up lists the folder again, as in 1.9.2)

- **Wrong:** `FingerprintIndex.duplicate` listed the whole scope on every save, so saving into a folder of thousands of
  files slowed with each one.
- **Rule:** A scope's media files are kept listed by size. The listing holds while every folder in it keeps its
  modification date, for a minute at most; a file MediaPull places joins it with its folder's new date, and any other
  change lists the scope again. A change missed (a file rewritten in place, a FAT disk's two-second dates) can only save
  a second copy, never lose a file. At most eight scopes are kept.
- **Files:** `MediaPullLibrary/FingerprintIndex.swift`.
- **Test:** `testEverySaveFindsWhatTheFolderHoldsNow` (as restated by D-160) (listed once for a run, a placed file found without listing, files
  added outside MediaPull found, in a subfolder too, a deleted file not reported).

## S20-3: Text search over inline pictures

- **Wrong:** the text filter matched the needle against the best version's address, which for a `data:` picture is its
  whole content (up to 8 MB), on every pass.
- **Rule:** The text filter does not search a `data:` address; the item's description, group title and engine text
  still are.
- **Files:** `MediaPullCore/MediaFilter.swift`.
- **Test:** `testTheTextFilterLeavesInlineAddressesAlone`.

## S14-1: First sighting for guesses, sources and wording

- **Wrong:** `sizeIsGuessed`, the Source filter and the ranking's wording looked at the first sighting only, so the same
  page gave different results by the order it named an address.
- **Rule:** As D-149 (6) does for giving way and D-156 (1) for unknown sizes: a version is a guess when any sighting was a
  link (or it is a CDN rule's), or, with no width listed, when any was a lazy-load address or a meta tag's or fetched
  picture; the Source filter counts every sighting of every version; the ranking's wording names a link or a lazy-load
  address seen at any sighting.
- **Files:** `MediaPullCore/MediaTypes.swift` (`sizeIsGuessed`), `MediaPullCore/MediaFilter.swift` (`sourceGroup`),
  `MediaPullCore/CDNRules.swift` (`VariantRanker.reason`).
- **Test:** `testEverySightingDecidesNotTheFirst` (five pairs, both orders).
- **Amends:** R-914 (a guess is decided by every sighting).

## B14-1, S7-5 (and the A16 note): A busy grid check

- **Wrong:** a grid probe answered for a while only (408, 429, 5xx, a lost connection or a timeout) was cached by the
  prober and never asked again in the session, so the item showed no size after the host recovered.
- **Rule:** A temporary probe answer is never cached. A grid check answered for a while only is tried again after 30
  seconds, 2 minutes and 10 minutes, then left until a later look at the item.
- **Files:** `MediaPullLibrary/Prober.swift` (`probe(_:context:retryingAfter:)`, no caching of temporary answers),
  `MediaPull/App/WindowModel.swift` (`ensureProbed`, `probeRetries`).
- **Test:** `testABusyGridCheckIsTriedAgain` (recovers on the third answer; a host that stays busy is asked three times).
- **Amends:** R-912 ("Results are cached per session": answers that teach something).

## A15-2: A single 429 at a check failed the item (taken back by D-159 (1); the rule below no longer holds)

- **Wrong:** a version whose check was busy held its item (D-148 (2)) even when it ranked below the file in hand and
  would have downloaded: the save failed for a retry without trying it.
- **Rule:** Within D-148 (2): a version whose check was busy is downloaded before it can hold its item. When the file in
  hand could be smaller than such a version still to be tried, it is held while that version is tried, and the larger
  is saved; only a version still busy at its download (or busy and never downloadable) holds the item.
- **Files:** `MediaPullLibrary/SavePipeline.swift` (`saveOne`: busy versions joined to the attempts; the file in hand held
  rather than failed while one is untried).
- **Test:** `testAVersionBusyAtItsCheckHoldsItsItemForARetry` (as restated by D-159 (1)) (table: busy at the check then downloads, busy throughout, smaller,
  gone at the download).
- **Amends:** D-148 (2) wording ("a version whose check or download fails for a while": a check only until its download
  is tried).

## S16-4: A shared CDN-derived version probed for one item

- **Wrong:** the grid keyed its probes by version, so a CDN rule's original two items share was probed for the first
  item, and the answer reached that item only.
- **Rule:** What a probe learns reaches every item holding that version, and an item that comes later asks the prober,
  which answers from its cache.
- **Files:** `MediaPullCore/ExtractionIngestor.swift` (`apply(probe:itemID:variantID:)`), `MediaPull/App/WindowModel.swift`
  (probes keyed by item and version).
- **Test:** `testAProbeOfASharedDerivedVersionReachesEveryItem`.
