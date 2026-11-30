# 10 — How the built-in mode (route a, `rclone nfsmount`) presents in Finder

Measured 2026-11-28 with rclone v1.76.0 (osx-arm64) on macOS (Darwin 27.0, arm64). The storage was a plain local
folder. No app code was changed and FlashDrive.app was not launched. Finder was not driven. Every Finder-facing value
below was read through `URL.resourceValues`, so anything about what Finder *draws* is an inference, not a measurement
(§5 says which parts).

## 1. Summary in plain words

- **Why the sidebar says "localhost".** On route a the volume already carries the drive's name. The mount folder is
  named after the drive, and macOS reports that folder name as the volume name: on the owner's own running mount,
  `volumeName` is `test-drive`. What says "localhost" is the *server*. rclone always mounts `localhost:/`, so the
  volume's remount address is `nfs://localhost/`. The sidebar entry carries the server's name, not the volume's.
  That last step is an inference from these values (§5), because Finder itself was not read.
- **Why the drop was refused.** The owner dropped onto the row under *Network > localhost*. That row is the server's
  listing, not the drive's folder, so Finder treated the drop as a change to the server "localhost" and asked for an
  administrator. Dropping into the drive's own folder works, and did in the owner's trial.
- **No rclone flag renames the server.** `--volname` and `--devname` change nothing on macOS. `-o nobrowse` passes
  straight through to `mount` and marks the volume "not browsable", which is what keeps a volume out of Finder's
  sidebar and off the Desktop. `--nfs-mount-path` changes the source to `localhost:/<path>`, and the volume then
  takes that last path component as its name. The host is still `localhost`.
- **Running our own `mount` gives no better name.** Doing it by hand next to `rclone serve nfs` only lets the host be
  `127.0.0.1` or a `<word>.localhost` name, and host names cannot hold spaces. It also makes the app responsible for
  unmounting: when the server stopped, the mount stayed behind and reading it hung.
- **Recommendation, step 1 (smallest; ship it):** add `-o nobrowse` to route a. That is one option in
  `MountCommandBuilder`. The misleading "localhost" entry goes away, and the drive is reached through its folder
  (`<mount root>/<Display Name>`, which the app's *Open in Finder* already opens). The mount lifecycle does not change
  at all, because rclone still mounts and unmounts.
- **Step 2 (optional, only if the owner's Finder check 2 says it helps):** wrap the remote in rclone's `combine`
  backend and pass `--nfs-mount-path "/<Display Name>"`. The export then carries the drive's name. It is a bigger
  change, with the side effects listed in §4.2.
- **For the owner to confirm in Finder.** Does `nobrowse` really remove the sidebar entry, and do drops into the folder
  still work? With the named export, does any entry show the drive's name, and does dropping onto it work? Two
  copy-paste checks are in §6.

## 2. Method

- **Arguments.** Route a's arguments come from `MountCommandBuilder.plan` (`.nfsmount`):
  `nfsmount <id>:<root> <mount root>/<name> --addr 127.0.0.1:0 --config … --cache-dir … --volname <name>`, the route a
  cache flags (`--vfs-cache-mode writes`, max size, min free, max age, poll 30s, `--buffer-size`,
  `--vfs-write-back 30s`, dir cache, poll interval) and `--exclude ._* --exclude .DS_Store`. The child environment was
  `HOME`/`TMPDIR` in the scratch folder, `LANG=en_US.UTF-8` and `PATH=/usr/bin:/bin:/usr/sbin:/sbin`. The config
  password, the password command and the remote control server were left out, because a local remote needs none of
  them. The rc server was added back for one run (§4.2) to read `vfs/queue`.
- **Storage.** The storage was a `type = local` remote named `scr`, pointed at `<scratch>/storage`, and each mount
  folder was `<scratch>/mnts/<name>`.
- **Probe.** A small Swift program (`probe`) read these URL resource values on the mount folder: `volumeName`,
  `volumeLocalizedName`, `volumeIsBrowsable`, `volumeIsLocal`, `volumeIsEjectable`, `volumeIsRemovable`,
  `volumeIsInternal`, `volumeURLForRemounting` and the volume URL. With `--rw` it also created a folder, wrote a file
  (`probe file.txt`), read it back, removed both and checked that they were gone.
- **Each candidate.** Each candidate went through one script. It started rclone under `timeout`, recorded the PID,
  waited until the mount table listed the folder, and printed rclone's own "Running mount command" log line, the
  `mount` line and the probe output. It then sent SIGTERM to its own rclone PID only and checked that the PID had
  exited and that the mount table entry was gone.
- **Serve nfs runs.** These started `rclone serve nfs scr:<storage> --addr 127.0.0.1:<port>` and mounted it with
  `/sbin/mount -o port=<p>,mountport=<p>,tcp[,nobrowse] <host>:<export> <folder>`, then unmounted with
  `/sbin/umount <folder>`.
- **Owner's mount.** The owner's running mount was only *read*, with the same probe and no `--rw`. Nothing of theirs
  was unmounted or signalled.
- **Cleanup.** At the end, every recorded PID had exited, and `mount | grep <scratch>` listed nothing. The owner's
  `localhost:/` mount was still listed, unchanged.

## 3. Candidates and measured values

On every NFS mount below, `volumeLocalizedName` equalled `volumeName`, `volumeIsLocal` was false, `volumeIsEjectable`
and `volumeIsRemovable` were false, and `volumeIsInternal` was nil. The table leaves those columns out. "rw" means that
creating a folder, writing, reading back and removing all worked. "unmount" means SIGTERM to our rclone (or `umount`
for the `serve nfs` rows) left no mount table entry and no live PID.

| # | Candidate | Mount source and command (rclone's log) | Mount line flags | volumeName | Browsable | URLForRemounting | rw | unmount |
|---|---|---|---|---|---|---|---|---|
| owner | Owner's running trial (read only) | `localhost:/` | nodev, nosuid | `test-drive` (the folder) | true | `nfs://localhost/` | not tried | not touched |
| base | Route a as the app runs it today | `mount -o port=P -o mountport=P -o tcp localhost:/ <mnt>` | nodev, nosuid | `Base Drive` (the folder) | true | `nfs://localhost/` | ok | ok, "Unmounted rclone mount" |
| a1 | `-o nobrowse` | `… -o tcp -o nobrowse localhost:/ <mnt>` | nodev, nosuid, **nobrowse** | folder name | **false** | `nfs://localhost/` | ok | ok |
| a6 | `--fuse-flag -o --fuse-flag nobrowse` | same as a1 | nobrowse | folder name | false | `nfs://localhost/` | ok | ok |
| a2 | `--fuse-flag nobrowse` | `… -o tcp nobrowse localhost:/ <mnt>` | not mounted | — | — | — | — | rclone exited: `mount` usage error, "exit status 64" |
| a3 | `--devname "A3 Drive"` | unchanged from base | nodev, nosuid | folder name | true | `nfs://localhost/` | ok | ok |
| a4 | `--volname "Other Name"` (folder "A4 Drive") | unchanged from base | nodev, nosuid | `A4 Drive` (**not** "Other Name") | true | `nfs://localhost/` | ok | ok |
| a5 | `--nfs-mount-path "/Nested Drive"` (an existing subfolder of the remote) | `… localhost:/Nested Drive <mnt>` | nodev, nosuid | **`Nested Drive`** (the export, not the folder) | true | `nfs://localhost/Nested%20Drive` | ok | ok |
| a7 | `combine` remote with one upstream `"Test Drive=scr:<storage>"`, plus `--nfs-mount-path "/Test Drive"` (folder "A7 Folder") | `… localhost:/Test Drive <mnt>` | nodev, nosuid | **`Test Drive`** | true | `nfs://localhost/Test%20Drive` | ok | ok |
| a8 | a7 with display name `Team's Drive` and `-o nobrowse`, rc on | `… -o nobrowse localhost:/Team's Drive <mnt>` | nobrowse | `Team's Drive` | false | `nfs://localhost/Team's%20Drive` | ok; a file written through it reached `<storage>/kept.txt` | ok |
| b1–b3 | `serve nfs` and own mount of `localhost:/Test Drive`, with and without `nobrowse`, and `127.0.0.1:/Test Drive`; the folder does not exist in the remote | `mount_nfs: can't mount /Test Drive from localhost onto …: No such file or directory`, exit 2 | not mounted | — | — | — | — | nothing to unmount |
| b4 | `serve nfs` and own mount of `localhost:/Nested Drive` (exists), folder "B4 Folder" | as written | nodev, nosuid | `Nested Drive` | true | `nfs://localhost/Nested%20Drive` | ok | `umount` ok |
| b5 | b4 with `nobrowse` | as written | nobrowse | `Nested Drive` | false | `nfs://localhost/Nested%20Drive` | ok | ok |
| b6 | b4 written as `127.0.0.1:/Nested Drive` | as written | nodev, nosuid | `Nested Drive` | true | `nfs://127.0.0.1/Nested%20Drive` | ok | ok |
| b7 | `127.0.0.1:/` | as written | nodev, nosuid | folder name | true | `nfs://127.0.0.1/` | ok | ok |
| b8 | `localhost:/` with `nobrowse` | as written | nobrowse | folder name | false | `nfs://localhost/` | ok | ok |
| b9 | `test-drive.localhost:/` (a `*.localhost` name resolves to loopback) | as written | nodev, nosuid | folder name | true | `nfs://test-drive.localhost/` | ok | ok |
| b10 | b7-style own mount, then the `serve nfs` process stopped with SIGTERM | — | **entry stayed** | — | — | — | `ls` into it **hung** (killed by `timeout` after 10 s, exit 124) | `umount` cleared it, exit 0 |

**Further findings.**

- **(a) The nfsmount flags.** The full v1.76.0 `rclone nfsmount --help` lists these flags that touch the mount
  command or its source: `-o/--option`, `--fuse-flag`, `--nfs-mount-path`, `--volname`, `--devname`,
  `--network-mode` ("supported on Windows only") and `--sudo`. `--sudo` runs mount as root and is out of scope (no
  sudo). Only `-o`, `--fuse-flag` and `--nfs-mount-path` reach `mount`. `--fuse-flag` places a bare argument before
  the source, so it needs its own `-o`. `--volname` and `--devname` never appear in the command and change no measured
  value (this confirms 06 item 16).
- **(b) Serve nfs export paths.**
  - The server does not accept just any export path. The path must be an existing folder of the served remote; a
    missing one is ENOENT.
  - The volume takes the last component of the export path as its name, and a name with a space works (the remount
    URL encodes it as `%20`). When the export is `/`, the name is the mount folder's.
  - `nobrowse` works on both host spellings.
  - `127.0.0.1` changes only the host in the remount URL.
- **(c) The man pages.** `man mount_nfs` and `man mount` have no option that sets the name a volume is shown under.
  The only option about how Finder lists a volume is `nobrowse`: "This option indicates that the mount point should
  not be visible via the GUI (i.e., appear on the Desktop as a separate volume)." (`man mount`). `mount_nfs` takes
  `mount`'s `-o` options plus NFS options (`port`, `mountport`, `tcp`, …), and none of the NFS options is about
  naming.
- **(d) Later releases.** rclone.org/changelog (read 2026-11-28) lists no release after v1.76.0 (2026-11-06). The
  v1.76.0 notes have no nfsmount or serve nfs entry. The current nfsmount page describes `--volname` only in its
  Windows section. Nothing official says a later release changes how nfsmount names its volume.
- **Combine backend details** (from the a7/a8 runs, plus `rclone lsf` on the combine remote):
  - The upstream name may hold a space, an apostrophe, unicode, a comma, a leading space, or `"` (written doubled
    inside the quoted entry).
  - A name containing `=` fails: rclone splits at the first `=` and rejects the rest as a remote name ("config name
    contains invalid characters").
  - `vfs/queue` names carry the prefix: `["Team's Drive/kept.txt"]`.
  - `vfs/refresh` with no `dir` refreshes the combine root (one virtual folder), not the drive's folder.
  - `vfs/stats` reports `fs` as `fdview{…}`.
  - With a local upstream, `backend features` shows `ChangeNotify: false`. Local has no change notification, so this
    says nothing about Drive (UNVERIFIED).

## 4. What Finder would show, and the recommendation

### 4.1 What the measured values can tell

| Candidate | Sidebar ("Locations") | Desktop icon | Drive's folder under the mount root | "Network > <host>" listing |
|---|---|---|---|---|
| base (today) | an entry named after the host, **"localhost"** (matches the owner's report) | yes, a volume icon | works (owner confirmed a drag-in uploaded) | a row that refused a drop (owner's report) |
| `-o nobrowse` (a1) | **no entry expected** (not browsable) | none expected | unchanged, the same file system | no entry expected |
| named export (a5/a7) | probably still **"localhost"**, because the host is unchanged | likely `Test Drive` | unchanged | the row may now read `Test Drive` and map to the mounted volume |
| named export plus `nobrowse` (a8) | none expected | none | unchanged | none expected |
| `127.0.0.1` / `<word>.localhost` host (b6, b7, b9) | "127.0.0.1" or "test-drive.localhost"; no spaces possible | yes | unchanged | as base |

### 4.2 Recommendation

**Step 1 — add `-o nobrowse` to route a.** This is the smallest reliable change, and it meets the fallback goal: no
misleading "localhost" entry, and the drive is reached through its own folder. No measured candidate can put the
display name on the sidebar entry, because that entry follows the host and the host is always a host name (§4.1).

- **The change:** `MountCommandBuilder.fuseOptions`, `case .nfsmount: options = []` becomes `["nobrowse"]`. rclone
  then runs `mount … -o tcp -o nobrowse localhost:/ <mnt>` (measured, a1).
- **Files:**
  - `FlashDriveCore/Sources/FlashDriveCore/Mount/MountCommandBuilder.swift`: 1 line plus its doc comment.
  - `FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/a.golden.txt` and `a-local.golden.txt`: insert `-o` and
    `nobrowse`, and fix the header comment that says "no -o".
  - `MountCommandBuilderTests.swift`: one new expectation that route a carries `-o nobrowse` and the FUSE routes do
    not.
  - `docs/design/01-architecture.md` §4.2: the flag table, and the as-built note that says only the FUSE-T routes get
    `-o`.
  - About 10 lines in all.
- **Lifecycle: unchanged.**
  - **Who mounts and who unmounts:** rclone still runs `mount` itself and unmounts on SIGTERM. Measured on a1: "Unmounted
    rclone mount", PID gone, no entry left.
  - **SIGTERM:** the reducer's `terminate` effect (`.signal(.terminate)` plus the 10 s unmount watch) is untouched.
  - **Crash:** a crash leaves the same stale `localhost:/` entry as today.
  - **Stale mounts at startup:** `MountPointGuard` finds stale entries by mount point path (`mountEntry(at:)`), then
    runs `umount` and `diskutil unmount force`, so it works the same. The extra `nobrowse` flag in the mount line
    changes nothing.
  - **Reducer and supervisor:** no state, event or effect in `MountReducer.swift` or `MountSupervisor.swift` changes.
- **Risks:**
  - The drive disappears from Finder's sidebar and Desktop entirely. The owner should look at the sidebar and the
    Desktop in check 1 (§6).
  - Users find it through the app's *Open in Finder*, or by adding the folder to the sidebar's Favorites themselves.
  - Finder's own Eject goes away. Finder's Eject would have bypassed the app's upload drain anyway, so the menu's
    Eject becomes the only one.
  - Whether drops into the folder still work after `nobrowse` is for a person to confirm. The file system is the same
    one, and drops into the folder worked before.

**Step 2 (optional) — a named export through `combine` and `--nfs-mount-path`.** Do this only if check 2 shows that
Finder then lists the drive under its own name and accepts drops on it.

- **What it does:** builds an env-defined remote (`RCLONE_CONFIG_<X>_TYPE=combine`,
  `RCLONE_CONFIG_<X>_UPSTREAMS="\"<Display Name>=<id>:<root>\""`). It mounts `<X>:` with
  `--nfs-mount-path "/<Display Name>"`, with or without `nobrowse`.
- **Lifecycle:** still unchanged. rclone mounts and unmounts (a7, a8 measured).
- **Cost:**
  - Source building, plus an env remote in `MountCommandBuilder`.
  - Display names containing `=` must be refused, or must fall back to step 1.
  - The *Refresh* action and `refreshRoot` (`MountSupervisor.swift:371`, `ActivityMonitor.refresh`) must pass
    `dir=<Display Name>`, or a refresh does nothing useful.
  - `vfs/queue` and transfer names carry a `<Display Name>/` prefix that `MenuPresenter`/`ActivityMonitor` show and
    match on, so the prefix must be stripped.
  - Golden fixtures and tests change.
  - Estimate: 4–6 files, roughly 60–100 lines with tests.
- **Risks:**
  - Drive change polling through `combine` is UNVERIFIED.
  - A second backend layer sits on every operation.
  - The sidebar would probably still say "localhost" when browsable.

**Rejected — `rclone serve nfs` plus the app running `mount` itself.** It gives no better name than step 2. The host
can only be `localhost`, `127.0.0.1` or a `<word>.localhost` name without spaces. It moves the lifecycle into the app:

- the supervisor would need new "mount after the server is up" and "unmount before the signal" effects;
- an rclone crash or a SIGTERM leaves a hard NFS mount whose reads hang (b10);
- an app crash leaves both a server and a mount behind.

It is the largest change and the riskiest.

## 5. What only a person looking at Finder can settle

- **Sidebar label.** What label the sidebar shows for each candidate. That it follows the server host is an
  inference: the owner's mount reports `volumeName = test-drive`, yet the sidebar said "localhost".
- **nobrowse.** Whether `nobrowse` removes the sidebar entry, the Desktop icon and the *Network > localhost* item, and
  whether a drop into the drive's folder still uploads.
- **Named export.** Whether a named export changes any visible label to the drive's name, and whether dropping onto
  that entry works or still asks for an administrator.

## 6. Owner's check commands

Run these in Terminal from the checkout folder (the `flash-drive` folder that holds `.tools`). They use their own
scratch folder, `~/fd-finder-check`, and a random port. They do not touch the running trial, its folder or the app.
Each check runs in the foreground: look in Finder, then press **Ctrl-C** in that Terminal window, and rclone unmounts
by itself (this was verified with a stand-in home folder: exit 130, "Unmounted rclone mount", no mount left behind).

Set-up (once):

```sh
mkdir -p ~/fd-finder-check/storage ~/fd-finder-check/cache ~/fd-finder-check/"Check Drive"
```

**Check 1 — step 1 (`nobrowse`).** Look for a "localhost" entry in the sidebar or on the Desktop. Open
`~/fd-finder-check/Check Drive` in Finder and drop a file into it. The file should appear in
`~/fd-finder-check/storage` within about 30 s.

```sh
.tools/rclone/rclone-v1.76.0-osx-arm64/rclone nfsmount ~/fd-finder-check/storage ~/fd-finder-check/"Check Drive" --addr 127.0.0.1:0 --config "" --vfs-cache-mode writes --cache-dir ~/fd-finder-check/cache -o nobrowse
```

**Check 2 — step 2 (named export, browsable).** Look at what the sidebar entry, the Desktop icon and the *Network >
localhost* listing are called. Try dropping a file onto each of them.

```sh
RCLONE_CONFIG_FDCHECK_TYPE=combine RCLONE_CONFIG_FDCHECK_UPSTREAMS="\"Check Drive=$HOME/fd-finder-check/storage\"" .tools/rclone/rclone-v1.76.0-osx-arm64/rclone nfsmount fdcheck: ~/fd-finder-check/"Check Drive" --nfs-mount-path "/Check Drive" --addr 127.0.0.1:0 --config "" --vfs-cache-mode writes --cache-dir ~/fd-finder-check/cache
```

Afterwards, if the Terminal window was closed before you pressed Ctrl-C, unmount only this folder:

```sh
umount ~/fd-finder-check/"Check Drive"
mount | grep fd-finder-check     # prints nothing when it is gone
```

Then move `~/fd-finder-check` to the Trash in Finder.

## 7. Decision

Decided by the manager after this research (branch `fix/findername`):

- **Step 1 is built.** Route a now mounts with `-o nobrowse` (candidate a1, §4.2). The drive has no entry in Finder's
  sidebar or on the Desktop, so the misleading "localhost" entry, which refused drops, is gone. The drive is reached
  through its folder: *Open in Finder* in the FlashDrive menu opens it, and the folder can be dragged into the
  sidebar's Favorites. The FUSE routes are unchanged.
- **How it is proven.** A builder test and the golden command lines pin `-o nobrowse` on route a only. Against the
  real rclone, I3a checks that the mount line carries `nobrowse`, that the folder reports `volumeIsBrowsable` false,
  that a new folder and a written file still work, and that eject leaves no mount. The rclone-killed test checks that
  the stale-mount clean-up still finds and clears a `nobrowse` mount.
- **The interface says so.** The consent window for the built-in mode has a point about it, and Part 1 of
  `docs/design/02-acceptance.md` asks the owner to report any "localhost" entry that still appears.
- **Step 2 (the `combine` named export) is not built.** It waits for the owner's check 2 (§6).
- **Running our own mount stays rejected** (`rclone serve nfs` plus the app running `mount` itself, §4.2): it gives
  no better name than step 2, and it would move the mount lifecycle out of rclone.
- A sidebar entry under the drive's own name is expected only on FUSE-T, and is still unverified (check M-2).
