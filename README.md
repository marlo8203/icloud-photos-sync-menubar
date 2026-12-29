# Photos Sync

A macOS menu bar app around [`icloudpd`](https://github.com/icloud-photos-downloader/icloud_photos_downloader). It keeps the newest photos of your iCloud library on your
Mac, shows what is happening in the menu bar, can import the downloaded photos into the Apple **Photos** app, and can
delete from iCloud (and the disk) the photos you delete in Photos.

<p align="center"><img src="docs/images/panel-up-to-date.png" width="320" alt="The Photos Sync menu"></p>

- [What it does](#what-it-does)
- [Requirements](#requirements)
- [Install](#install)
- [First start](#first-start)
- [The menu](#the-menu)
- [Settings](#settings)
- [Import into Photos](#import-into-photos)
- [Saving photos you add to Photos](#saving-photos-you-add-to-photos)
- [Deleting what you deleted in Photos](#deleting-what-you-deleted-in-photos)
- [Deleting what you deleted in iCloud](#deleting-what-you-deleted-in-icloud)
- [Hiding what you hid in iCloud](#hiding-what-you-hid-in-icloud)
- [When something goes wrong](#when-something-goes-wrong)
- [Where the app keeps its data](#where-the-app-keeps-its-data)
- [How it works](#how-it-works)
- [Build, tests, screenshots](#build-tests-screenshots)
- [Limits and things to know](#limits-and-things-to-know)

## What it does

- **Syncs on a schedule and on demand.** The newest N photos (default 20) are checked every hour (configurable);
  *Sync now* checks right away. Only photos that are not downloaded yet are fetched.
- **Shows the state in the menu bar icon and the panel**: idle, syncing with progress, up to date with the time to the
  next sync, two-factor code needed, problem.
- **Keeps a history** (Sync Activity, like OneDrive's) of the files that were synced and of the deletions the app
  carried out (from iCloud, from Photos, moved to the Trash), where each file can be opened or revealed in Finder.
- **Imports downloaded photos into Apple Photos** automatically (off by default), and can save a copy of the photos
  you add to Photos yourself to the download folder (off by default).
- **Mirrors deletions in both directions**: photos you delete in Photos can be deleted from iCloud and from the disk
  (moved to the Trash), and photos you delete in iCloud can be removed from the disk and from Photos. By hand or
  automatically; everything automatic is off by default and has a safety limit with a confirmation.
- **Fixes itself where it can** (network trouble, a leftover process holding the port) and tells you with a macOS
  notification when it cannot.

## Requirements

- macOS 13 or newer (developed and tested on macOS 26).
- An installed `icloudpd`, for example `brew install icloudpd`. The app uses its Python and its libraries, but runs a
  **version of `icloudpd` with three small additions** that it carries inside (the `src` folder is copied into the app
  when it is built): `--webui-host` ([#1463](https://github.com/icloud-photos-downloader/icloud_photos_downloader/pull/1463)),
  the opt-in local API `--webui-api` with `/api/status` and `/api/activity`
  ([#1465](https://github.com/icloud-photos-downloader/icloud_photos_downloader/pull/1465)) and `--delete-list`
  ([#1466](https://github.com/icloud-photos-downloader/icloud_photos_downloader/pull/1466)). The released `icloudpd`
  does not have them until those pull requests are merged.
- Swift command line tools to build the app (`xcode-select --install`). Full Xcode is not needed.

## Install

1. Install `icloudpd` so that its Python and libraries are there (for example `brew install icloudpd`).
2. Get the `icloudpd` sources next to this repository (the branch `photos-sync-support` has the three additions):

   ```bash
   git clone -b photos-sync-support https://github.com/marlo8203/icloud_photos_downloader.git
   ```

3. Build and copy the app (`ICLOUDPD_SRC` is the `src` folder of that checkout, default `../icloud_photos_downloader/src`):

   ```bash
   ./build_app.sh
   cp -R "build/Photos Sync.app" ~/Applications/
   open "$HOME/Applications/Photos Sync.app"
   ```

The app finds the Python of the installed `icloudpd` by itself. Only if you want another Python or another `icloudpd`
is there **Settings, Advanced, Use another icloudpd**.

The app is signed ad hoc, so macOS may ask again for the permissions below after you rebuild it.

## First start

1. Open the panel, click the gear, **General**, and type your Apple ID.
2. Click **Link Account**. A page opens in your browser (served by `icloudpd` on `127.0.0.1:8080`) where you enter the
   password and the two-factor code. The password is stored in the macOS keychain.
3. When the account shows **Linked**, syncing starts. Linking and syncing share the port 8080, so syncing is paused
   while you link.

<p align="center"><img src="docs/images/settings-general.png" width="640" alt="General settings"></p>

Once linked, the button turns into **Unlink**: it stops the sync, removes the saved iCloud session and clears the Apple
ID, so another account can be linked. Your keychain password and the downloaded photos stay.

Permissions the app may ask for:

| Permission | Needed for |
|---|---|
| Notifications | two-factor requests, problems, deletion confirmations (set them to **Alerts** to keep the *Delete* button visible) |
| Automation, control of Photos | importing into Photos |
| Full Disk Access | reading the Photos library to see what you deleted there (it is only read) |
| Photos | removing photos from Photos that you deleted in iCloud (macOS also asks for confirmation every time) |

## The menu

| State | Panel |
|---|---|
| Syncing | <img src="docs/images/panel-syncing.png" width="300" alt="Syncing"> |
| Two-factor code needed | <img src="docs/images/panel-needs-code.png" width="300" alt="Code needed"> |

- **Sync now** ends the waiting period and checks iCloud immediately. The header shows *Syncing now…* at once.
- **Start / Stop syncing** starts or stops the background sync.
- **Open Photos** opens the Photos app.
- **Review iCloud deletions…** opens the [review window](#deleting-what-you-deleted-in-photos).
- The row with the green check opens **Sync Activity**; the gear opens **Settings**; the three dots open the web UI,
  the log, and Quit.

**Sync Activity** lists the files that were synced, newest first, and the deletions the app carried out, marked with a red
trash can and *Deleted from iCloud*, *Deleted from Photos* or *Moved to Trash*. Click a file to open it, or use the dots
for *Show in Finder* and *Copy path*. A file that was imported is marked *in Photos*. The list survives restarts.

<p align="center"><img src="docs/images/panel-activity.png" width="320" alt="Sync Activity"></p>

## Settings

Every option is passed to `icloudpd` only when it differs from its own default. Changes to sync options apply after
**Stop** and **Start syncing**.

| Category | What you can set |
|---|---|
| **General** | Apple ID and link status; how often to check (5 seconds to 24 hours); how many of the newest photos each sync looks at (10 to 1,000, or all); start syncing when the app opens; open at login |
| **Download** | photos, videos, Live Photos (Live Photos are **off** by default); photo size and Live Photo video size; albums; library; skip photos created before/after a date |
| **Files & folders** | download folder; folder structure; how existing files are recognised (`name-size-dedup-with-suffix` or `name-id7`); Live Photo video name (by default the same as the photo, so that Photos pairs them); RAW and JPEG handling; Unicode in names; XMP sidecars; EXIF date |
| **Apple Photos** | [import](#import-into-photos); [saving what you add to Photos](#saving-photos-you-add-to-photos); [deleting what you delete in Photos](#deleting-what-you-deleted-in-photos) (from iCloud and from the disk) and [what you delete in iCloud](#deleting-what-you-deleted-in-icloud) (from the disk and from Photos); how long to wait after deleting; the confirmation limit; the path of the Photos library |
| **Notifications** | notify when a code or password is needed, and when syncing fails |
| **Advanced** | extra early stop after N known photos in a row; log level; another Python or `icloudpd` (normally nothing to change here) |

<table>
<tr>
<td><img src="docs/images/settings-download.png" width="420" alt="Download"></td>
<td><img src="docs/images/settings-files.png" width="420" alt="Files and folders"></td>
</tr>
<tr>
<td><img src="docs/images/settings-apple-photos.png" width="420" alt="Apple Photos"></td>
<td><img src="docs/images/settings-advanced.png" width="420" alt="Advanced"></td>
</tr>
</table>

## Import into Photos

Turn on **Import new downloads into Photos automatically** in the **Apple Photos** settings. Every file `icloudpd` downloads from then on is
imported with AppleScript into the library the Photos app has open, normally the System Photo Library. The app
remembers what it imported and does not import a file twice; Photos skips photos it already has. Photos opens when
something is imported.

**Files downloaded so far** in the same settings pane counts the files that are not imported yet and imports them
after you confirm.

## Saving photos you add to Photos

The other direction of the import. Turn on **Save a copy to the download folder** in the **Apple Photos** settings,
and every photo you add to Photos afterwards (by hand, from a camera, with AirDrop) is copied to the download folder,
in the same folder structure as the downloaded photos, with the modification date set to the date it was taken.

- Only photos added after you turn the switch on are saved. The app asks Photos what is new through PhotoKit's change
  history, so nothing is guessed from dates.
- Photos that came from the download folder in the first place are recognised by their file name and date and skipped,
  and the saved files are never imported into Photos again.
- A file name that is already taken gets `_Photos` added (`IMG_1_Photos.HEIC`).
- Saved files show in Sync Activity with a blue arrow.
- PhotoKit only sees the System Photo Library, and the app asks once for permission to access Photos.
- **Uploading to iCloud is not part of this.** `icloudpd` only downloads, and there is no supported way to upload from
  here. To get photos from Photos into iCloud, turn on iCloud Photos in the Photos app.

## Deleting what you deleted in Photos

`icloudpd` only downloads, so a photo you delete in Photos stays in iCloud and on the disk. The app can follow your
deletions. It reads the **Recently Deleted** of the Photos library (read only, from a copy of the database) and keeps
the photos that match a file downloaded by `icloudpd` (same original file name, which includes the `name-id7` suffix, and
the same size). Only those are touched.

Photos deleted from iCloud go to iCloud's *Recently Deleted* for about 30 days; files deleted from the disk go to the
Trash. Nothing is removed for good.

**By hand**: *Review iCloud deletions…* lists the matches. *Dry run* shows what would happen; *Delete from iCloud…* and
*Delete from iCloud & Disk…* ask for confirmation first.

<p align="center"><img src="docs/images/review-deletions.png" width="640" alt="Review window"></p>

**Automatically**: in **Apple Photos** settings, two separate switches, both **off** by default:

- *Delete them from iCloud automatically*
- *Delete them from the disk automatically (moves the files to the Trash)*

They run after every sync and about half a minute after something changes in Photos, so a photo you delete there is
handled soon and not at the next sync. With both on, a file is only moved to the Trash after iCloud confirmed the
deletion. If iCloud cannot be reached, the app tries again after 5 minutes, up to three times. Mind that
a photo deleted only from the disk can be downloaded again while it is among the newest photos in iCloud.

**Safety limit**: when more than N photos (default 20, changeable) would be deleted at once, nothing happens until you
confirm. You get a notification with *Delete* and *Not now* buttons, and the panel shows a row for the waiting photos.
The limit can be switched off with the parent switch *Ask for confirmation when many photos are deleted at once*; then any
number is deleted without asking. Further safeguards:

- an optional wait (deleted at least N days ago);
- if the iCloud deletion fails, the files on the disk are kept;
- every dry run and deletion is appended to `~/Library/Logs/icloudpd-menubar/deletions.log`.

## Deleting what you deleted in iCloud

The other direction. When you delete a photo in iCloud (iPhone, iCloud.com), the downloaded copy stays on the disk and
in Photos. Two separate switches in **Apple Photos** settings, both **off** by default:

- *Delete them from the disk automatically (moves the files to the Trash)*
- *Delete them from Photos automatically (macOS asks you to confirm)*

After every sync the app asks iCloud which photos are in *Recently Deleted* (see [How it finds out](#how-it-finds-out)),
finds the downloaded files that belong to them, and then:

- moves those files to the Trash, and/or
- deletes the photos from the Photos library through PhotoKit. **macOS shows its own confirmation dialog every time**,
  so this can never happen silently, and the photos land in *Recently Deleted* in Photos. PhotoKit only sees the System
  Photo Library, and a photo is matched by its original file name and its date.

The same safety limit as in the other direction applies: above N photos (default 20) nothing happens until you confirm,
through a notification with a *Delete* button or the row in the panel. A photo you decided about is not asked about
again.

Both directions together mean full mirroring: a photo you delete from iCloud with the review window lands in iCloud's
*Recently Deleted*, and with these switches on it disappears from the disk and from Photos as well.

### How it finds out

`icloudpd` itself no longer reports deleted photos (since 1.36 `--auto-delete` needs a complete scan and keeps its own
manifest), so the app carries a small read-only Python script, `helper/icloud_lists.py`. It runs with the Python and
the libraries of `icloudpd` and prints the photos in iCloud's *Recently Deleted* and *Hidden* as JSON. It is built to be
gentle with Apple's servers:

- It only reuses the session `icloudpd` saved in `~/.pyicloud`. It **never asks for or uses a password**; when the
  session is no longer valid it stops after one request and the app says that you need to sign in again.
- The app runs it **once per sync pass**, and the script refuses (without any network request) to run again within five
  minutes. It makes no retries. After any error (HTTP 503, network, API) it refuses for an hour, doubling up to 24 hours
  while the errors go on (`icloud-lists-state.json`).
- A list is only used when it was read to its end. A garbled or partial answer changes nothing.
- A refusal to ask again so soon is normal, not a problem: the log gets an `info:` line and the pass uses the list of the
  last successful run when it is younger than two hours (`icloud-lists-last.json`), so a switch you turn on later, or
  *Sync now* right after a pass, works without another request. A saved list never counts as a second absence for
  unhiding.

Photos are matched to the downloaded files by the end of the file name: with `--file-match-policy name-id7` (Settings,
Download) the name ends with the first 7 characters of the base64 of the iCloud id, which is exact. With another
policy the app falls back to name and size, which can mis-match two photos that share both. Use `name-id7`.

The check cannot see photos that left *Recently Deleted* before the app looked (iCloud keeps them about 30 days, and
*Delete All* there empties it at once): such a photo stays on the Mac.

## Hiding what you hid in iCloud

A third switch in **Apple Photos** settings, **off** by default: *Hide them in Photos too*. A photo you move to *Hidden*
on the iPhone (or iCloud.com) is hidden in the Photos library on the Mac (`PHAssetChangeRequest.isHidden`) once it is
downloaded and imported. Decisions:

- **Nothing is deleted** and the **file stays** in the download folder: hiding is a privacy setting, not a removal, and
  the copy on the disk is not the Photos library. (`icloudpd` does not list hidden photos, so it does not download
  them again, and the app does not import the file twice.)
- **Unhiding**: when a photo the app hid is no longer in iCloud's *Hidden*, the app unhides it in Photos. It only
  touches photos it hid itself (`mirrored-hidden.json`), and only when the photo was missing from *Hidden* in **two
  passes in a row**, so one odd answer of iCloud cannot undo anything. A photo you unhide in Photos by hand while it is
  still hidden in iCloud is not hidden again.
- A photo that is both hidden and deleted counts as deleted.
- The same safety limit applies: more than N changes (deleted + hidden + unhidden photos) in one look wait for your
  confirmation. Every hide and unhide is appended to `deletions.log` (`HIDE`, `UNHIDE`) and shown in Sync Activity.
- Only photos whose file is in the download folder and whose copy is in Photos are hidden; others are skipped.

## Deleting for good on the Mac

Two gaps of *Deleting what you deleted in Photos* are closed here.

**A photo that never showed up in the trash.** The app finds Mac deletions in the trash of Photos, which it looks at
about a minute after Photos changed. If you emptied *Recently Deleted* in Photos before that, the photo was never seen
and stayed active in iCloud. Now the app also reads PhotoKit's **persistent change history** (its own token,
`photos-delete-token.data`) and keeps a small index of the photos of the download folder (`photos-asset-index.json`:
local identifier → name, size, date), so a deleted photo can be named after it is gone. Such photos take the same
path as the others (the classification above, then `--delete-list`); they are remembered in `history-deletions.json`
until handled. Only photos that came from the download folder are known; the first look only builds the index, and
if Photos has dropped the history, deletions in between cannot be known (logged).

**Purging in iCloud (irreversible, off by default).** Deleting for good on the Mac does not remove the photo from
iCloud's *Recently Deleted*; Apple does that after about 30 days. A switch (*Offer to remove them from iCloud's Recently
Deleted for good*) lets the review window offer it for a photo that (1) is in iCloud's *Recently Deleted* in the newest
helper list (younger than two hours), and (2) was reported deleted by the change history (so it was deleted for good on
the Mac, not merely trashed). Never automatic: the window shows *deleted permanently on the Mac: remove from iCloud for
good (cannot be undone)*; its own button opens a warning dialog; the audit lines are `PURGE` in `deletions.log`.

The write is a separate tool, `helper/icloud_purge.py`; `icloud_lists.py` stays read-only. It reads *Recently Deleted*,
takes only photos whose id7 matches exactly one photo that is marked deleted and not yet purged, and sends **one request
per photo** (`records/modify`, an `update` of the `CPLAsset` with its `recordChangeTag`, field `isExpunged` set to 1; see
`python3 helper/icloud_purge.py --print-shape`), without retries, with a pause between photos; the first error stops
everything, and the tool backs off after a failure. **This request is unverified**: no public source documents how
iCloud purges a photo. The shape follows the request icloudpd uses to delete one (`isDeleted`), and `isExpunged` /
`dateExpunged` are fields the iCloud web client lists for a `CPLAsset`. It has never been sent to iCloud; try it
first with one dedicated test photo.

## Photos that have no file on the disk

Most photos in your Photos library may have no file in `~/Pictures/iCloud` any more (or never had). A fourth switch,
**off** by default (*Also look for deleted and hidden photos in the Photos library itself*), matches iCloud's
*Recently Deleted* and *Hidden* directly against the library with PhotoKit (read only): same **original file name, same
size and same date (within 2 minutes)** — or the iCloud id in the file name. IMG_xxxx names repeat, so anything unclear
(several candidates, one library photo fitting two iCloud photos, size missing or different) is skipped and counted.
These photos are **never changed automatically**, whatever the safety limit is: the menu shows *N photos in Photos wait
for you…*, the review window lists each photo with the reason it matched, and only the button *Apply* acts (macOS asks
once more before deleting). The audit lines are `LIB-DELETE`, `LIB-HIDE`, `LIB-UNHIDE` in `deletions.log`. What is done
follows the other switches: *Delete them from Photos* for deleted photos, *Hide them in Photos too* for hidden ones;
unhiding only applies to photos the app hid itself. A photo that also has a file is handled once, by the file.
`swift run mirror-cli --listing listing.json --library` prints this plan (and `--library-json` does it with a saved
library list); it never asks for permission to read Photos.

## Photos that vanished from iCloud

A photo you delete **permanently** (from *Recently Deleted*, or *Delete All* there) is in no list of iCloud any more, so
nothing above can see it. A fifth switch, **off** by default (*Offer to delete photos that are gone from iCloud
entirely*), finds such photos by absence, in two ways:

- **Recent photos, fast.** Every pass the helper also lists the newest 300 active photos (`--recent-active`, three
  pages, same run and cool-down as *Recently Deleted* and *Hidden*). The window counts only when its dates are in
  descending order and it is complete. A downloaded file (its date is the capture date) whose date lies strictly
  inside the window (newer than its oldest photo plus one day) and whose id7 is in neither the window nor *Recently
  Deleted* nor *Hidden* is absent; **two observations at least 45 minutes apart** make it a candidate, one where it is
  present resets it. Reason shown: *deleted permanently on the iPhone (not in Recently Deleted)*.
- **Older photos, slowly (safety net).**

- Once a week (the helper refuses to do it more often: `--active`, its own 7-day guard and back-off) the helper reads
  the **whole active library** and returns the id7 of every photo, together with *Recently Deleted* and *Hidden* from the
  same run. The read is slow on purpose (pages one after the other, with pauses, no retries, saved session only).
- The list is only used when the number of photos listed equals the number iCloud reports **before and after** reading.
  iCloud sometimes counts more than it lists (icloudpd issues #1523, #1562, #1572); then the helper says
  `active_complete: false`, gives no list and the run counts for nothing.
  A downloaded file (`..._<id7>.<ext>`, the id7 starts with `Q`) is **absent** when its id7 is in none of the three
  lists. It is offered only after it was absent in **two complete full-library reads at least 20 hours apart (in practice a week)**; one run where it is
  present resets it, and a partial, failed or skipped run changes nothing. A run where more than half of the files
  (at least 10) are absent counts no absence at all, because that points to a wrong list. A collision between two
  id7 values can only make a photo look *present*, never gone.
- A file that was never seen present counts only if it was downloaded before the first complete run (it came from
  iCloud, so it was there once); a file that arrives later has to be seen present first.
- Only for the main library (no *Library* setting) and the file match policy `name-id7`.
- **Never automatic**: the review window lists the files with the reason *gone from iCloud, probably deleted
  permanently*. *Apply* deletes the photo from Photos (macOS asks) and moves the file to the Trash; if you cancel the
  macOS dialog the file stays. Audit lines `GONE-DELETE` in `deletions.log`; the observations are in
  `gone-observations.json`.
- The app does not use `icloudpd --auto-delete` for this.

### Deleting in Photos → deleting in iCloud without reading the whole library

Before `icloudpd --delete-list` is called, every photo is classified with the newest list of iCloud (the saved
`icloud-lists-last.json` if it is younger than two hours, otherwise this pass's own helper run): in *Recently Deleted*
→ already deleted; *Hidden* → left alone (`--delete-list` cannot reach hidden photos); gone (absent from the window while
its date is inside it, or two complete library reads) → nothing to ask; present in the window → sent. Each skipped photo
gets one `info:` line with the reason. Without a usable list the photo waits for the next pass (its file is not moved to
the Trash either). Without this, `--delete-list` reads the whole library to look for a photo that is not there. A run
that ended with only `not_found`, or that was killed by our own stop or unlink (SIGTERM), is never retried.

`swift run mirror-cli --listing docs/examples/gone-listing.json --directory docs/examples/files --gone-state
docs/examples/gone-state.json` prints such a plan from saved files without touching anything.

## When something goes wrong

The header only says *Sync problem*; the details are written to the log (*three dots, Open log*), where the app also
writes its own steps.

The app looks at the log and at the process and reacts:

| Problem | Reaction |
|---|---|
| iCloud cannot be reached, or another error | tries again after 30 s, 2 min and 5 min |
| Port 8080 is held by an `icloudpd` left over from an earlier run | stops that process and restarts the sync |
| Sign-in is no longer valid | stops and tells you to link the account again |

If recovery does not help, a macOS notification explains what is wrong. The counter of attempts resets after ten quiet
minutes.

## Where the app keeps its data

| Path | Content |
|---|---|
| `~/Library/Logs/icloudpd-menubar/icloudpd.log` | `icloudpd` output and the app's own messages |
| `~/Library/Logs/icloudpd-menubar/deletions.log` | audit log of dry runs, deletions and moves to the Trash |
| `~/Library/Application Support/icloudpd-menubar/` | `activity.json` (history), `imported.json`, `deleted-from-icloud.json`, `mirrored-from-icloud.json`, `mirrored-hidden.json` (photos the app hid), `gone-observations.json`, `mac-deleted.json`, `history-deletions.json`, `photos-asset-index.json`, `photos-delete-token.data`, `icloud-purge-state.json`, `icloud-lists-last.json` (last list), `icloud-lists-state.json` (back-off of the helper), `photos-change-token.data` |
| `~/.pyicloud/` | the iCloud session, written by `icloudpd` |
| macOS preferences, `com.marlo.icloudpd-menubar` | the settings |

## How it works

```
Photos Sync (SwiftUI)
  ├─ starts   icloudpd --watch-with-interval … --recent N --webui-host 127.0.0.1 --mfa-provider webui …
  ├─ polls    GET  http://127.0.0.1:8080/api/status     state, progress, countdown
  │           GET  http://127.0.0.1:8080/api/activity   files downloaded by this icloudpd run
  ├─ acts     POST /resume (Sync now)                   ends the waiting period
  ├─ reads    Photos.sqlite (a copy)                    what is in Recently Deleted
  ├─ runs     icloudpd --delete-list FILE               deletes the matches in iCloud
  ├─ runs     helper/icloud_lists.py (read only)        photos in iCloud's Recently Deleted and Hidden
  ├─ deletes  PhotoKit (macOS confirms)                 photos from Photos
  ├─ hides    PhotoKit (isHidden)                       photos hidden in iCloud, and unhides them
  ├─ imports  osascript → Photos                        new downloads
  └─ saves    PhotoKit change history                   photos you add to Photos, to the download folder
```

- `icloudpd` finds a photo in iCloud without a search: iCloud cannot query by name or size, but the library is ordered by
  date. `--delete-list` first reads the newest 100 photos with one request and only then falls back to a binary search over
  the date, so recent photos are found in a few seconds.
- The web UI of `icloudpd` has no password. The app binds it to `127.0.0.1`; the option `--webui-host` controls that.
- The API and the options are documented in the `icloudpd` documentation ([web UI](https://icloud-photos-downloader.github.io/icloud_photos_downloader/webui.html), [reference](https://icloud-photos-downloader.github.io/icloud_photos_downloader/reference.html)) once merged.

## Build, tests, screenshots

```bash
./build_app.sh [output-dir]      # default: ./build → "Photos Sync.app"
swift run candidates-cli         # prints what the app would offer for deletion (read only)
swift test                       # unit tests of the matching and of the plan (Swift Testing)
python3 -m unittest discover -s helper   # tests of the iCloud helper (fakes, no network)
python3 helper/icloud_lists.py --username YOU > listing.json   # one read-only look at iCloud
swift run mirror-cli --listing listing.json   # what the app would do for it (touches nothing)
```

- The Swift package builds in `~/Library/Caches/icloudpd-menubar/build` and not in this folder, because a synced folder
  (OneDrive, iCloud Drive) corrupts SwiftPM's build database. Set `SCRATCH_PATH` to change it.
- The app icon is the icon of the Apple Photos app, copied from `/System/Applications/Photos.app` while building. It is
  not part of this repository; if it is missing, a generated icon is used.
- The Python side of `icloudpd` (`--delete-list`, the status API) is tested in the `icloudpd` pull requests above.
- Not covered by tests: PhotoKit itself (deleting, hiding and unhiding in a real Photos library) and the real iCloud;
  both were only exercised by hand.
- The screenshots in `docs/images` were taken from a demo instance with made-up data. The environment variables
  `PHOTOSSYNC_HOME` (folder for the app's own data) and `PHOTOSSYNC_DOC` (open a window or pane at start, such as
  `settings:photos`, `review` or `activity`) exist for that and are not needed in normal use.

## Limits and things to know

- The web UI port is fixed at 8080.
- Photos Sync links and syncs one Apple ID.
- Photos itself decides what a duplicate is when importing; the behaviour for a photo that exists in Photos was not
  tested in depth.
- Matching deleted photos by name and size can mis-match two different photos that share both; such photos are reported
  as ambiguous and skipped.
- Notification buttons (*Delete*, *Not now*) need the notification style *Alerts* for Photos Sync.
- The app is not notarised. Build it yourself, as described above.
