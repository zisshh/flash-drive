# FlashDrive — project status

This page holds the project's detailed status: what v0.1 is for, what has been built and proven, the
owner's acceptance trial so far, the defects it found, and every known issue in full. The
[README](../README.md) is the install and setup guide; its "What to expect" section keeps a short
list of the known issues.

## What it will do for the owner

The owner's requirements, in [`docs/REQUIREMENTS.md`](REQUIREMENTS.md):

1. **R1. The drive appears in Finder.** The cloud storage is a mounted volume you browse like a disk.
2. **R2. A folder made on the drive is made on Google Drive.** Creating a folder in Finder is passed
   straight through to the provider; there is no separate sync step.
3. **R3. A file dropped on the drive uploads to Google Drive.** The file is staged in a local cache
   and uploaded automatically a few seconds after the copy ends. The menu-bar app shows the upload
   queue, and quitting or ejecting waits for pending uploads unless you choose otherwise.

The first version (v0.1) also plans a bounded cache with a clear-cache action, safe eject, a small
status panel with upload progress and errors, a first-run checklist, and credentials kept behind
the login Keychain. The full list is in section 1 of
[`docs/design/01-architecture.md`](design/01-architecture.md).

**Deliberately out of scope for v0.1:** a file-system extension of our own; bundling rclone or
FUSE-T (you install them yourself); auto-update, notarization and launch at login; SFTP, share
links, conflict copies, bandwidth limits, client-side encryption and dropping files onto the
menu-bar icon (all later versions).

## Where it stands

All build slices are merged into main (design section 9), and the app is fully wired: it finds
rclone, shows the setup checklist, adds storage, mounts, uploads, ejects and quits. A review of
that wiring found and fixed fifteen defects, among them: only one FlashDrive can run per user
account, now enforced by a lock rather than a check that two quick starts could both pass; the
setup checklist opens by itself whatever the start-up order, once FlashDrive finds rclone (fixed
in code, not yet seen by a person; without rclone the menu offers **Open setup checklist**); a row with no rclone running no longer says "experimental"; and the developer option
for a local test folder, with the trial folder setting, exists only in Debug builds.

The cache now looks after itself (owner requirement R4). On the built-in mode, what you read, and about 2 MB
beyond each place read, is kept on the Mac for up to about a minute after you stop reading, also when the file is still open but
idle; a whole video played is kept whole for that time, even above the cache size, and on a nearly
full Mac it can take the disk below *Keep free on disk* (see the known issues). This replaced
streaming with nothing kept, which made previews and playback fail on the owner's Google Drive:
every 32 KB read became a new download
([`docs/research/12-read-performance-built-in-mode.md`](research/12-read-performance-built-in-mode.md),
section 6). Against a stand-in with a cloud drive's 1.2 s first-byte wait, a 200 KB file now opens
in 1.24 s instead of 15.8 s, and a jump in a video takes about 1.3 s instead of 17 to 39 s, when one
file is read at a time. On 2026-11-29 the owner confirmed on their real Google Drive that previews
and playback of PDFs and videos now work (see below). When a drive is ejected with nothing left to upload, its cache is given back
at once, and quitting and the next start do the same; a cache that still holds an upload is kept
until the file has gone. The FUSE-T routes keep the cached mode until manual check M-23 shows how
FUSE-T opens files ([`docs/research/09-cache-footprint.md`](research/09-cache-footprint.md)).

`scripts/test.sh` passes 878 tests in 91 suites; 21 of them are integration and Keychain tests,
which are skipped there. The integration tests need the real rclone copy (see "Build from source" in the [README](../README.md#build-from-source)) and run it
against a local folder: their last full run on main passed 21 tests in 11 suites, with no known
issue (4 of the 21, the FUSE-T and Keychain tests, are skipped there unless asked for). They cover the control client, creating an encrypted local remote, the mount manager on
rclone's built-in NFS mode (including owner requirements R2, R3 and R4 on a local folder),
clearing and giving back the cache, and an end-to-end test of the whole app logic.

**Changed on 2026-11-29, and how far each change has been checked.**
- **The sign-in window.** Five changes, in *Add storage* and in *Sign in again*:
  - The button **Open the browser again** now stays for the whole wait for the browser, in both
    windows. Before, it was gone a moment after the browser opened.
  - **Cancel** in *Add storage* now returns to the form, with what was typed, and never shows a
    failure line. Before, it showed "Sign-in stopped before the storage was saved. Try again."
    *Sign in again* already closed without a failure; that is unchanged.
  - While the window says "Saving", **Cancel** is greyed out, so a storage that is being saved can
    no longer look cancelled.
  - Choosing **Sign in again** while a sign-in runs, or closing *Add storage* and signing in again,
    shows "Starting sign-in…" until the old attempt has gone. Then the browser step follows.
  - A second sign-in right after a cancel waits for the old rclone to stop, at most 7 seconds. If it
    has not stopped by then, the window says "Another sign-in is still open". Before, a quick second
    sign-in was turned down at once with that line.

  Evidence: unit tests against a stand-in for rclone (`OpenBrowserAgainTests`, `SignInCancelTests`,
  the single sign-in slot tests and new `AddRemoteFlowTests`) and two independent code reviews; the
  second found nothing that must be fixed. The waiting and saving states have been looked at only as
  rendered pictures. **No person has seen any of it in the running app yet** (checks M-9 and M-26).
  Not tested at all: the app's own wiring of these windows (the app target has no tests), and a
  cancel at a few rarer moments, such as while rclone sets up its encryption.
- **A Release build and a disk image.** `scripts/build-clt.sh Release` builds an optimised Release
  app with only the Command Line Tools, and `scripts/package-dmg.sh` packs it into
  `build/dist/FlashDrive-<version>.dmg`, with a SHA-256 file beside it
  ([`docs/RELEASING.md`](RELEASING.md)). Before and after packing, the script checks the app's
  signature, that it is for Apple silicon only, that rclone is not inside, and that no file holds a
  local home-folder path or the user name; any finding stops it. It also verifies the image and its
  contents. The app is signed only *ad hoc* and is **not notarised**, so macOS rejects a downloaded
  copy until the person chooses *Open Anyway* (README, Install). **The Release build has never been
  started as an app by anyone.** Only its picture-rendering mode has run, from a copy taken out of
  the disk image: that exercises the drawing of the windows, not the menu bar item, the start-up,
  the Keychain, rclone or mounting. Nobody has watched the first-open messages either (checks M-24
  and M-25). The publishing steps in RELEASING.md had not been run when the disk image was made.

**The owner's acceptance has started.** The owner has run the first part of the trial by hand on
the built-in mode: mounting a drive, *Open in Finder* and dropping a file into it. That found three
defects:
- Finder's sidebar listed the drive as "localhost". Fixed: the built-in mode now hides that entry
  ([`docs/REQUIREMENTS.md`](REQUIREMENTS.md), R1).
- Finder refused a drop onto that listing. Fixed by the same change.
- The menu bar item can't be used inside Bartender, even from `/Applications`. Fixed: the item has
  been rebuilt, and on 2026-11-28 the owner confirmed it works inside Bartender 7 on macOS 27 (see
  the known issues below).

The owner also uses the built-in mode on their real Google Drive. There, Finder showed the spinning
wheel and a preview of a PDF or an MP4 never showed. Fixed: the built-in mode now keeps what it
reads for about a minute (research 12), and on 2026-11-29 the owner confirmed that the PDFs and
videos on that drive now preview and play (see the known issues below).

Known issues that remain:
- On the experimental built-in mode, FlashDrive keeps Finder's hidden `.DS_Store` and `._` files
  on this Mac and never uploads them (on every route, as a kept cache may be mounted later on
  FUSE-T); they are discarded with the cache once nothing else is waiting to upload (design
  section 4.6). Ones already on the storage are hidden and left alone. A file you copy in on
  purpose whose name is `.DS_Store` or starts with `._` (for example from an unpacked archive)
  never uploads either and is discarded with the cache. This mode itself cannot keep tags and
  other Finder information on copied files, so a copy may say that it could not copy them (`cp`
  reports extended attributes). How Finder behaves is the owner's check, M-22, which also checks
  that none reaches the storage on FUSE-T.
- On the experimental built-in mode, the drive has no entry in Finder's sidebar; open it with
  *Open in Finder* in the FlashDrive menu.
- The built-in mode's read fix (research 12) was measured on a stand-in with an artificial delay.
  **Confirmed by the owner on real Google Drive on 2026-11-29:** at 23:48 on 2026-11-28 the owner
  installed the build of main at the merge of fix/readmany with `scripts/install.sh` (the Command
  Line Tools path). The installed program is byte-identical to that build, and the drive's rclone
  runs the built-in mode with exactly `--vfs-cache-mode full --vfs-cache-max-age 30s
  --vfs-read-ahead 2M --buffer-size 0`, on macOS 27. Shortly after midnight the owner reported "the
  videos and pdfs are playing": previews and playback of PDF and video files on that drive work.
  At 00:18, with the drive mounted and nothing being read, the cache folder held 16 KB in all, so
  nothing read earlier was still kept. Still not reported or measured on Google Drive: how long a
  preview takes to appear; Drive's real first-byte wait; a folder of videos in icon view against
  list view (several files at once, below); the disk used while a video plays, and how soon it is
  given back; the 6.4 s listing of the drive's top folder, which the stand-in did not reproduce;
  whether any new `.DS_Store` or `._` file appears at drive.google.com, and Finder's message when a
  tagged file is copied (check M-22); and the App Nap column. Opening a Google Doc, Sheet or Slides
  file from the drive on this mode is untested and may fail or show an empty file (check M-4). The
  owner has asked what the disk use while reading means and has been answered, but has not yet
  said whether they accept it (R4).
- On the built-in mode, a file being read can take the disk below *Keep free on disk*: rclone's
  clean-up skips a file while it is read, so on a nearly full Mac a video playing can take the disk
  down to almost nothing free until rclone frees it and carries on. A test left 3.7 MB free, with
  playback continuing. macOS may warn that the disk is almost full, and other apps' saves may fail
  at that moment. Not fixed.
- On the built-in mode, "one wait per jump" holds for one file at a time. With eight files read at
  once, which a Finder folder of videos in icon view may do, the harness's eight-files step (the
  start and end of 12 files) now takes 32 s instead of 98 s: the slowest file 21.6 s instead of
  88 s, and a preview opened meanwhile 9.4 s instead of 14 s, against 3.1 s per file and 1.3 s for
  the preview one at a time. The built-in mode now reads 2 MB ahead, so a file no longer restarts
  its download while it waits. The rest remains: rclone's NFS server answers one request at a time
  for the whole drive, so each file's wait for the cloud queues behind the others', and no setting
  changes that (research 12, section 6.4).
- An eject or quit normally takes a second or two, but can take up to about half a minute when the
  Mac is busy with other network volumes: macOS is then slow to let go of a freshly mounted drive,
  and FlashDrive waits until its own forced unmount has finished (design section 3.5). During such
  an eject the row may read "Files still open" with *Force eject*, even when no file is open.
- The recommended FUSE-T routes have never run, because FUSE-T is not installed on the build Mac.
- Apart from the owner's own use of their real Google Drive on the built-in mode (above), nothing
  has been tested against a real Google account, or against the Keychain.
- The menu bar item was found unusable inside Bartender 7 on macOS 27, and running FlashDrive
  from `/Applications` did not fix it. The item is now an AppKit status item with its own panel
  (design section 6.1, [`docs/research/11-menu-bar-managers.md`](research/11-menu-bar-managers.md)).
  The review fixes on top (a plain click by default, with the macOS 27 session behind the
  `StatusItemUsesSession` setting; explicit cancel on close; reopen; the main menu check) pass their
  tests. While Xcode was missing they were built with the Command Line Tools fallback
  (`scripts/build-clt.sh`) and the self-test of the live item passed. **Fixed and confirmed by the
  owner on 2026-11-28:** the owner installed that build with `scripts/install.sh`, started it from
  `/Applications` with the trial command, started Bartender 7 after it, and the item now works
  inside Bartender. The app's own log of that run agrees: every click opened the panel by the plain
  click (the session setting was never turned on). Still not checked by anyone: the other steps of
  the owner's checklist for the rebuilt item (design 02-acceptance), the session setting under a
  menu bar manager, any other menu bar manager, and the build with the full Xcode.
- Apart from that first trial (mounting, *Open in Finder* and dropping a file), nobody has operated
  the interface by hand. The rest has only been checked through its rendered pictures.

Limits a person who receives the app meets:
- **Version 0.1 cannot remove one storage.** There is no button for it. The only way is to remove
  FlashDrive and everything it keeps, then add back the storage to keep (README, "Remove").
- **The app has no icon of its own.** Its asset catalog holds no app icon, so Finder and the
  Applications folder show macOS's plain app icon. The menu bar item has its own drive symbol.
- **The app identifier is still the placeholder `com.example.flashdrive`.** It names the Keychain
  item that holds the rclone settings password (`com.example.flashdrive.rclone-config`), the
  settings, cache and log folders, the single-instance lock, the preferences and the log
  subsystem. `com.example` belongs to nobody, so it cannot be registered for a Developer ID
  signature or notarisation. Changing it later leaves the existing Keychain item and folders
  behind unless the app is taught to move them, so it is cheaper to change before anyone else
  installs the app. Until then, every build, Debug or Release, uses the same data and Keychain item.
- **macOS 26 or newer, on Apple silicon only.** The app is built only for arm64 and asks for
  macOS 26.0. It has only been used on macOS 27; an Intel Mac or an older macOS is not supported.

Facts learned during the build are recorded in the design (sections 11 and 15). The owner's
step-by-step checks are in [`docs/design/02-acceptance.md`](design/02-acceptance.md).

**Try it now.** Part 1 of [`docs/design/02-acceptance.md`](design/02-acceptance.md) is a
ten-minute trial that installs nothing and touches nothing real. It uses a trial folder for the
app's files, a local folder for the storage, and the rclone copy in `.tools/`. It ends with a
command that shows no cache is left in the trial folder after eject and quit, and Part 3, R4 adds
an optional check that shows the disk use while a large file is read.

| Slice | What | State |
|---|---|---|
| S0 | Skeleton and frozen contracts (interfaces, fakes, scripts) | Merged |
| S1 | Environment detection (find rclone, detect FUSE-T, probe mount) | Merged |
| S2 | rclone control client (`RcClient`, HTTP to rclone's local control port) | Merged |
| S3 | Settings and the mount command builder | Merged |
| S4 | Mount manager (start, supervise and stop one rclone per drive) | Merged |
| S5 | Remotes and credentials | Merged |
| S6 | Presentation and the app shell | Merged |
| S7 | Activity and error classification | Merged |
| S8 | Lifecycle: quit, clear cache, system events | Merged |
| S9 | Composition and flows | Merged (S9a flows and remaining views; S9b final wiring) |
| S10 | Acceptance: manual checks by the owner | Guide ready; the owner has started Part 1, and confirmed previews and playback on their Google Drive on 2026-11-29 |
