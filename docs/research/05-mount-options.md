# 05 — Ways to show cloud storage in Finder without a paid Apple entitlement

Researched 2026-11-27 by worker-1. I used public documentation and open-source repositories only. Nothing was installed, mounted or built. I fetched nothing from the vendor we studied.

**How to read this.** Each claim carries a source tag such as `[S12]`. The full URLs are in the **Sources** section at the end. `UNVERIFIED` means no source I could read confirms the claim. It may be inference, a vendor claim, or a search-engine excerpt from a page that blocked automated reading; the tag says which. Effort figures are my own estimates, marked *(estimate)*.

**Scope.** The target is Must items 1–10 in `01-product.md` §12, for a personal-use build on this Mac. The headline items are a Finder location showing real sizes with zero bytes on disk, byte-range streaming, a bounded LRU cache, writes, and remote change detection.

---

## 0. Facts about this Mac (read-only checks)

| Check | Result |
|---|---|
| `command -v rclone` | nothing found, exit code 1. Also absent from `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin`. **rclone is not installed.** |
| `sw_vers` | macOS 27.0 (build string `26A428`), `uname -m` = arm64 |
| `/sbin/mount_nfs`, `/sbin/mount_webdav` | both present (built into macOS) |
| `/Library/Filesystems` | holds only `NetFSPlugins`, so **macFUSE is not installed** |
| `/Library/Application Support/fuse-t`, `/usr/local/lib/libfuse-t.dylib` | absent, so **FUSE-T is not installed** |

## 1. The free-account constraint, stated once

Apple's capability table for macOS has three columns: paid **ADP**, **Developer ID**, and **Apple Developer**. The last is the free account, which "can't distribute apps" [S26]. Rows that matter to us:

| Capability | Paid ADP | Developer ID | Free Apple Developer |
|---|---|---|---|
| **FSKit Module** | yes | yes | **no** [S26] |
| FileProvider Testing Mode (development only) | yes | yes | **no** [S26] |
| System Extension | yes | yes | no [S26] |
| **App groups** | yes | yes | **yes** [S26] |
| App Sandbox, Hardened runtime, Keychain sharing | yes | yes | yes [S26] |

File Provider itself is not a row in that table. A replicated File Provider extension needs an App Group, as Apple's own sample shows [S28], and the free column allows App Groups [S26].

**Consequence:** we cannot sign our own FSKit module without paid membership [S26]. Every option below either uses only built-in macOS clients (NFS, WebDAV), or borrows an FSKit or kernel extension that a third party already signed (macFUSE, FUSE-T).

**Running unsigned or ad-hoc code locally.** Gatekeeper's notarization check fires on first launch only when the app carries the quarantine attribute. An app we build ourselves is not quarantined, so it needs no notarization [S44] (search excerpt; page not read in full). Apple-silicon code must be at least ad-hoc signed [S45] (search excerpt). So an ad-hoc-signed menu-bar app with **no restricted entitlements** runs on this Mac. That covers options (a), (b), (c) and (e).

---

## 2. Candidates

### (a) Local loopback NFS server + built-in `mount_nfs` (rclone `nfsmount`)

**How it works.** `rclone nfsmount` starts rclone's built-in NFS server (`serve nfs`) and mounts it with the OS's own NFS client. It "does not require any third-party FUSE software" [S1][S5]. The server is NFSv3 and has no authentication, so it should bind to loopback only [S2]. rclone's server is built on `willscott/go-nfs` [S43][S41]. NFS READ calls carry an offset and a count, so the protocol reads byte ranges natively [S49].

**What the user installs or approves.** Only the rclone binary. The precompiled binary from rclone.org is needed for FUSE `mount`, because **Homebrew's rclone "will not support mount"** [S36]. Whether the Homebrew build still has `nfsmount`, which is pure Go, is UNVERIFIED (my inference). A browser-downloaded binary is quarantined; rclone documents `xattr -d com.apple.quarantine rclone` [S36]. Users run `nfsmount` into a home-folder path without sudo [S3][S4]. Whether macOS 27 asks for a TCC "Network Volumes" permission is UNVERIFIED for nfsmount. FUSE-T, which also mounts over NFS, documents that prompt [S22].

**Signing.** Our app needs nothing special. Ad-hoc signing is enough, because we only spawn a process that needs no third-party software [S1][S5]. No entitlement is involved [S26].

**Finder behaviour.**
- *Sizes:* the volume size comes from the remote's `about` data. Remotes that report no limit show used space plus 1 PiB free [S1]. Per-file sizes come from the remote listing (NFS GETATTR) [S49].
- *Writes:* **without `--vfs-cache-mode`, an nfsmount on macOS is read-only** [S1]. In 2024 users reported that writes via Finder failed [S4]. Whether that is fixed in v1.76.0 [S48] is UNVERIFIED.
- *Range streaming:* with `--vfs-cache-mode full`, the cache holds sparse files and downloads only the parts that were read. `--vfs-read-ahead` is on disk and `--buffer-size` is in memory [S1]. `--vfs-cache-max-size` bounds the cache [S1].
- *Thumbnails, Quick Look:* Finder reads file contents to make thumbnails [S51] (search excerpt). Expect reads of every visible media file.
- *Spotlight:* network volumes are not indexed by default; `mdutil -i on` gives mixed results [S46] (anecdotal).
- *Rename and delete:* plain NFS RENAME/REMOVE map to rclone moves and deletes [S49]. Whether Finder deletes immediately instead of moving to Trash on this volume type is UNVERIFIED.

**Stability on macOS 26 and 27.** Official docs call it **Experimental** [S1]. On 2025-08-14, rclone's macOS maintainer measured nfsmount reads of **~28 kB/s against 31 MB/s** for FUSE `mount`. They called it "always a bit problematic on macOS" and recommended FUSE-T instead [S3]. In August 2026 the same maintainer still called nfsmount experimental and uses FUSE-T themselves [S5]. I found no macOS 27 report: UNVERIFIED.

**Licences.** rclone is MIT [S39]. go-nfs is Apache-2.0 [S41]. macOS's `mount_nfs` is part of the OS.

**Effort.** About 1–2 days to wrap the process in a menu-bar app *(estimate)*. The stability work belongs to rclone and is out of our hands.

### (b) Local WebDAV server + built-in `mount_webdav`

**How it works.** `mount_webdav` mounts an http(s) WebDAV collection on a mount point [S8]. The client is Apple's open-source `webdavfs`, which is a kext plus a user-space agent [S9a]. rclone's `serve webdav` would be the local server [S11].

**What the user installs or approves.** Nothing beyond the server; the client is built in [S8]. Credential and "server not responding" dialogs come from the OS, and `-S` suppresses them [S8].

**Signing.** None beyond ad-hoc for our app.

**Finder behaviour.**
- *Writes need DAV locking:* against a Class 1 server, macOS forces `rdonly`, because it "will not allow files to be opened with write access on servers which do not support the DAV LOCK method" [S8]. rclone's server does install an in-memory lock system (`webdav.NewMemLS()`) [S10]. Writes should therefore be allowed: UNVERIFIED in practice. A 2025 thread reports Finder uploading 0-byte images through `rclone serve webdav` [S52] (search excerpt).
- **No real streaming.** webdavfs downloads the **whole file into a local cache file** after opening it. When a read lands far beyond the part already downloaded, it tries a one-off ranged GET (`bytes=offset-end`). Otherwise it waits for the background download to reach the page it needs [S9a][S9b]. So big media works, but it costs full-file disk space and bandwidth. That breaks Must #1 ("zero bytes on disk") and Must #3 (bounded cache).
- *Ownership:* all files show "unknown" owner with rwx for everyone [S8].
- *Listing speed:* Finder sends many PROPFIND requests per folder over WebDAV [S12] (search excerpt).
- *Spotlight:* same network-volume caveat as NFS [S46].

**Stability on macOS 26 and 27.** webdavfs still ships in Apple's open-source releases (latest tag `webdavfs-403.100.1` [S9c]). I found no recent reports specific to 26 or 27: UNVERIFIED.

**Licences.** rclone is MIT [S39], and it uses Go's `x/net/webdav` [S10] (BSD-3-Clause licence: UNVERIFIED, not checked).

**Effort.** About 1–2 days *(estimate)*, but the result fails Must #1–#3, so this is not recommended.

### (c) macFUSE (kernel or FSKit backend) and FUSE-T

#### macFUSE

**How it works.** It is a FUSE runtime with two backends. The **kernel backend** is a kext with "the best performance and full feature support". The **FSKit backend** runs entirely in user space and "does not require a kernel extension or any security configuration changes in Recovery Mode" [S13]. You select FSKit with `-o backend=fskit` [S14].

**What the user installs or approves.**
- The macFUSE `.pkg` from macfuse.io or GitHub. Package-manager copies are not maintained by the macFUSE developers [S13].
- *Kernel backend on Apple silicon:* boot into Recovery, choose **Reduced Security**, allow kexts from identified developers, then approve the kext and reboot [S13]. That is too heavy for a casual personal setup.
- *FSKit backend:* the user switches on the extension under System Settings → General → Login Items & Extensions → File System Extensions [S47] (search excerpt). The toggle can be greyed out unless the pane is in "By Category" view [S6].

**Signing.** macFUSE's own developer signs the FSKit extension, so our FUSE program does not need the FSKit entitlement. That is my reading of [S13][S16]: only the macFUSE package registers an extension, and our process talks to it over XPC, so it is not a verbatim statement. Since 5.2, mounting goes through `MFMount.framework` over XPC, and even "fully sandboxed file systems" become possible. A sandboxed server needs a Mach-lookup exception for `io.macfuse.mount` [S16]. Since 5.5, the mount service verifies code signatures on its side [S19]. Whether it accepts an **ad-hoc-signed** client is UNVERIFIED. 5.5 did fix "a crash when mounting volumes using unsigned file system binaries on Intel Macs", which suggests unsigned clients are an intended case [S19].

**Finder behaviour (FSKit backend).**
- 5.1 added non-local (network-style) volumes on macOS 26, plus `volname` [S15].
- 5.2 added allocation size; sparse files are not supported [S16].
- 5.3 made reads up to 15× faster with zero-copy buffers [S17].
- 5.4 added attribute caching and better rename handling [S18].
- 5.5 made `local` volumes show and eject properly in Finder, added read-only mounts on 26.4+, and fixed xattr removal [S19].
- The backends page still says FSKit I/O "is not on par" with the kext and that FUSE notifications are "not supported, yet" [S14]. That matters for Must #6 (remote changes show up).

**Stability on macOS 26 and 27.**
- 5.5.0 (2026-10-17) was built with the macOS 27 SDK, supports "macOS 12 or later" [S19], and is a full release, not a pre-release [S21].
- It **mitigates an FSKit data-corruption issue on macOS 26 and 27** (macfuse#1188). The workaround "can cause read errors when a file's size changes remotely" [S19].
- On macOS 27, FSKit's close callback cannot return errors, so flush failures cannot reach `close(2)` [S19]. That is bad for "durable staging before acknowledging a write" (Must #5).
- In November 2025, with an older macFUSE, an rclone user found the FSKit backend "unusable": listing worked, reads and writes did not [S7]. No newer rclone + macFUSE-FSKit report found: UNVERIFIED.

**Licence.** BSD-style with an extra clause 4. Binary redistribution "bundled with commercial software" is not allowed without written permission, and that includes automated download or installation [S20]. libfuse inside it is LGPL [S20]. For personal use where the user installs macFUSE themselves, this is fine.

#### FUSE-T

**How it works.** It is a kext-less FUSE. A user-space server turns FUSE into **NFSv4, SMB3, or FSKit (macOS 26+)**, and macOS mounts the result with its own tools [S22]. Its API is compatible with macFUSE's libfuse 2 [S22]. A backend is chosen with `-o backend=nfs|smb|fskit`, with NFS as the default [S24].

**What the user installs or approves.**
- The FUSE-T `.pkg`, or `brew install macos-fuse-t/homebrew-cask/fuse-t` [S22]. It installs headers, `libfuse-t.dylib`, and servers in `/Library/Application Support/fuse-t` [S24].
- On the NFS backend, the TCC "Network Volumes" permission may be needed [S22].
- The FSKit backend needs the extension enabled; running `fuse-t.app` shows instructions [S6].
- An experimental `fuse-t.framework` allows embedding without the package [S24].

**Signing.** FUSE-T's author signs the package. Our side is a plain process linking `libfuse-t`, so ad-hoc signing should work. That is UNVERIFIED for the FSKit backend.

**Finder behaviour.**
- *Notifications* (kernel cache invalidation) work only on SMB; they are **unsupported on NFS and FSKit** [S24]. Without them, remote changes appear only when caches expire (Must #6).
- *Attribute caching* is done by the client, which ignores FUSE cache timeouts [S24].
- *mtime:* Finder preview changes the modification time, because access and modification times can't be set separately [S24]. rclone warns this can trigger a full re-upload [S1]. The `-o nomtime` option exists as a workaround [S24].
- *Volume name and icon:* the volume shows as "localhost" unless `location=` is used, and there are no volume icons [S24].
- *AppleDouble files:* 1.2.9 added `noappledouble`, which stops `._` files being created [S25].
- *Unsupported calls:* no FALLOCATE, IOCTL or BMAP [S24].

**Stability on macOS 26 and 27.**
- 1.2.9 (2026-10-06) lists "various compatibility issues with macOS 27" as fixed [S25]. 1.2.6 needs macOS 13+ [S25].
- With rclone, the FSKit backend was "working well enough to start using" in April 2026 (v1.2.1). One user on macOS 26.4 found it "a little snappier" [S6].
- The rclone macOS maintainer recommends FUSE-T over nfsmount [S3][S5].
- No macOS 27 field report found: UNVERIFIED.

**Licence.** The binary is **free for non-commercial use**. Commercial use or bundling with commercial software needs a commercial licence [S23]. The bundled libfuse fork is LGPL [S23]; GitHub labels the fork's repo GPL-2.0 [S50], which is UNVERIFIED as to which file governs.

**Effort for (c).** Writing our own FUSE file system in Swift or C on libfuse would take weeks *(estimate)*. Using rclone as the FUSE file system (option e) takes days.

### (d) Apple File Provider (`NSFileProviderReplicatedExtension`)

**How it works.** It is an app extension "in which the system replicates the contents on disk" [S27]. The system enumerates items and shows them in Finder's sidebar under the domain name [S28]. Files are *dataless* until accessed, then the system asks the extension to fetch contents [S28]. On macOS 12.3+, `NSFileProviderPartialContentFetching` lets the system request **only part of a file** [S29].

**What the user installs or approves.** Only our app. The app adds a domain [S28]. Any approval prompt on macOS 27 is UNVERIFIED.

**Signing.**
- An App Group is needed [S28]. App Groups are available to free accounts [S26].
- On macOS the App Groups entitlement is "unrestricted", unlike iOS [S30] (search excerpt; the page is behind a bot check). Group IDs should carry the team prefix [S30] (search excerpt).
- One developer signed an app and extension with a **Personal Team** and found pluginkit listing the extension with a "!" (problem) prefix; the outcome is unknown [S31] (search excerpt).
- "FileProvider Testing Mode" is not available to free accounts [S26]. It is development-only and optional [S34].
- **Whether a Personal Team or ad-hoc build loads a File Provider extension on macOS 27: UNVERIFIED.** This is the key unknown for (d).

**Finder behaviour.**
- *Sizes:* real sizes for dataless files: UNVERIFIED in the docs I read.
- *Partial fetch:* the system asks for small aligned chunks (16 KB to 128 KB were seen) [S32] (search excerpt). A reply whose size differs from the requested range causes "Invalid argument" errors [S29a] (search excerpt).
- *Opening from Finder* is reported to always trigger a full download [S33] (search excerpt). This conflicts with Must #1–#2 for media opened by double-click.
- *Space:* materialised files live on local disk until the system evicts them. That is "replicated on disk" [S27], not zero-bytes.
- *Spotlight and Quick Look:* File Provider integrates with system search and thumbnails (the `NSFileProviderThumbnailing` API exists): UNVERIFIED, not read.
- *Rename and delete:* the extension receives modify and delete callbacks [S28]. Trash semantics are UNVERIFIED.

**Stability on macOS 26 and 27.** UNVERIFIED. I found no rated reports.

**Licence.** Apple SDK only.

**Effort.** 3–6 weeks for a solid Drive backend *(estimate)*. Every remote operation, sync anchor and conflict is ours to write, and we can't reuse rclone's VFS.

### (e) Driving or embedding rclone behind our own menu-bar app

**Driving it as a subprocess (recommended form).**
- The app spawns `rclone mount …` or `rclone nfsmount …`, plus `--rc` on loopback with `--rc-user`/`--rc-pass`. rclone warns never to use `--rc-no-auth` off loopback [S37].
- The rc API offers `core/stats`, `vfs/stats` and `mount/listmounts` for the menu bar (queue, progress, cache) [S37].
- `mount/mount` over rc accepts only `mountType` `mount|cmount|mount2` [S37]. So nfsmount would have to be a CLI subprocess, not an rc call (inference from that list).
- Must #3 maps to `--vfs-cache-mode full` (sparse, range-aware cache) plus `--vfs-cache-max-size` [S1]. Must #2 maps to `--vfs-read-ahead` [S1]. Writes use VFS write-back (`--vfs-write-back`, default 5 s) [S1].
- Must #4: **rclone's shared Google client_id is being retired during 2026, and your own client_id is now required** [S40]. That fits our "own OAuth client" rule. Whether rclone itself does PKCE for Drive, or keeps tokens in the Keychain instead of `rclone.conf`, is UNVERIFIED. It probably does neither by default, so Must #10 would need a config-password or env-var bridge.
- Dropbox and SFTP backends come for free (rclone storage list in [S1]'s sidebar).

**Embedding.** `librclone` builds rclone as a C library (`c-shared`/`c-archive`) behind a JSON RPC call, `RcloneRPC`. The interface is "experimental and may change" [S38]. **On macOS, mount functions need `-tags cmount`** [S38], which pulls in cgofuse (MIT) [S42][S43]. Embedding saves one process at the cost of a Go toolchain in our build. Subprocess first.

**What the user installs or approves.** The precompiled rclone binary, not Homebrew's (it lacks mount) [S36]. For `mount`, also FUSE-T or macFUSE plus the extension toggle.

**Signing.** An ad-hoc-signed menu-bar app; no entitlements.

**Licence.** MIT [S39]. Ship the licence notice if we bundle the binary.

**Effort.** A menu-bar app that spawns, monitors and stops rclone and shows rc stats takes 3–5 days *(estimate)*.

### (f) Our own FSKit module (summary; detail belongs to `03-fskit-platform.md`)

`03-fskit-platform.md` did not exist when I wrote this, so this is a short summary.
- FSKit is Apple's user-space file-system API, delivered as an app extension and compatible with the Mac App Store [S35]. It is available since macOS 15.4 [S14].
- **It needs the FSKit Module capability, which free accounts do not get** [S26]. Not possible for us without paid ADP.
- macFUSE's notes record FSKit gaps that our own module would also hit: no per-file fsync callback, and close cannot return errors on macOS 27. They also record an FSKit data-corruption issue on 26 and 27 [S19].
- Borrowing an FSKit extension through macFUSE or FUSE-T (option c) gets most of the benefit with no entitlement on our side [S13][S6].

---

## 3. Decision table

| | (a) rclone nfsmount | (b) WebDAV | (c1) rclone + FUSE-T (FSKit) | (c2) rclone + macFUSE (FSKit) | (c3) macFUSE kext | (d) File Provider | (f) own FSKit |
|---|---|---|---|---|---|---|---|
| User installs | rclone [S36] | rclone [S11] | rclone + FUSE-T pkg [S22] | rclone + macFUSE pkg [S13] | rclone + macFUSE [S13] | our app only [S28] | our app [S35] |
| One-time approval | maybe Network Volumes (UNVERIFIED) | none | extension toggle [S6] | extension toggle [S47] | **Recovery → Reduced Security** [S13] | UNVERIFIED | extension toggle |
| Paid membership needed? | no | no | no | no | no | probably not (UNVERIFIED) [S26] | **yes** [S26] |
| Byte-range streaming | yes, with VFS full [S1] | **no**, whole-file cache [S9a] | yes [S1] | yes [S1] | yes [S1] | partial-fetch API [S29], but Finder open fully downloads [S33] | ours |
| Zero bytes on disk / bounded cache | yes [S1] | **no** [S9a] | yes [S1] | yes [S1] | yes [S1] | no, replicated [S27] | ours |
| Writes | only with VFS cache; 2024 reports broken [S1][S4] | only via DAV LOCK [S8][S10] | yes [S6] | broken in 2025 [S7]; later releases fixed much [S18][S19] | yes [S13] | yes [S28] | ours |
| Remote change push to Finder | UNVERIFIED | no | **no notifications** [S24] | not yet [S14] | yes (kext) [S18] | yes, via enumeration [S28] | ours |
| macOS 26/27 status | experimental; slow reads 2025 [S3] | UNVERIFIED | 1.2.9 fixes macOS 27 [S25]; "working well" on 26.4 [S6] | 5.5 built for 27; corruption mitigated [S19] | supported [S19] | UNVERIFIED | — |
| Licence (personal) | MIT [S39] | MIT [S39] | free non-commercial [S23] | OK; no commercial bundling [S20] | same [S20] | Apple SDK | Apple SDK |
| Licence if ever sold | fine | fine | commercial licence needed [S23] | written permission needed [S20] | same | fine | fine |
| Our effort *(estimate)* | 1–2 d | 1–2 d | **3–5 d** | 3–5 d (same code) | 3–5 d | 3–6 wk | 6+ wk + ADP |

## 4. Recommendation

**Fastest path: (e) + (c1).** Build a FlashDrive menu-bar app in Swift, ad-hoc signed with no entitlements, that runs the **official precompiled rclone** as a child process, since Homebrew's build lacks mount [S36]:

`rclone mount <remote>: <mountpoint> -o backend=fskit --vfs-cache-mode full --vfs-cache-max-size … --vfs-read-ahead … --rc --rc-addr 127.0.0.1:<port> --rc-user … --rc-pass …`

FUSE-T is installed once by the user, with the FSKit extension switched on [S6][S22].

Why this one:
- No paid membership, no kext, no Recovery-mode change [S13][S22][S26].
- Byte-range streaming, a sparse bounded cache and write-back all come from rclone's VFS [S1].
- It is what rclone's macOS maintainer runs and recommends [S3][S5][S6].
- FUSE-T has shipped macOS 27 fixes [S25].
- Google Drive requires our own OAuth client anyway [S40], which matches our rules.
- Dropbox and SFTP come for free.

Known gaps to design around:
- No FSKit/NFS notifications [S24], so remote changes appear on rclone's dir-cache expiry and polling, not instantly.
- The Finder-preview mtime quirk [S24][S1]: test `nomtime`.
- Credentials sit in `rclone.conf` unless we bridge to the Keychain (UNVERIFIED).
- FUSE-T is personal-use-only under its licence [S23].

**Fallback: (c2), the same app with macFUSE 5.5 on its FSKit backend.** It is the same rclone `mount -o backend=fskit` command line [S14]. Only the FUSE runtime the user installs changes. 5.5 is a full release built for macOS 27, with several FSKit fixes [S19][S21]. Its licence allows personal use [S20]. Before relying on it, run a read/write smoke test: the last public rclone report on this backend (2025) said reads and writes failed [S7].

**Escape hatch if no third-party FUSE runtime is acceptable:** use `rclone nfsmount` (a). It needs only rclone, but it is experimental, had a 2025 slow-read regression, and had 2024 write failures [S1][S3][S4]. Treat it as a last resort.

**Not recommended:**
- (b) WebDAV: whole-file downloads [S9a].
- (c3) the kext: needs Reduced Security [S13].
- (d) File Provider: weeks of work *(estimate)*, replicated-on-disk semantics [S27], unproven free-team signing [S31].
- (f) our own FSKit module: needs paid ADP [S26]. Revisit (f) only if we join ADP; File Provider is the only Apple-native free option worth a spike.

---

## Sources

- [S1] rclone nfsmount docs (macOS section, FUSE-T caveats, VFS cache): https://rclone.org/commands/rclone_nfsmount/
- [S2] rclone serve nfs: https://rclone.org/commands/rclone_serve_nfs/
- [S3] rclone forum, "Nfsmount on macos extremely slow" (2025-08): https://forum.rclone.org/t/nfsmount-on-macos-extremely-slow/52253
- [S4] rclone forum, "How to use NFS Mount on MacOS Sonoma?" (2024-01): https://forum.rclone.org/t/how-to-use-nfs-mount-on-macos-sonoma/44203
- [S5] rclone forum, "What is the difference between mount and nfsmount?" (2026-08): https://forum.rclone.org/t/what-is-the-difference-between-mount-and-nfsmount/54178
- [S6] rclone forum, "macOS, rclone mount with fuse-t via FSKit" (2026-03/04): https://forum.rclone.org/t/macos-rclone-mount-with-fuse-t-via-fskit/53608
- [S7] rclone forum, "macFUSE FSKit backend" (2025-11): https://forum.rclone.org/t/macfuse-fskit-backend/53037
- [S8] mount_webdav(8) man page: https://keith.github.io/xcode-man-pages/mount_webdav.8.html
- [S9a] Apple webdavfs, kext read path (`webdav_rdwr`, `webdav_read_bytes`): https://github.com/apple-oss-distributions/webdavfs/blob/main/webdav_fs.kextproj/webdav_fs.kmodproj/webdav_vnops.c
- [S9b] Apple webdavfs, `network_open` resume Range / `network_read` ranged GET: https://github.com/apple-oss-distributions/webdavfs/blob/main/mount.tproj/webdav_network.c
- [S9c] Apple webdavfs tags: https://github.com/apple-oss-distributions/webdavfs/tags
- [S10] rclone serve webdav source (`LockSystem: webdav.NewMemLS()`): https://github.com/rclone/rclone/blob/master/cmd/serve/webdav/webdav.go
- [S11] rclone serve webdav docs: https://rclone.org/commands/rclone_serve_webdav/
- [S12] QNAP FAQ on Finder WebDAV PROPFIND slowness (search excerpt): https://www.qnap.com/it-it/how-to/faq/con_show.php?cid=3284
- [S13] macFUSE wiki, Getting Started: https://github.com/macfuse/macfuse/wiki/Getting-Started
- [S14] macFUSE wiki, FUSE Backends: https://github.com/macfuse/macfuse/wiki/FUSE-Backends
- [S15] macFUSE 5.1.0 notes: https://macfuse.github.io/2025/10/30/macfuse-5.1.0.html
- [S16] macFUSE 5.2.0 notes: https://macfuse.github.io/2026/04/09/macfuse-5.2.0.html
- [S17] macFUSE 5.3.0 notes: https://macfuse.github.io/2026/06/08/macfuse-5.3.0.html
- [S18] macFUSE 5.4.0 notes: https://macfuse.github.io/2026/09/07/macfuse-5.4.0.html
- [S19] macFUSE 5.5.0 notes: https://macfuse.github.io/2026/10/17/macfuse-5.5.0.html
- [S20] macFUSE licence: https://github.com/macfuse/macfuse/blob/master/LICENSE.txt
- [S21] macFUSE releases (5.5.0, prerelease=false, 2026-10-17): https://github.com/macfuse/macfuse/releases
- [S22] FUSE-T README: https://github.com/macos-fuse-t/fuse-t
- [S23] FUSE-T licence: https://github.com/macos-fuse-t/fuse-t/blob/main/License.txt
- [S24] FUSE-T wiki (options, unsupported features, caveats, FAQ): https://github.com/macos-fuse-t/fuse-t/wiki
- [S25] FUSE-T releases (1.2.9 on 2026-10-06, macOS 27 fixes, `noappledouble`): https://github.com/macos-fuse-t/fuse-t/releases
- [S26] Apple, Supported capabilities (macOS): https://developer.apple.com/help/account/reference/supported-capabilities-macos
- [S27] Apple, NSFileProviderReplicatedExtension: https://developer.apple.com/documentation/fileprovider/nsfileproviderreplicatedextension
- [S28] Apple sample, Synchronizing files using file provider extensions: https://developer.apple.com/documentation/fileprovider/synchronizing-files-using-file-provider-extensions
- [S29] Apple, NSFileProviderPartialContentFetching: https://developer.apple.com/documentation/fileprovider/nsfileproviderpartialcontentfetching
- [S29a] Apple forums, "Error when materializing files" (search excerpt): https://developer.apple.com/forums/thread/802063
- [S30] Apple forums, "App Groups: macOS vs iOS: Working Towards Harmony" (search excerpt; page blocked automated reading): https://developer.apple.com/forums/thread/721701
- [S31] Apple forums thread 675686, File Provider with Personal Team (search excerpt): https://developer.apple.com/forums/thread/675686
- [S32] Apple forums, "NSFileProviderPartialContentFetching and high-latency API calls" (search excerpt): https://developer.apple.com/forums/thread/812794
- [S33] Apple forums thread 732730, Finder open downloads dataless files fully (search excerpt): https://developer.apple.com/forums/thread/732730
- [S34] Apple, FileProvider testing-mode entitlement: https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.fileprovider.testing-mode
- [S35] Apple, FSKit: https://developer.apple.com/documentation/fskit
- [S36] rclone install docs (Homebrew build lacks mount; quarantine note): https://rclone.org/install/
- [S37] rclone remote control (rc) docs: https://rclone.org/rc/
- [S38] librclone README: https://github.com/rclone/rclone/blob/master/librclone/README.md
- [S39] rclone licence (MIT): https://github.com/rclone/rclone/blob/master/COPYING
- [S40] rclone Google Drive docs, "Making your own client_id" (shared ID retired during 2026): https://rclone.org/drive/
- [S41] go-nfs (Apache-2.0): https://github.com/willscott/go-nfs
- [S42] cgofuse (MIT): https://github.com/winfsp/cgofuse
- [S43] rclone go.mod (go-nfs, cgofuse dependencies): https://github.com/rclone/rclone/blob/master/go.mod
- [S44] Eclectic Light, Gatekeeper and notarization in Sequoia (search excerpt): https://eclecticlight.co/2024/08/10/gatekeeper-and-notarization-in-sequoia/
- [S45] Eclectic Light, code-signing requirements on Apple silicon (search excerpt): https://eclecticlight.co/2021/02/18/code-signing-requirements-for-scripts-and-apps-in-big-sur/
- [S46] Jamf community, Spotlight and network volumes (anecdotal, search excerpt): https://community.jamf.com/t5/jamf-pro/outlook-email-indexing/m-p/87210/highlight/true
- [S47] Apple forums thread 776322, enabling FSKit modules in Login Items & Extensions (search excerpt): https://developer.apple.com/forums/thread/776322
- [S48] rclone releases (v1.76.0, 2026-11-06): https://github.com/rclone/rclone/releases
- [S49] RFC 1813, NFS v3 (READ offset/count, GETATTR, RENAME, REMOVE): https://datatracker.ietf.org/doc/html/rfc1813
- [S50] FUSE-T libfuse fork (GitHub licence label GPL-2.0): https://github.com/macos-fuse-t/libfuse
- [S51] rclone forum, "Slow to browse files on MacOS Finder" (thumbnails read files; search excerpt): https://forum.rclone.org/t/slow-to-browse-files-on-macos-finder/18162
- [S52] rclone forum, "Rclone serve webdav always upload 0 bytes image" (search excerpt): https://forum.rclone.org/t/rclone-serve-webdav-always-upload-0-bytes-image/52646
