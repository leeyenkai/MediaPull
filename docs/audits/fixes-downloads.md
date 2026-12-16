# Fixes after 1.9.2: downloads

Open download Minors from rounds 14, 16, 19 and 20, fixed for a D-158 row. Archive layout, sidecar keys, R-1504, R-1505,
the Instagram keys, the read-only contract and the egress guard are unchanged. Package tests are in
`Audit2026Dec16DownloadFixesTests`; bridge tests in `Engines/bridge/test_stream_runs.py` and `test_bridge_details.py`.

## I19-1: an account that renamed itself

**Wrong.** Account folder records were found by account name only (`EngineService.recordedFolder`, `exactPlace`,
`continuePlaces`, `AccountFolderStore.record`, the grid save's record lookup). A pull or Save As of the new name went into a
new folder, or into the old folder without its memory, so posts deleted from it on purpose came back.

**Rule now.** A folder's record also belongs to an account when its `userID` is the id the typed name has now, as a look-up
or pull of this session reported it (`EngineService.currentID`; never the stored first-seen id, which can be someone who had
the name before). Under the folder's own name its record is still found first, so a name someone else has taken still finds
its old folder and the pull refuses it by the folder's id before saving anything (SPEC 23, D-88, D-89: unchanged). The
record keeps its old name: renaming it would let a later holder of the old name find the folder by its metadata with no id.
`AccountFolders.resolveTarget` (folders found by what they hold) is unchanged: a folder found that way and remembered is
found through its record first; one MediaPull never remembered has no id to match.

**Files.** `MediaPullLibrary/AccountFolders.swift` (`AccountFolderRecord.belongs(to:userID:)`,
`AccountFolderStore.remembered(of:userID:around:in:)`, `record(account:folder:userID:)`), `EngineService.swift`
(`currentID`, `recordedFolder`, `resolvePlace`, `exactPlace`, `continuePlaces`, `accountsBase`, `rememberPost`),
`AppModel.swift` (saving listed items into an account folder).

**Tests.** `testARenamedAccountFindsItsFolderByItsID`, `testTheStoreKeepsOneRecordForARenamedAccount`.

**Amends.** D-78/D-79 (how a folder's record is found), SPEC 23's "Account not found or renamed" row (a renamed account's
own folder continues with its memory once its new name has been looked up).

**Not covered.** The Library's Update button still pulls the record's own (old) name, which Instagram no longer knows; the
person pulls the new name from the Downloads pane. Download All lists do not look names up first, so they find a renamed
account's folder only by name.

## I20-3: sign-in cookies by the site's domain

**Wrong.** Cookies were exported for the typed address's registrable domain, so a twitter.com or youtu.be link did not use an
x.com or youtube.com sign-in.

**Rule now.** A download takes the browser's cookies of the site's own registrable domain and of the typed address's
(`CookieDomains.domains`). For a gallery-dl site, the site's is the extractor's `cookies_domain`, else its root's host, which
the bridge's local `supports` answer now reports (`SiteInfo.cookiesDomain`, `cookieDomains(for:)`); a site scan reads it
from the same local answer. For a video, it is the page yt-dlp reports (`webpage_url`): the download uses it, and the
format look-up, made first with the address's sign-in, is made once more with the site's when that page is on another
domain and the browser has a session there (the second answer is used when it succeeds). The egress guard and the
read-only contract are unchanged; only which cookies go into the engine's cookie file changed.

**Files.** `Engines/bridge/mediapull_bridge.py` (`op_supports`), `MediaPullEngines/BridgeProtocol.swift`,
`MediaPullCore/URLTools.swift`, `AppModel.swift` (`cookies(forDomains:)`), `EngineService.swift` (`videoInfo`, `runVideo`,
`startSiteScan`, `startGalleryDownload`), `DownloadsPane.swift` (the GalleryForm session check, List in Extracted Media).

**Tests.** `testSignInCookiesComeFromTheSitesDomain`; bridge `test_a_site_says_where_its_sign_in_lives`.

**Amends.** R-1202 ("cookies exported for that site's registrable domain only" becomes the site's and the address's), R-1111b
(Sign-in) and R-3505 (members-only and age-checked videos). Instagram jobs (R-1103) are unchanged.

**Not covered.** A video whose format look-up fails without a sign-in (age-checked) reports no page, so that first look-up
still has only the address's sign-in; the download itself, once formats are listed, uses the site's.

## I20-2: unchecked item ranges

**Wrong.** The gallery Items field went to gallery-dl unchecked: a range it cannot read downloaded everything, a reversed one
saved nothing, both silently. The video playlist Items field likewise (round 20 note).

**Rule now.** Items are read in Swift before a download (`ItemRange.read`): nothing typed is every item; otherwise parts
separated by commas, each a number, two in order joined by a hyphen (`1-50`) or a number and a hyphen (`20-`); for a gallery
also gallery-dl's `-10` and its slices (`1:24:3`, the end left out, so it must come after the start). Numbers are ASCII
digits from 1. Anything else shows "Not a range" by the field and Download and Save As stay off until it reads. The engine
gets the parts trimmed and joined by commas. Video Items use only the forms yt-dlp reads the same way (its `-10` is the
tenth from the end), and apply only when the whole playlist is chosen.

**Files.** `MediaPullCore/Policies.swift` (`ItemRange`), `DownloadsPane.swift` (GalleryForm), `VideoForm.swift`.

**Tests.** `testItemRangesAreCheckedBeforeTheEngineGetsThem` (table of both forms, gallery-dl's and yt-dlp's parsers checked
by hand against the bundled engines).

**Amends.** R-1111b (Dates, items), R-3505 (item range).

## I20-4: a reversed video date window

**Wrong.** From after To went to yt-dlp as a reversed `DateRange`, which raises: an engine error with a Retry that cannot work.

**Rule now.** The two dates are put in order and cover whole days, as `InstagramDateWindow.bounds(from:to:)` orders a custom
window (`VideoDates.window`).

**Files.** `MediaPullCore/VideoDownload.swift`, `VideoForm.swift`.

**Tests.** `testAVideoDateWindowIsOrderedWhicheverWayItWasPicked`.

**Amends.** R-3505 (as R-1105b: a reversed range is put in order).

## I16-3: Audio only without an audio track

**Wrong.** "Audio only, M4A" was always offered; its selector takes a separate AAC track, so where the site sends none (only
combined files, or Opus) the download failed.

**Rule now.** Audio only is offered only when the formats include an audio track of its own in AAC (an `m4a` or `mp4a`
audio-only format, not protected), which is what it saves; its description says so ("The site's own AAC audio track,
exactly as sent, with no video"). Video choices are offered as before (a video of their kind).

**Files.** `MediaPullCore/VideoDownload.swift` (`VideoDownloadFormat.isOffered`, `detail`), `VideoForm.swift`.

**Tests.** `testAudioOnlyIsOfferedOnlyWithAnAudioTrackOfItsOwn`.

**Amends.** R-3502 (Audio only, M4A: offered when the page has a separate AAC track).

## I16-4: a range or dates matching nothing

**Wrong.** A playlist range or date window that matched no video ended as a failure ("The stream could not be downloaded")
with a Retry.

**Rule now.** When a download with an item range or a date window saves nothing and no video reported a problem, the bridge
ends it as completed and the job says "Nothing matched the range or dates.", with nothing to retry. Without a range or
dates, nothing downloaded is still a failure.

**Files.** `Engines/bridge/mediapull_bridge.py` (`op_stream`), `EngineService.swift` (`runVideo`).

**Tests.** bridge `test_a_range_or_dates_matching_nothing_is_done` (fails on the old bridge).

**Amends.** R-3505.

## A14-3, I14-2: a place-only file rated since

**Wrong (accepted in D-149 (5)).** Find Missing, and Save As into a folder MediaPull does not remember, send no post places,
so a file known only by its place (old metadata with `post_id` and `num` but no `media_id`) is recognised only by its
checksum when its item comes; once rated or otherwise edited in place (D-125), the checksum differs and a second copy is
saved beside it.

**Why not "post and number".** A place alone cannot decide: after the owner removes an item from a carousel, the item now at
that place is another one, and dropping it is I13-1 again (an item missing for good). D-148 (1) and D-149 (5) chose media
ids over places for this reason.

**Rule now.** When an item of a post comes, a file of that post in the account folder known only by its place (any number)
that holds the same picture (R-4502: every image decoding to the same pixels, the same auxiliary images and maker notes)
is that item: the download is dropped as already there and the item is remembered as the folder's, as a checksum duplicate
is. Another item now at the place is another picture and is saved. An in-place metadata edit is proven to keep the picture
(R-4502), so a rated, re-dated or tagged file is found; a file whose pixels were changed (Replace from an editor) is not,
and is still saved again beside itself (accepted, as before). Compared off the main actor, at most 40 files per post, only
for images and only when the folder has place-only files of that post.

**Files.** `MediaPullLibrary/AccountFolders.swift` (`Index.placeFiles`, `heldByPlace(post:staged:in:)`),
`EngineService.swift` (before the save pipeline in `runPull`).

**Tests.** `testAPlaceOnlyFileRatedSinceStandsForItsPicture`.

**Amends.** D-148 (1) and D-149 (5) (their accepted case is closed for in-place metadata edits).
