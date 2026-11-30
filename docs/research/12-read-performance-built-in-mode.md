# 12 — Why reads are slow on the built-in mode (route a) with a real cloud drive, and what the sources say fixes it

Researched 2026-11-28. **The measured result, and what shipped, is in section 6, "Measured outcome".** On
2026-11-29 the owner confirmed on their real Google Drive that, with what shipped, previews and playback of PDF and
video files work (section 6, first paragraph). Sections 1 to 5 are the research as it was written before the measurement: documents only. Nothing was mounted, no app was started, no cloud account was
used, and no Swift or script was changed. The owner's mount and app were not touched. Local evidence comes from three
places:

- the help text of the verified rclone v1.76.0 binary in `.tools/rclone/rclone-v1.76.0-osx-arm64/` (help commands
  only);
- `man mount_nfs` and read-only `sysctl` values on this Mac (macOS 27.0);
- rclone's source code at the `v1.76.0` git tag, read on GitHub.

The problem being explained:

- The owner now uses their real Google Drive on route a (`rclone nfsmount`). Before the fix, Finder showed the
  spinning wheel, and Quick Look never showed a PDF or an MP4 (fixed: section 6, first paragraph).
- The manager measured 11 to 33 s for one 256 KB read at a new position in a 300 to 500 MB video, and 11 s to read a
  193 KB PDF. The local cache stayed at 4 KB the whole time.
- The flags in use were `--vfs-cache-mode writes --vfs-cache-max-size 2G --vfs-cache-min-free-space 5G
  --vfs-cache-max-age 15m --vfs-cache-poll-interval 30s --buffer-size 16M --vfs-write-back 30s --dir-cache-time 5m
  --poll-interval 1m`, with the default NFS mount options plus `nobrowse`.
- `writes` was chosen for R4 in research 09, which measured only a local stand-in remote with no latency.

Every claim carries a label:
- **VERIFIED LOCALLY**: read on this Mac, from the binary's own help, `man mount_nfs` or `sysctl`. Nothing was run
  against a mount.
- **DOCUMENTED**: rclone's, Google's or Apple's own pages, or source code at a named tag.
- **REPORTED**: forum posts, issue reports, blog posts.
- **INFERENCE**: our own reasoning. Every INFERENCE here is a candidate for the parallel measurement on the delayed
  stand-in remote, not a result.

The forum and issue quotes were gathered through a page-fetching tool that summarizes, so they are near-verbatim.
Re-check a quote at its URL before you repeat it anywhere else.

## 1. Summary in plain words

- **In `writes` mode, every NFS read call becomes a brand-new download from Google, usually two.**
  - macOS reads an NFS file in 32 KiB pieces by default, one network call (RPC) per piece. So 256 KB is about 8 calls.
  - rclone's NFS server opens the file, reads that piece and closes it again for every call.
  - In `writes` (and `off`, `minimal`) mode a read-only open is a fresh read handle with no memory of the last one.
    Its first read starts a download at offset 0. If the piece is elsewhere in the file, it drops that download and
    starts a second one at the right place.
  - rclone's maintainer measured about 0.5 s (0.36 to 1.07 s) for each such Drive request.
  - 8 calls × 2 requests × about 0.5 to 1 s is roughly 8 to 16 s, the same scale as the 11 s measured. A public report
    of nfsmount on Drive reading at about 25 kB/s, which is 32 KiB per 1.3 s, fits the same picture.
  - (INFERENCE built on DOCUMENTED source and REPORTED timings; §2.1, §2.3, §2.4.)
- **`--vfs-handle-caching`, the v1.74 fix for slow `serve nfs`, does nothing in `writes` mode for files opened
  read-only.**
  - In the v1.76.0 source, the "grace period" that keeps downloads alive between NFS calls lives in the VFS cache item.
  - A read-only open in `writes` mode never creates a cache item.
  - (DOCUMENTED source; §2.1.)
- **rclone's own documentation recommends `full` for `serve nfs`** ("`full` is recommended"). It is the only mode in
  which consecutive NFS calls share one download, one read-ahead and one on-disk copy of what was already fetched
  (DOCUMENTED; §2.2).
- **Finder and Quick Look make it worse.** Icon previews read many files at once. An MP4 preview usually needs the
  `moov` index, which ffmpeg says is "usually written at the end of the file", as well as the start and a frame. The
  default NFS mount is a hard mount, so every waiting call blocks Finder until rclone answers.
  - Drive's pacer allows 100 quick calls, then 10 per second. On errors it backs off for 1, 2, 4, 8, then 16 s. That
    alone could stretch a burst of previews to the 33 s seen.
  - (DOCUMENTED pacer source and man page; INFERENCE for the link; §2.3, §2.5, §2.6.)
- **The fix the sources point to is `full` mode, and its price is disk.** Research 09 measured that price on this
  route: about 131 MiB per jump with a 64 MiB read-ahead, 593 MiB for the first tenth of a 5 GiB file, and a full play
  of a 5 GiB file reaching 5.00 GiB because the 2 GiB limit is soft. So full mode does not meet R4's "playing uses no
  disk". A smaller read-ahead and a shorter age reduce the cost but do not remove it (§2.7).
- **Two NFS client options could help `writes` mode without disk:**
  - a larger read size, `-o rsize=`, which means fewer calls and so fewer downloads;
  - a different read-ahead count, `-o readahead=`.
  - rclone passes every `-o` straight to `mount`, and only sets `port`, `mountport` and `tcp` itself.
  - Nobody reports having tried these with rclone (VERIFIED LOCALLY / DOCUMENTED; §2.5).
- **Ranked candidates are in §3. They are things to measure, not conclusions.**

## 2. Findings, with sources

### 2.1 How rclone v1.76.0 serves reads in each cache mode

**The flags, as this binary's help describes them** (VERIFIED LOCALLY; `rclone nfsmount --help`, Options section,
unless another command is named):

| Flag | Help line (quoted) | Applies in |
|---|---|---|
| `--vfs-cache-mode` | `--vfs-cache-mode CacheMode               Cache mode off\|minimal\|writes\|full (default off)` | all |
| `--vfs-read-wait` | `--vfs-read-wait Duration                 Time to wait for in-sequence read before seeking (default 20ms)` | handles without a cache file: `off`, `minimal`, and read-only opens in `writes` (prose below) |
| `--vfs-read-chunk-size` | `--vfs-read-chunk-size SizeSuffix         Read the source objects in chunks (default 128Mi)` | every remote read: read handles and the full-mode downloaders (source below) |
| `--vfs-read-chunk-size-limit` | `--vfs-read-chunk-size-limit SizeSuffix   If greater than --vfs-read-chunk-size, double the chunk size after each chunk read, until the limit is reached ('off' is unlimited) (default off)` | as above |
| `--vfs-read-chunk-streams` | `--vfs-read-chunk-streams int             The number of parallel streams to read at once` | as above |
| `--buffer-size` | `rclone help flags`: `--buffer-size SizeSuffix   In memory buffer size when reading files for each --transfer (default 16Mi)` | every open file. In full mode it is also the in-memory part of the read window |
| `--vfs-read-ahead` | `--vfs-read-ahead SizeSuffix              Extra read ahead over --buffer-size when using cache-mode full` | `full` only |
| `--vfs-handle-caching` | `--vfs-handle-caching Duration            Time to keep file handle and downloaders alive after last close (default 5s)` | cache items only (`full`; and `writes`/`minimal` for files opened for writing) (source below) |

**What the help prose says** (VERIFIED LOCALLY, same help text; also DOCUMENTED at
https://rclone.org/commands/rclone_mount/#vfs-file-caching and https://rclone.org/commands/rclone_mount/#vfs-performance):

- **off**: "the cache will read directly from the remote and write directly to the remote without caching anything on
  disk."
- **writes**: "files opened for read only are still read directly from the remote, write only and read/write files
  are buffered to disk first."
- **full**: "all reads and writes are buffered to and from disk. When data is read from the remote this is buffered to
  disk as well … When reading a file rclone will read `--buffer-size` plus `--vfs-read-ahead` bytes ahead. The
  `--buffer-size` is buffered in memory whereas the `--vfs-read-ahead` is buffered on disk."
- **Out-of-order reads**: "Sometimes rclone is delivered reads or writes out of order. Rather than seeking rclone will
  wait a short time for the in sequence read or write to come in. These flags only come into effect when not using an
  on disk cache file."
- **Chunks**: "Rclone will start reading a chunk of size `--vfs-read-chunk-size`, and then double the size for each
  read." With `--vfs-read-chunk-streams` > 0, "Rclone reads `--vfs-read-chunk-streams` chunks of size
  `--vfs-read-chunk-size` concurrently … This improves performance massively on high latency links". The suggested
  start for S3 is "`--vfs-read-chunk-streams 16` and `--vfs-read-chunk-size 4M`". The flag was added in v1.68.0
  (https://rclone.org/changelog/).
- **Buffer**: "Each open file will try to keep the specified amount of data in memory at all times. The buffered data
  is bound to one open file and won't be shared."

**What a read-only handle does, from the v1.76.0 source** (DOCUMENTED; all files at
`https://github.com/rclone/rclone/blob/v1.76.0/<path>`):

1. **The NFS server opens and closes the file for every READ call.**
   - rclone serves NFS with the go-nfs library, `github.com/willscott/go-nfs v0.0.4` in `go.mod`. Its READ handler
     calls `fs.Open(...)`, `defer fh.Close()`, then `fh.ReadAt(resp.Data, offset)`. That is one open, one read and one
     close per call.
   - https://github.com/willscott/go-nfs/blob/v0.0.4/nfs_onread.go
2. **In `off`, `minimal` and `writes`, a read-only open with no cache entry gets a new `ReadFileHandle`**
   (`vfs/file.go`, `Open` → `openRead`). It opens `openRW` only when `CacheMode >= minimal` and the file is already in
   the cache, or when the open asks for write.
3. **The handle's first read opens a download at offset 0.**
   - `openPending()` builds a chunked reader and calls `.Open()`, which `openRange()`s at its starting offset, 0
     (`vfs/read.go`, `fs/chunkedreader/sequential.go`).
   - It then wraps that in an async buffer of `--buffer-size` (`fs/accounting/accounting.go`, `WithBuffer`), which
     starts reading ahead in the background.
   - For Drive, the open is one HTTP request, sent through the Drive pacer (§2.3).
4. **A read at any other offset is a seek, and the seek almost always starts a second download.**
   - `readAt` first waits up to `--vfs-read-wait` only if the gap is forward and under 8 × the request size.
   - `seek()` then tries `SkipBytes` within data already buffered. On a handle that was just opened, nothing is
     buffered yet, so this fails.
   - Then `StopBuffering()` and `RangeSeek`. The next read calls `openRange()` at the new offset, which is a new HTTP
     request (`vfs/read.go` `seek`, `fs/asyncreader/asyncreader.go` `SkipBytes`, `fs/chunkedreader/sequential.go`
     `RangeSeek`).
   - A backward seek succeeds without a new request only if it stays inside the current buffer.
5. **Reads on one handle are serialized** (`ReadAt` holds `fh.mu` for the whole read, `vfs/read.go`).
6. **`--vfs-handle-caching` lives in the cache item.**
   - `vfs/vfscache/item.go`: when the last open closes, "check for grace period (only for non-dirty files …)"
     arms `closeAfterGrace`.
   - It is not referenced in `vfs/read.go` or `vfs/file.go`. A plain read handle has no such grace period.
   - The v1.74.0 changelog entry "Fix slow `nfs serve` by adding `--vfs-handle-caching`" (https://rclone.org/changelog/,
     REPORTED by the changelog) therefore helps full mode, not read-only opens in `writes` mode.
7. **In full mode, reads go through the cache item's downloaders** (`vfs/vfscache/downloaders/downloaders.go`).
   - A downloader opens a chunked reader seeked straight to the needed offset: one request, not two.
   - It is reused for any read within `--buffer-size` (minimum 1 MiB) of where it is (`minWindow`).
   - It keeps fetching `--buffer-size` plus `--vfs-read-ahead` ahead and stays alive for 5 s when idle
     (`maxDownloaderIdleTime`).
   - Data already fetched is read from the sparse cache file on disk.

**What that means for one 256 KB read at a new position in `writes` mode** (INFERENCE from the steps above, with
§2.5's 32 KiB default):

- About 8 READ calls, each a new handle.
- Each handle sends a request at offset 0, then aborts it and sends one at the target offset: about 16 Drive requests.
- The read-ahead RPCs that the macOS client sends after the first calls (§2.5) add more of the same.
- Nothing is kept between calls, so the next read of the same bytes, for example Quick Look asking again, pays again.

Research 09 could not see any of this: on a `local` remote an open costs microseconds (09 G2).

### 2.2 What rclone recommends as the cache mode for `serve nfs` and `nfsmount`

- **`serve nfs`.** "Modifying files through the NFS protocol requires VFS caching. Usually you will need to specify
  `--vfs-cache-mode` in order to be able to write to the mountpoint (`full` is recommended). If you don't specify VFS
  cache mode, the mount will be read-only."
  - VERIFIED LOCALLY in `rclone serve nfs --help`.
  - DOCUMENTED at https://rclone.org/commands/rclone_serve_nfs/
  - Its network example uses `--vfs-cache-mode=full`.
- **`nfsmount`.** "When using NFS mount on macOS, if you don't specify |--vfs-cache-mode| the mount point will be
  read-only."
  - The general text adds that "many applications won't work with their files on an rclone mount without
    `--vfs-cache-mode writes` or `--vfs-cache-mode full`".
  - VERIFIED LOCALLY in `rclone nfsmount --help`; https://rclone.org/commands/rclone_nfsmount/#limitations
- **Why, as far as the sources say.**
  - The docs give the reason as compatibility, meaning writes.
  - They never give a read-performance reason, and they do not mention the open-per-call pattern.
  - The read-performance reason for `full` is our INFERENCE from §2.1: it is the only mode whose state outlives one
    NFS call.
- **Handle cache flags.**
  - `--nfs-cache-type` (help: `Type of NFS handle cache to use (default memory)`) and `--nfs-cache-handle-limit`
    (help: `max file handles cached simultaneously (min 5) (default 1000000)`) cache NFS file handles, which map paths
    to handles.
  - They do not cache open files or downloads.
  - The help warns the limit "should not be set too low or you may experience errors when trying to access files".
  - Neither is a read-speed lever (DOCUMENTED, same pages; INFERENCE that they don't affect reads).

### 2.3 Google Drive: delay before the first byte, limits, the pacer

- **Delay before the first byte.**
  - rclone's maintainer, on a Drive mount: "a seek needs to open a new connection to drive so is by its nature quite
    slow … it is still a full HTTP roundtrip and drive doesn't seem to be very snappy at those!"
  - Measured on 25 random 16 KB reads of a 1 GB file:
    - about **480 ms** per seek with the cache off (362 ms to 1.07 s);
    - about **1.18 s** in full mode while not yet cached, with outliers of 7.86 s and 5.45 s;
    - about **0.6 ms** once cached.
  - REPORTED, 2021, v1.55.1, Drive with crypt:
    https://forum.rclone.org/t/optimizing-mount-for-custom-application-reducing-read-times/24037
  - Google publishes no latency figure (not found, §5).
- **Range requests are supported.** "Partial download involves downloading only a specified portion of a file", for
  example `Range: bytes=500-999` (DOCUMENTED: https://developers.google.com/workspace/drive/api/guides/manage-downloads).
- **Downloads go through the pacer.**
  - In `backend/drive/drive.go` (v1.76.0), `httpResponse` sends every download with `o.fs.pacer.Call(...)`, the same
    pacer as API calls.
  - The pacer is `pacer.NewGoogleDrive(MinSleep(--drive-pacer-min-sleep), Burst(--drive-pacer-burst))`.
  - In `lib/pacer/pacers.go`, `GoogleDrive.Calculate` paces normal calls with a token bucket of that rate and burst.
  - After an error it sleeps "2 ^ n + random_number_milliseconds seconds", that is 1, 2, 4, 8, 16, 16 s, or for as
    long as the server's `Retry-After` says.
  - DOCUMENTED source.
- **Pacer defaults.** VERIFIED LOCALLY, `rclone help backend drive`:
  - `--drive-pacer-min-sleep`: "Minimum time to sleep between API calls." Default 100ms.
  - `--drive-pacer-burst`: "Number of API calls to allow without sleeping." Default 100.
  - So, after 100 quick requests, rclone sends at most 10 per second to Drive.
- **Rate limits.**
  - rclone: "Drive has quite a lot of rate limiting. This causes rclone to be limited to transferring about 2 files
    per second only." Also: "The default Google quota is 10 transactions per second". DOCUMENTED:
    https://rclone.org/drive/#limitations and https://rclone.org/drive/#making-your-own-client-id
  - Google's current page gives per-minute quota units per project and per user, and a 1 TiB daily egress limit that
    "The Drive API doesn't enforce … yet". DOCUMENTED: https://developers.google.com/workspace/drive/api/guides/limits
  - Errors 403 `userRateLimitExceeded` and 429 `rateLimitExceeded` ask for exponential backoff. DOCUMENTED:
    https://developers.google.com/workspace/drive/api/guides/handle-errors
  - rclone's help adds an undocumented 10 TiB/day download cap (`--drive-stop-on-download-limit`, VERIFIED LOCALLY).
  - None of these daily caps matter at preview sizes.
- **Client ID.**
  - "The shared client_id is being retired and will stop working during 2026, so creating your own is now strongly
    recommended." VERIFIED LOCALLY in the `--drive-client-id` help; https://rclone.org/drive/#making-your-own-client-id
  - FlashDrive already uses the owner's own client (architecture §4.4). INFERENCE: the 10 TPS quota is per client, so
    an own client is not shared with other users. It still caps a burst of hundreds of range requests.
- **Drive flags that matter for many small range requests.**
  - `--drive-pacer-min-sleep` and `--drive-pacer-burst`: they set how fast the burst drains.
  - `--tpslimit` and `--tpslimit-burst`, global. Help: `Limit HTTP transactions per second to this` and `Max burst of
    transactions for --tpslimit (default 1)`; the docs say it "can be very useful for `rclone mount`"
    (https://rclone.org/docs/#tpslimit-float). These only slow things down further. They exist to avoid 403s, not to
    gain speed.
  - `--drive-chunk-size` is upload only: "Upload chunk size." VERIFIED LOCALLY. It has no effect on reads.
  - `--drive-v2-download-min-size` ("If Object's are greater, use drive v2 API to download.") is the only other
    download flag. Nothing says it changes latency.
  - **INFERENCE:** no Drive flag makes one request faster. The lever is making fewer requests.
- **Directory flags.**
  - The flags quoted for the owner's mount say `--dir-cache-time 5m --poll-interval 1m`.
  - The builder emits `1000h` and `30s` for Drive remotes (`MountCommandBuilder.swift`, golden
    `c1-drive.golden.txt`). The route-a golden `a.golden.txt` is for a non-Drive remote.
  - If the owner's argv really has 5m and 1m, the remote may not be recognised as Drive. Then listings expire every
    5 minutes and cost API calls from the same pacer.
  - INFERENCE; check the running argv.

### 2.4 Public reports of slow reads, Finder hangs and preview failures

All REPORTED. Forum participants are named by role only.

| Report | What was seen | What fixed it |
|---|---|---|
| https://forum.rclone.org/t/nfsmount-on-macos-extremely-slow/52253 (Aug 2025, v1.70.3, macOS 15.6, Drive + crypt) | nfsmount read "~25kB/s" against about 50 MB/s for `rclone copy`; a forum regular reproduced 28 kB/s against 31 MB/s with `rclone mount` and called it "definitely a bug in `nfsmount`" | nothing; the advice was to use `rclone mount` with FUSE-T instead. No maintainer reply |
| https://forum.rclone.org/t/rclone-v1-70-1-nfsmount-is-extremely-slow/51657 (Jun 2025, macOS 15.5, SFTP) | "reduced from 42.75MB/s to 334.20kB/s" after v1.69.3 → v1.70.1, even in `full` mode with `--vfs-fast-fingerprint` | no diagnosis or fix in the thread |
| https://github.com/rclone/rclone/issues/8814 (Sep 2025, open) | nfsmount cache "equally slow as without any clever mount/caching"; about 5 h against about 20 min on FUSE-T | maintainer: "something to do with the access patterns of the NFS server"; asked for `-vv` logs. Open |
| https://rclone.org/changelog/ v1.74.0 (2026-05-01) | "Fix slow `nfs serve` by adding `--vfs-handle-caching`", and a fix for the EOF flag in READ replies | DOCUMENTED change. Whether it fixes the reports above is not stated. Per §2.1 it covers cache items only |
| https://forum.rclone.org/t/slow-to-browse-files-on-macos-finder/18162 (2020) | Finder slow on a mount; Finder "often tries to make nice thumbnails and, for that, it needs to read the files" | suggestions only: list view, `--no-modtime`, pre-warming the directory cache. Unresolved |
| https://forum.rclone.org/t/mount-on-macos-unbearably-slow/38417 (2023, macFUSE) | "The finder slows to a crawl and then times out" on a flat folder of about 100k files | the flat layout was blamed, plus thumbnails; use Terminal. Unresolved |
| https://forum.rclone.org/t/good-config-for-video-seeking/12705 (2019, Drive) | QuickTime: "Any time I try seeking outside of the first chunk, the video refuses to load"; VLC copes | "the most you can reasonably expect while streaming from cloud is 1-2 seconds delay when you seek"; "Making thumbnails and such is going to bring things to a crawl". QuickTime never fixed |
| https://forum.rclone.org/t/macos-rclone-mount-new-fuse-t-released-old-issues-fixed/39502 (2023 onward) | with `--vfs-cache-mode off`, "VLC just can't read the file"; under rclone 1.68.0 nfsmount, Finder showed "Stale NFS file handle" | FUSE-T 1.0.22 note: tune with `-o rwsize=262144` |
| https://github.com/rclone/rclone/issues/7973 (2024) | Office can't save over nfsmount | maintainer suggested documenting `-o locallocks`; workaround FUSE-T + `rclone mount`. Open |
| https://forum.rclone.org/t/what-is-the-difference-between-mount-and-nfsmount/54178 (Aug 2026) | "`rclone nfsmount` and `rclone nfs` are experimental" | no flag guidance |

**What these reports add.**
- The 25 kB/s figure is the clearest match.
  - 32 KiB per NFS call at roughly 1.3 s per call gives about 25 kB/s. That is about two Drive request delays per call,
    which is exactly the open-per-call pattern of §2.1. INFERENCE.
  - The reporter's cache mode is not given in our summary of the thread.
- **No report found an NFS-client option or an rclone flag that fixed nfsmount reads on a cloud remote.**
- The repeated advice was a different mount route, or `full` mode.

### 2.5 The macOS NFS client: read size, read-ahead, concurrency

From `man mount_nfs` on this Mac (VERIFIED LOCALLY):

| Option | Man page text (quoted) | Default |
|---|---|---|
| `rsize=` | "Set the read data size to the specified value. The default is 8192 for UDP mounts and 32768 for TCP mounts. It should normally be a power of 2 greater than or equal to 1024." | **32768 on TCP**, which rclone uses |
| `rwsize=` | "Set both the read data size and write data size to the specified value." | — |
| `readahead=` | "Set the maximum read-ahead count to the specified value. The default is 16. This may be in the range of 0 - 128, and determines how many Read RPCs will be read ahead when a large file is being read sequentially. Trying larger values for this is suggested for mounts with a large bandwidth * delay product." | **16** |
| `dsize=` | directory read size, "The default is 8192 for UDP mounts and 32768 for TCP mounts" | 32768 |
| hard mount (default), `intr`, `soft` | "If the server becomes unresponsive … any new or outstanding file operations on that file system will hang uninterruptibly until the server comes back (or that NFS file system is forcibly unmounted)". `soft`: "file system calls will fail after retrans round trip timeout intervals" | hard |
| `timeo=`, `retrans=`, `deadtimeout=` | retransmit timeout "default is 1 second"; retrans "default value is 10"; `deadtimeout` marks an unresponsive mount dead after the given seconds | — |
| `actimeo=` / `acregmin=` … | attribute cache timeouts | — |
| `rdirplus` | "Default value is rdirplus" | on |

- **Concurrency.** The man page gives no per-mount option for how many READ calls may be in flight.
  - The kernel's async I/O threads are global sysctls: `vfs.generic.nfs.client.nfsiod_thread_max: 16` and
    `vfs.generic.nfs.client.nfsiod_thread_count: 1` (current value). VERIFIED LOCALLY, read-only `sysctl`.
  - That these threads carry the read-ahead RPCs is INFERENCE.
- **What the server offers.**
  - go-nfs v0.0.4 advertises `Rtmax` and `Rtpref` of `1 << 30` in FSINFO, and caps one READ at `MaxRead = 1 << 24`
    (16 MiB).
  - DOCUMENTED source: https://github.com/willscott/go-nfs/blob/v0.0.4/nfs_onfsinfo.go and `nfs_onread.go`.
  - So the server does not force the 32 KiB size. The client default does. That macOS would use the server's
    preferred size without `rsize=` is unknown. The 32 KiB figure assumes the default.
- **What `rclone nfsmount` sets and passes.**
  - On macOS, v1.76.0 runs `mount -o port=<p> -o mountport=<p> -o tcp`, then one `-o <value>` for each `--option`,
    then the `--fuse-flag` values, then `localhost:/ <mountpoint>`. It unmounts with `diskutil umount force`.
  - DOCUMENTED source: https://github.com/rclone/rclone/blob/v1.76.0/cmd/nfsmount/nfsmount.go
  - It sets no `rsize`, `readahead`, `vers`, `locallocks`, `soft` or `intr`.
  - FlashDrive already passes `-o nobrowse` this way (architecture §4.6), so `-o rsize=…` and `-o readahead=…` would
    reach `mount` the same way.
  - Help line: `-o, --option stringArray                     Option for libfuse/WinFsp (repeat if required)`
    (VERIFIED LOCALLY).
- **INFERENCE on what each option would do in `writes` mode:**
  - **A larger `rsize`**, for example 1 MiB, would make one 256 KB read a single call: about 2 Drive requests instead
    of about 16.
    - Sequential playback would still pay about 2 request delays per `rsize` bytes. With 1 MiB per about 1 s, that is
      on the order of 1 MB/s.
    - That speed holds only if calls are not in flight together. Read-ahead RPCs in flight together would multiply it.
  - **`readahead=0`** would stop speculative calls from competing with the one the app is waiting for, at the cost of
    sequential speed.
  - **`soft` or `intr`** would let a stuck call fail instead of hanging Finder. But `soft` risks I/O errors in apps,
    and it changes failure behaviour, not speed.
  - The man page itself says rsize and wsize "should only be used as a last ditch effort at improving performance
    when mounting servers that do not support TCP mounts". That warning was written for old servers. Whether macOS 27
    accepts sizes above 32 KiB over TCP is not documented here and must be measured.

### 2.6 How Finder and Quick Look read files on a network volume

- **Thumbnails are made by a daemon that reads the file.** "the Finder requests it from the
  `QuickLookThumbnailingDaemon`", which "uses the file data together with the appropriate code to create a
  Thumbnail". The Finder caches thumbnails "in memory for up to two days". REPORTED (macOS explainer blog, 2026-05-16):
  https://eclecticlight.co/2026/05/16/explainer-quicklook/
- **On network shares it can read a lot.** A developer on Apple's forums reported that Quick Look thumbnailing on a
  network share "triggers the full file download". Apple DTS answered with two options: a Thumbnail Extension for your
  own file types, or "the file provider architecture" so that "the actual download process is controlled by your
  provider (not the Finder)". They offered no switch to turn previews off. REPORTED:
  https://developer.apple.com/forums/thread/757741 (Jun 2024)
- **Icon previews are a per-folder view option** (View → Show View Options: "an icon preview", "a preview column").
  Apple's page says nothing specific about network volumes. DOCUMENTED:
  https://support.apple.com/en-gb/guide/mac-help/mchldaafb302/12.0/mac/12.0
- **Research 09 G7 saw this route's preview reads arrive read-only** (`qlmanage -t`, `sips`, local remote). So in
  `writes` mode, every preview read takes the slow open-per-call path of §2.1 (VERIFIED in 09, local remote).
- **Why an MP4 preview reads both ends of the file.**
  - Apple's QuickTime format: "Generally speaking, atoms can be present in any order. Do not conclude that a
    particular atom is not present until you have parsed all the atoms in the file". It also recommends that the movie
    resource precede the sample data so "it is possible to play a movie over a network while the movie file is in the
    process of downloading". DOCUMENTED:
    https://developer.apple.com/documentation/quicktime-file-format/quicktime_movie_files
  - ffmpeg: "Normally, a MOV/MP4 file has all the metadata about all packets stored in one location … This data is
    usually written at the end of the file". `faststart` moves "the index (moov atom) to the beginning of the file",
    and it is off by default. DOCUMENTED: https://ffmpeg.org/ffmpeg-formats.html
  - **INFERENCE:** a preview of a typical MP4 reads:
    1. the first atoms at offset 0;
    2. the `moov` index near the end;
    3. sample data for the frame it shows.
  - Each of those is a new position. In `writes` mode each position costs about 2 Drive requests per 32 KiB call, and
    nothing is reused when Quick Look comes back.
  - In `full` mode, each position costs one request plus the read window, and repeats come from disk.
- **Why Finder spins.** INFERENCE from §2.3 and §2.5:
  - A folder in icon or gallery view asks for many previews at once.
  - Each preview is several hard-mounted NFS calls. Each call is about 1 to 2 s of Drive requests, all drawn from one
    pacer that allows 100 quick requests, then 10 per second.
  - Any 403 or 429 adds 1 to 16 s of backoff to every request in flight.
  - Finder threads block in those calls until they return.

### 2.7 The disk cost of full mode on this route, and how to bound it

**Measured in research 09** (local remote, route a; numbers from `docs/research/09-cache-footprint.md`):

| Case | Disk used | Given back |
|---|---|---|
| First 10 % (512 MiB) of a 5 GiB file, 64 MiB read-ahead (B) | 593 MiB | by the age rule, about 2 min after the last read (test age 2 min) |
| 50 MiB at the start + 50 MiB at 60 % (C) | 262 MiB, about 131 MiB per position (50 MiB read + about 81 MiB read-ahead) | age rule |
| 20 scrub jumps, 8 MiB read at each (G2F) | 1.36–1.62 GiB | age rule |
| Full play of 5 GiB with a 2 GiB limit (A) | **5.00 GiB**; the limit did not hold while the file was being read | 19 s after reading stopped (size rule) |
| Same with `--vfs-handle-caching 0 --vfs-cache-poll-interval 10s` (E2, E2b) | 2.11–2.12 GiB | size rule, then age |
| Old defaults 10G / 720h (D) | 5.00 GiB, still there after rclone quit | never, within the test |

**How rclone documents the bounds** (VERIFIED LOCALLY in `rclone nfsmount --help`; DOCUMENTED at
https://rclone.org/commands/rclone_mount/#vfs-file-caching):

- `--vfs-cache-max-age` (`Max time since last access of objects in the cache (default 1h0m0s)`): "it is based on
  access time, not on when the file was first added to the cache".
- `--vfs-cache-max-size` (`Max total size of objects in the cache (default off)`) and `--vfs-cache-min-free-space`
  (`Target minimum free space on the disk containing the cache (default off)`): "the cache may exceed these quotas for
  two reasons. Firstly because it is only checked every `--vfs-cache-poll-interval`. Secondly because open files
  cannot be evicted from the cache." rclone evicts "the least accessed files from the cache first".
- `--vfs-cache-poll-interval` (`Interval to poll the cache for stale objects (default 1m0s)`) sets how often the
  three rules above are checked.
- **Open files on this route.** NFS has no open call, so "open" means "inside the `--vfs-handle-caching` grace period
  after the last READ".
  - 09 found the size rule skipped a file every poll for as long as reads kept arriving ("Grace period item skipped").
  - With grace 0 the rule could act during playback (09 E).
- **Quitting does not empty the cache** (09; every mode that cached anything). FlashDrive's own clean-up deletes a
  drive's cache after a drained eject and at quit (REQUIREMENTS R4 status).
- **Ways to give space back sooner.** INFERENCE, based on 09:
  - a shorter `--vfs-cache-max-age`. Under the limit, a file goes at the first poll after the age passes;
  - a shorter poll interval;
  - a smaller `--vfs-read-ahead`, which reduces the about 81 MiB fetched past each position;
  - the app's clean-up on eject or quit.
- **The cost of `--vfs-handle-caching 0` on a cloud remote is the open question.** With grace 0, the cache item closes
  after every NFS READ, and the item's downloaders close with it (`vfs/vfscache/item.go`). That could bring back one
  Drive request per call. INFERENCE; this is exactly what 09 could not measure.

### 2.8 The fallback: FUSE-T on macOS 27 (its own site and repository only)

- **The site is out of date.** It says "Latest release: 1.2.0" and lists NFS, SMB and FSKit backends ("native FSKit
  on macOS 26 and later"). It never mentions macOS 27. DOCUMENTED: https://www.fuse-t.org/
- **The repository's latest release is 1.2.9 (06 Oct 2026)**, with "Various compatibility issues with macOS 27" and a
  new `noappledouble` option. DOCUMENTED: https://github.com/macos-fuse-t/fuse-t/releases
- **Open macOS 27 reports, with no maintainer reply** (REPORTED):
  - #118: "rclone mount fails instantly on all backends/modes on macOS 27 with fuse-t 1.2.7". Sep 2026. It does not
    say whether 1.2.9 fixes it. https://github.com/macos-fuse-t/fuse-t/issues/118
  - #138: on macOS 27.2.1, an advisory lock plus concurrent reads lead to `NFS4ERR_BAD_STATEID`, and then "the mount
    is hard-hung" on 1.2.7 and 1.2.9. Nov 2026. https://github.com/macos-fuse-t/fuse-t/issues/138
  - #128: "every `open()`/`close()` of a small file takes 1-3 s while reads of an already open file stay fast",
    reproduced in Finder column view, macOS 27.0.1. Nov 2026. https://github.com/macos-fuse-t/fuse-t/issues/128
- **Closed:** #121, the SMB backend showing large directories as empty on macOS 27. The maintainer was "already testing
  a new version which solves this and other macOS 27 compatibility issues". Closed 6 Oct 2026, the day 1.2.9 shipped.
  https://github.com/macos-fuse-t/fuse-t/issues/121
- **How it works.**
  - The README says it "doesn't make use of kernel extension"; a local server is mounted as a network volume.
  - The wiki says "The default is NFS" and lists `rwsize=` (default 32768) and `backend=[smb|nfs|fskit]`.
  - https://github.com/macos-fuse-t/fuse-t and https://github.com/macos-fuse-t/fuse-t/wiki
- **Answer:** the sources show work on macOS 27 (release 1.2.9). Three open, unanswered reports describe hangs, slow
  opens and failed mounts on macOS 27. So FUSE-T is **not reported to work cleanly on macOS 27** (REPORTED).

## 3. Candidate flag sets for route a, ranked

**These are candidates to be measured on the delayed stand-in remote, and then on the owner's Drive. None is a
conclusion.**

Ranked by how directly the sources and the source code point at each as the fix for slow reads. The cost against R4
follows each one. Every flag below appears in the local help quoted in §2.1, §2.3 and §2.7. The `-o` values are
`mount_nfs` options (§2.5).

1. **Full mode with a small read window:**
   `--vfs-cache-mode full --vfs-read-ahead 16M --buffer-size 16M`, with the R4 limits as shipped (2G, 5G, 15m, 30s)
   and `--vfs-handle-caching` left at 5s.
   - Expected: one Drive request per new position instead of about two per 32 KiB.
   - Expected: the following calls are served by the same downloader, and repeat reads (Quick Look coming back to
     `moov`) are served from disk. This is the mode rclone recommends (§2.2).
   - Cost against R4: disk while files are previewed or played. Inferred to be about 16 to 32 MiB per position with
     these values; 09 measured about 131 MiB with 64 MiB read-ahead. A full play still grows past the 2 GiB limit (09
     A). Given back by age (15 min), size rule and the app's clean-up.
   - This breaks R4's current "playing uses no disk" line, so it needs the manager's and owner's decision.
2. **Candidate 1 with a shorter life:** add `--vfs-cache-max-age 5m --vfs-cache-poll-interval 10s`.
   - Expected: the same speed as 1. Preview space comes back in about 5 minutes instead of about 15.
   - Cost: a rewatch after 5 minutes fetches again. It does not change the full-play peak (09 E3: the poll interval
     alone did not hold the limit).
3. **Candidate 1 plus parallel chunks:** add `--vfs-read-chunk-streams 4 --vfs-read-chunk-size 8M`, with values to be
   tuned.
   - Expected: higher throughput after a jump on a high-latency link, since the docs say it "improves performance
     massively on high latency links".
   - Cost: more Drive requests per position, against a 10-per-second quota and the pacer, so a risk of 403s. Disk the
     same as 1.
4. **Keep `writes` and fix the NFS side:** `-o rsize=1048576` (and try `-o readahead=0`, `4` and `16`), with
   `--buffer-size 0` to stop the background read-ahead that every per-call handle starts and then abandons.
   - Expected: about 8 times fewer calls per 256 KB, so 1 to 3 s instead of 11 to 33 s.
   - Sequential reads still pay about 2 Drive delays per `rsize`, which may be too slow for playback. Whether macOS 27
     accepts that `rsize` is unknown.
   - Cost against R4: none. It is still 0 KB on disk.
   - The only candidate that keeps R4 as written. It is also the least supported by any source: no report tried it.
5. **Full mode with `--vfs-handle-caching 0 --vfs-cache-poll-interval 10s`** (09 E2).
   - Cost against R4: the best full-mode peak measured, 2.12 GiB for a 5 GiB play.
   - Expected speed: possibly close to `writes`, because the downloaders close after every NFS call (§2.7). Ranked last
     until measured, and to be measured only alongside candidate 1.

**Not candidates.**
- `--vfs-read-chunk-size` alone in `writes` mode. A smaller chunk does not remove the per-call reopen; it only sizes
  each request.
- `--vfs-read-chunk-streams` in `writes` mode. Each per-call handle would open several streams. INFERENCE.
- `--tpslimit` or a larger `--drive-pacer-burst`. They change how requests queue, not how many there are.
- `off` and `minimal`. `off` serves the drive read-only on this route (09 G6), and `minimal` reads exactly like
  `writes`.
- `--nfs-cache-handle-limit` and `--nfs-cache-type`. They cache NFS file handles, not data (§2.2).
- `--vfs-fast-fingerprint`. It is not needed for Drive, which lists hashes (09, INFERENCE).

## 4. What would confirm or overturn this

- **Count the requests.** On the delayed stand-in, run one 256 KB read at a new position in `writes` mode at
  `--log-level DEBUG`.
  - Expect about 8 `ReadFileHandle` opens and about 16 `ChunkedReader.openRange` lines.
  - If there is only one handle, §2.1's per-call pattern is wrong.
  - Repeat with `-o rsize=1048576` and look for about 2 `openRange` lines.
- **Check the negotiated sizes.** On a test mount of the stand-in, not the owner's, `nfsstat -m` shows the read size
  and read-ahead the client actually uses.
- **Look for pacer backoff in the owner's existing log**, read-only: Drive `rateLimitExceeded` or
  `userRateLimitExceeded`, or low-level retry lines. If they are there, part of the 33 s is backoff (§2.3).
- **Confirm the Drive directory flags** in the running argv: `1000h` and `30s`, against `5m` and `1m` (§2.3).
- **Time each candidate in §3 on the stand-in with added delay.** Cover a 256 KB read at a new position, a PDF read
  start to end, an MP4 start plus end plus middle (a Quick Look stand-in), and a 2-minute sequential read. For each,
  record time, requests and peak and final cache size.

## 5. Looked for and not found

- Any official Google figure for Drive download latency or time to first byte. The only numbers are the rclone
  maintainer's (§2.3).
- Any rclone documentation of the per-READ open and close in `serve nfs`, or of read handles reopening on seek. These
  come from the source alone.
- Any rclone report that links nfsmount or serve nfs to Quick Look or thumbnail failures specifically.
- Any maintainer advice on NFS `rsize` or `readahead` for nfsmount, or a report of trying them.
- A confirmed fix for the 1.70.x nfsmount slowdown reports. Also whether v1.74.0's `--vfs-handle-caching` fixed them.
- `downloadQuotaExceeded` in Google's documentation, and Apple documentation of a way to turn off Finder previews on
  network volumes.
- Whether macOS 27's NFS client accepts `rsize` above 32 KiB over TCP, and what it negotiates with no `rsize` against a
  server offering 1 GiB.
- Any mention of macOS 27 on fuse-t.org, or a maintainer reply on FUSE-T #118, #128 or #138.

## 6. Measured outcome

Measured 2026-11-28 with `scripts/readperf.sh`, which mounts route a with the shipped argv from
`FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/a.golden.txt` (only the remote, the paths and the ports
are replaced) against a stand-in for a cloud drive. The stand-in is a small HTTP server on 127.0.0.1 behind rclone's
`http` backend. It waits **1.2 s before every first byte** and sends at most **8 MiB/s per request**. Files: a
200 KiB "PDF" and a 300 MiB "video". No cloud account was used.

The access pattern is the manager's: list the folder, read the small file whole, then in the video 256 KiB at the
start, at the end and in the middle, the start again, then 20 MiB in order. `--play` reads the rest of the video.

**On the owner's real Google Drive (2026-11-29): previews and playback work.** At 23:48 on 2026-11-28 the owner
installed the build of main at the merge of fix/readmany with `scripts/install.sh` (the Command Line Tools path). The
manager checked that the installed program is byte-identical to that build, and that the drive's rclone process
(started 23:48:40) runs route a (`rclone nfsmount`) with exactly `--vfs-cache-mode full --vfs-cache-max-age 30s
--vfs-read-ahead 2M --buffer-size 0` (§6.3, §6.4), on macOS 27. Shortly after midnight the owner reported, in their
own words, "the videos and pdfs are playing": previews and playback of PDF and video files on that drive work. On the
build before (cache mode `writes`) the same owner had reported the spinning wheel in Finder, and that a preview of a
PDF or MP4 never showed. This is the first confirmation of the fix on real Google Drive; every number in this section
comes from the stand-in with its artificial delay. At 00:18, with the drive mounted and nothing being read, the
manager measured the cache folder: 16 KB in total, so nothing read earlier was still kept. Not yet reported or
measured on Google Drive: how long a preview takes to appear, a folder of videos in icon view against list view
(§6.4), the disk used while a video plays and how soon it is given back, whether any new `.DS_Store` or `._` file
appears at drive.google.com, Finder's message when a tagged file is copied (check M-22), Google Docs, Sheets and
Slides files, and the App Nap column; nor the other unknowns listed at the end of §6.3 and §6.4.

### 6.1 The cause, proven

- **macOS sends 32 KiB reads.** `nfsstat -m` on the mount: `rsize=32768,...,readahead=16`. A 256 KiB read arrives as
  8 NFS READ calls, plus 16 read-ahead calls.
- **In `writes` mode, rclone opens a new read handle for every call**, and that handle first opens the remote at
  offset 0 and then seeks. From rclone's debug log, one call:
  ```
  13:51:37.612 nfs       | request: RPC #2476444889 (nfs.Read)
  13:51:37.613 video.mp4 | Open: flags=O_RDONLY
  13:51:37.613 video.mp4 | ChunkedReader.openRange at 0 length 134217728
  13:51:38.825 video.mp4 | ReadFileHandle.seek from 0 to 314474496 (fs.RangeSeeker)
  13:51:38.827 video.mp4 | ChunkedReader.openRange at 314474496 length 134217728
  13:51:40.051 nfs       | request: RPC #2476444890 (nfs.Read)      <- the next call only now
  ```
  That is two first-byte delays per 32 KiB, and the calls are served one at a time. The 200 KiB file took 13 requests
  in a row, 15.8 s.
- **"Last" is the worst because of head-of-line blocking.** The read-ahead calls of the earlier read wait in front of
  the jump. `-o readahead=0` halved that step (39 to 19.5 s).
- **The out-of-order hypothesis of section 1 is refuted.** There is no long-lived streaming handle that a read out of
  order could disturb. So a longer `--vfs-read-wait` cannot help, and it did not (100 ms: no change; 500 ms: the small
  file got slower, 18.2 s).
- **Why `full` fixes it.** In full mode each per-call handle reopens the cache item, whose downloader stays alive for
  `--vfs-handle-caching` (5 s by default). A jump is then one ranged request: one first-byte delay.

### 6.2 The candidates

Each cell is seconds / requests to the stand-in started in that step. One change at a time from the old shipped flags
(`writes`, 15 m, 16 M).

| Candidate | small 200 KiB | first | last | middle | first again | 20 MiB in order | requests | MiB fetched | cache after the preview | given back |
|---|---|---|---|---|---|---|---|---|---|---|
| old shipped (`writes`) | 15.83 / 13 | 17.19 / 12 | 39.11 / 31 | 19.93 / 16 | 0.00 / 0 | 60 s for 1.2 MiB | 140 | 73.1 | 0 | — |
| `--vfs-read-wait 100ms` | 16.23 / 13 | 11.98 / 9 | 39.28 / 31 | 19.68 / 16 | 0 | 80 s for 1.5 MiB | 136 | 67.5 | 0 | — |
| `--vfs-read-wait 500ms` | 18.23 / 13 | 14.67 / 9 | 39.12 / 31 | 20.02 / 16 | 0 | 79 s for 1.5 MiB | 136 | 80.3 | 0 | — |
| `--buffer-size 0` | 15.83 / 13 | 18.31 / 16 | 38.73 / 31 | 19.40 / 16 | 0 | 78 s for 1.5 MiB | 143 | 38.4 | 0 | — |
| `--buffer-size 1M` | 15.88 / 13 | 18.42 / 16 | 39.00 / 31 | 19.43 / 16 | 0 | 78 s for 1.5 MiB | 143 | 38.5 | 0 | — |
| `--buffer-size 4M` | 15.88 / 13 | 17.32 / 15 | 39.27 / 31 | 19.58 / 16 | 0 | 79 s for 1.5 MiB | 142 | 50.4 | 0 | — |
| `--vfs-read-chunk-size 4M` | 15.91 / 13 | 16.89 / 14 | 39.09 / 31 | 20.26 / 16 | 0 | 60 s for 1.2 MiB | 141 | 66.4 | 0 | — |
| chunk 4M, 4 streams | 8.72 / 7 | 12.96 / 36 | 26.02 / 51 | 23.05 / 65 | 0 | 70 s for 1.8 MiB | 364 | **918.4** | 0 | — |
| chunk 4M, 16 streams | 8.69 / 7 | **hung**, no reply in 320 s | – | – | – | – | 19 | 33.4 | – | – |
| `-o readahead=0` | 15.88 / 13 | 16.91 / 13 | 19.51 / 16 | 20.21 / 16 | 0 | 60 s for 1.0 MiB | 109 | 51.3 | 0 | — |
| `-o rsize=1048576` | 1.25 / 1 | 2.43 / 2 | **49.93 / 31** | 3.13 / 2 | 0 | 11.86 / 9 | 71 | 162.9 | 0 | — |
| `-o readahead=0 -o rsize=1048576` | 1.24 / 1 | 2.07 / 1 | 2.58 / 2 | 3.23 / 2 | 0 | **59.09 / 38 (0.34 MiB/s)** | 47 | 98.2 | 0 | — |
| `full` | 1.24 / 1 | 1.30 / 1 | 1.34 / 1 | 1.29 / 1 | 0 | 0.90 / 0 | 7 | 54.8 | 54,736 KiB | not within 60 s (15 min age) |
| `full`, age 30 s | 1.25 / 1 | 1.30 / 1 | 1.33 / 1 | 1.30 / 1 | 0 | 0.85 / 0 | 7 | 54.8 | 54,736 KiB | 51.5 s |
| `full`, buffer 4M | 1.23 / 1 | 1.30 / 1 | 1.32 / 1 | 1.30 / 1 | 0 | 2.66 / 0 | 7 | 30.6 | 30,160 KiB | no |
| `full`, buffer 1M | 1.24 / 1 | 1.29 / 1 | 1.33 / 1 | 1.29 / 1 | 0 | 3.08 / 0 | 7 | 25.1 | 24,016 KiB | no |
| `full`, buffer 0 | 1.24 / 1 | 1.25 / 1 | 1.29 / 1 | 1.26 / 1 | 0 | 3.27 / 0 | 7 | 22.2 | 21,264 KiB | no |
| `full`, age 30 s, buffer 4M | 1.25 / 1 | 1.30 / 1 | 1.34 / 1 | 1.29 / 1 | 0 | 2.67 / 0 | 7 | 30.6 | 30,160 KiB | 49.7 s |
| **`full`, age 30 s, buffer 0 (shipped now)** | 1.24 / 1 | 1.26 / 1 | 1.31 / 1 | 1.25 / 1 | 0 | 3.22 / 0 | 7 | 22.2 | **21,264 KiB** | **49.3 s** |

A whole play of the video (`--play`), `full` with age 30 s and buffer 0: 280 MiB in 42.8 to 44.2 s, the stand-in's
speed. The cache grew to the whole file (307,408 KiB) and was given back 35.5 and 37.0 s after the file was closed.

The owner's own numbers on Google Drive match the old shipped row in kind: 11.0 s for a 193 KB PDF, 15.6 s for the
first 256 KB, 32.9 s for the last and 17.3 s for the middle, against 15.8, 15.8 to 17.2, 39.1 and 19.8 s here. That fits
a Drive first-byte delay a little under 1.2 s.

Rejected: `-o readahead=0 -o rsize=1048576` keeps nothing on disk and jumps in 2 to 3 s, but reads in order at
0.34 MiB/s, too slow for video. `rsize` alone leaves the 50 s "last" step. Chunk streams fetched up to 918 MiB for a
preview, and 16 of them hung the mount.

### 6.3 What shipped

On route a only: **`--vfs-cache-mode full --vfs-cache-max-age 30s --buffer-size 0`**, and at first no
`--vfs-read-ahead` (a fixed `--vfs-read-ahead 2M` followed for several files at once, §6.4). Everything else is unchanged: the 2G size limit and 5G keep-free from the settings, the 30 s poll,
the 5 s handle caching and the NFS options. The age and the buffer are fixed for this route and do not follow the
settings (`MountCommandBuilder.nfsmountCacheMaxAge`, `nfsmountBufferSize`). Buffer 0 fetched and kept least per jump
and was as fast as any other buffer. The 30 s age is what gives the space back by itself in under a minute.

`scripts/readperf.sh --check` measures exactly these flags and fails unless the small file opens within 3 first-byte
delays, each jump costs at most 3 and starts at most 2 requests to the stand-in (the stand-in has no Drive pacer or
quota, so a build that sent several requests per jump would otherwise pass), 20 MiB in order run above 2 MiB/s, and
the cache is back near zero within 90 s. After that it runs the eight-files step (below) and reports it without
failing, and at the end it removes the stand-in files and each run's cache unless `--keep-data` is given.
Its run on 2026-11-28: small 1.24 s, first 1.24 s, last 1.28 s, middle 1.25 s, 20 MiB at 6.8 MiB/s, a preview
footprint of 21,264 KiB given back 49.7 s after closing; `check: passed`. The run with the request bound and the
clean-up (2026-11-28): small 1.26 s, jumps 1.25 / 1.28 / 1.25 / 0.00 s with 1 / 1 / 1 / 0 requests, 20 MiB at
6.95 MiB/s, 21,264 KiB given back 49.5 s after closing; `check: passed`, and the work folder held only its 80 KB of
logs and results afterwards.

**The first-open stall on a local remote** (09 G2: 8.7 s for 5 GiB) is real with these flags too. Full mode
fingerprints a file on first open, and the `local` backend's fingerprint includes an MD5 of the whole file. A 2 GiB
file on route a: first open 3.52, 3.50 and 3.50 s; with `--vfs-fast-fingerprint`, 0.002 and 0.001 s (the cache's
metadata then holds size and modification time only). So a local remote on route a also gets
`--vfs-fast-fingerprint`. Cloud remotes list their hashes and do not get it; the stand-in (`http`) showed no stall.

**What it costs against R4** (`docs/REQUIREMENTS.md`): a preview of the 300 MiB file keeps 21 MiB on the Mac (25 MiB with the read-ahead of §6.4), and a
whole play keeps the whole file, above the cache size, for up to about a minute after the last read: the 5 s handle
grace, then the 30 s age, then up to 30 s until the next clean-up (35 to 58 s measured). That holds also when the file
is still open but idle: after a 300 MiB play with the file kept open and idle for 75 s, the cache went from 307,204 KiB
to 0 KiB with the file still open (re-reading it then cost 0 s and no request, served by the macOS NFS client's own
cache). Ejecting or quitting gives it back at once. "Zero bytes while reading" no longer holds on this route.

**A nearly full Mac** (review probe, 2026-11-28; not fixed). On nfsmount rclone never sees a file as open, so a file
being read is protected only by its 5 s handle grace, and every clean-up pass skips it (`purgeClean item.Reset
video.mp4: Grace period item skipped, freed 0 bytes`). So neither the size limit nor *Keep free on disk*
(`--vfs-cache-min-free-space`) can trim a file while it plays; only a real "no space left" error does (`cache is out of
space` → `removed cache file as cache out of space` → `Item reset completed`). With the cache folder on a 150 MB disk
image and keep-free at 5G, a 300 MiB file played at 4 MiB/s through this stand-in took the free space down to
**3.7 MB**, twice (6.6 MB with a local remote). Playback carried on: all 314,572,800 bytes identical, no read errors,
the longest read 2.53 s, at each reset. A copy written in afterwards still uploaded identical. The old `writes` mode
used nothing for the same play. On a Mac with less free space than the video, the disk sits near zero while it plays:
macOS may warn that the disk is almost full, and other apps' saves or downloads may fail at those moments. A possible
follow-up, not taken: `--vfs-handle-caching 0` would let the clean-up trim during play, but brings back a delay after
every pause; FlashDrive already watches the free space and could warn.

**Several files at once** (review probe, 2026-11-28; so before this change too; improved but not fixed in §6.4). Every figure above is
for one file at a time, and so is "a jump costs one first-byte delay". Reading the first and last 2 MiB of 1 GiB files
(a Finder thumbnail stand-in): 12 files one at a time took 36.7 s, 3.1 s per file; the same 12 files, 8 at a time,
took 75.3 s, with **single files taking 50 to 62 s**, 97 requests instead of 64 and 74.5 MiB instead of 56.9 MiB. 38
files, 8 at a time, took 293 s, the worst file 61 s. A Finder folder of videos in icon view may read like that, and a
Quick Look opened meanwhile waits behind those reads. The cache peaked at 66 MB and was back to 0 KB 70 s later, so the
disk use is fine; the speed is not. `scripts/readperf.sh --check` now runs this as its "eight" step and reports it
without failing: 12 sparse 1 GiB files, the first and last 2 MiB of each, 8 at a time, each file timed from its open,
and a 200 KiB file read 2 s after the start. Its first run (2026-11-28): 98.5 s in all, single files 14.2 to 88.0 s
(median 79.8 s), 91 requests, 85.9 MiB from the stand-in, and the preview opened meanwhile took 12.01 s.

**Still unknown on Google Drive** (the owner has confirmed there only that previews and playback work, 2026-11-29):
how long a preview takes to appear; the disk used while a video plays and how soon it is given back; Drive's real first-byte delay and per-request speed; Drive's
quota and rclone's drive pacer (full mode makes far fewer requests, 7 against 140 per preview, so this should only
get better: inference); how Finder and Quick Look really read (sizes, memory mapping, how many files a folder view
previews at once, which decides how much the eight-files slowdown above matters, §6.4; the harness reads with `pread`); the 6.4 s root listing, which was not reproduced; whether a video
paused for longer than about a minute loses its cached part, so that resuming costs one first-byte delay (the probe
above found the NFS client's own cache served it, so this is the worst case, not the rule); whether Google Docs,
Sheets and Slides open, which have no size or MD5 in Drive's listing and are now read through the full-mode cache
(untested anywhere; they may fail or show an empty file);
and the FUSE-T routes, which were not measured.

### 6.4 Several files at once

Measured 2026-11-28 with the harness's "eight" step, on the same delayed stand-in (1.2 s to the first byte, 8 MiB/s
per request): 12 sparse 1 GiB files in one folder, the first and last 2 MiB of each, 8 files at a time, each file
timed from its open, and a 200 KiB "preview" read 2 s after the start (a Finder folder of videos in icon view, with a
Quick Look meanwhile). Each candidate is one change to the flags of §6.3 ("shipped" here means those flags, before
this section's change). All runs at INFO log level unless marked. Times in seconds.

| Candidate (change to shipped) | eight: all | slowest file | median file | preview meanwhile | origin requests | small | first | last | middle | 20 MiB in order MiB/s | cache peak KiB | given back after |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| shipped | 97.9 | 87.6 | 80.7 | 14.44 | 91 | 1.23 | 1.24 | 1.27 | 1.24 | 7.19 | 21,264 | 49.8 |
| shipped (`--check` run) | 95.8 | 85.2 | 76.9 | 10.76 | 88 | 1.24 | 1.26 | 1.29 | 1.25 | 6.07 | 21,264 | 49.1 |
| shipped (DEBUG ×3) | 73.4–74.6 | 62.8–63.9 | 55.9–57.1 | 9.4–10.75 | 71–72 | 1.24 | 1.25 | 1.29 | 1.24 | 6.2–7.2 | 21,264 | 49.3 |
| shipped, 1 at once (reference) | 38.4–38.7 | 4.2 | **3.1** | 2.08–2.12 | 39 | 1.24 | 1.25 | 1.30 | 1.25 | 6.0–6.2 | 21,264 | 49.0 |
| **`--vfs-read-ahead 2M`** (`vra-2M` = `recommended-many`) | **32.0** | **21.6** | 21.5 | 9.41 | 40 | 1.23 | 1.24 | 1.28 | 1.24 | 8.0 | 25,360 | 50.0 |
| the same (repeat, DEBUG) | 32.6 | 21.9 | 21.8 | 9.47 | 40 | 1.24 | 1.25 | 1.30 | 1.26 | 6.85 | 25,360 | 49.6 |
| the same (repeat, with `--play`) | 32.8 | 22.1 | 22.0 | 9.69 | 44 | 1.24 | 1.26 | 1.30 | 1.26 | 6.69 | 307,204* | 57.2* |
| `--vfs-read-ahead 1M` | 32.1 / 33.6 | 21.6 / 22.9 | 21.5 / 22.8 | 9.37 / 9.45 | 43 / 45 | 1.24 | 1.25 | 1.28–1.30 | 1.24 | 7.57 / 6.35 | 23,312 | 49.5 |
| `--vfs-read-ahead 4M` | 31.9 | 21.4 | 21.3 | 9.09 | 41 | 1.23 | 1.24 | 1.28 | 1.24 | 8.97 | 29,456 | 50.6 |
| `--vfs-handle-caching 15s` | 96.9 | 86.5 | 78.3 | 8.21 | 90 | 1.24 | 1.24 | 1.28 | 1.24 | 7.09 | 21,264 | 49.5 |
| `--vfs-handle-caching 30s` | 97.9 | 87.5 | 80.6 | 10.48 | 91 | 1.24 | 1.24 | 1.28 | 1.24 | 7.27 | 21,264 | 49.8 |
| `-o readahead=0` | 36.4 | 26.1 | 26.1 | 10.19 | 43 | 1.25 | 1.24 | 1.24 | 1.25 | 6.91 | 21,264 | 49.5 |
| `-o readahead=1` | 31.5 / 36.7 | 24.8 / 26.3 | 21.2 / 26.3 | 8.97 / 13.91 | 39 / 43 | 1.24 | 1.24 | 1.25–1.27 | 1.26 | 7.03 / 6.27 | 21,264 | 49.5 |
| `-o readahead=4` | **did not finish** (>260 s; 240 requests, 206 aborted) | – | – | – | – | 1.26 | 1.25 | 1.24 | 1.25 | 7.04 | 21,264 | 49.7 |
| `-o rsize=65536` | 57.3 | 46.7 | 36.6 | 10.14 | 57 | 1.25 | 1.26 | 1.39 | 1.25 | 6.19 | 21,264 | 49.1 |
| `-o rsize=262144` | 49.0 | 36.3 | 27.2 | 17.14 | 47 | 1.25 | 1.25 | 1.89 | 1.25 | 7.47 | 21,264 | 49.2 |
| `-o rsize=1048576` | 62.5 | 48.5 | 38.2 | 27.19 | 47 | 1.24 | 1.37 | 3.86 | 1.38 | 36.35 | 35,088 | 49.2 |
| `--vfs-read-chunk-size 1M --vfs-read-chunk-streams 2` | 104.1 | 93.2 | 83.6 | 10.17 | 163 | 1.24 | 1.37 | 1.25 | 1.36 | **1.63** | 21,264 | 39.9 |
| `-o readahead=1 --vfs-read-ahead 1M` | 32.8 | 27.3 | 22.4 | 8.98 | 42 | 1.24 | 1.24 | 1.25 | 1.25 | 6.97 | 23,312 | 49.6 |
| `-o readahead=0 --vfs-read-ahead 1M` | 32.9 | 22.5 | 22.5 | 9.05 | 40 | 1.25 | 1.26 | 1.25 | 1.25 | 6.6 | 23,312 | 49.6 |

\* That run also did the 300 MiB play step, so its cache peak and give-back time are not comparable. Shipped with
`--play`: play 50.36 s, peak 307,204 KiB, given back after 58.8 s; with `--vfs-read-ahead 2M`: play 52.22 s.

12 files at once (robustness):

| Candidate | eight: all | slowest | median | preview | requests |
|---|---|---|---|---|---|
| `--vfs-read-ahead 2M` | 32.1 | 32.1 | 32.1 | 14.62 | 47 |
| `--vfs-read-ahead 1M` | 34.6 | 34.6 | 34.6 | 14.83 | 64 |
| `-o readahead=0 --vfs-read-ahead 1M` | 33.4 | 33.4 | 33.4 | 13.95 | 54 |
| `-o readahead=1` | **did not finish** (cascade) | – | – | – | – |

**The cause has two layers.**

1. **rclone's NFS server answers one request at a time for the whole mount. This is the floor, and no flag changes
   it.**
   - rclone v1.76.0 uses go-nfs v0.0.4. Its `conn.serve` reads a request, calls the handler inline (no goroutine),
     writes the reply, and only then reads the next request (DOCUMENTED source). rclone master still pins v0.0.4.
     go-nfs master has `Server.ConcurrentHandlers` (commit 5a9dfa9), but its default 0 is still serial, and
     rclone's `nfs.Serve` builds `&Server{Handler: h}`, so it would get 0.
   - `rclone serve nfs` and `nfsmount` have no concurrency flag (VERIFIED LOCALLY: their only NFS flags are addr,
     nfs_cache_handle_limit, nfs_cache_type and nfs_cache_dir). The macOS client opens one TCP connection per mount,
     and `mount_nfs` has no `nconnect`.
   - In the DEBUG runs: no READ handler was still running when the next request was read; the gap from one READ's
     reply to reading the next request had a median of 0.02 ms; READs spent 74.4 s of a 78.2 s window waiting inside
     handlers. The server socket's receive queue held up to 20,008 B of unread requests with 8 files at once (at
     most 2,240 B one at a time).
   - So every file's first-byte delays queue behind each other's. All 1,536 READs of the many files fell inside the
     spans asked for, so none of the client's read-ahead was wasted: the queue is the problem. With the read-ahead
     below, 25 to 29 READs still wait more than 0.5 s each (start and end of 12 files, plus the preview): about 30 s
     in series, the floor.
2. **A file's downloader stops while the file waits for its turn. This is why the old flags took 3× the floor, and
   the read-ahead fixes it.**
   - In rclone's `vfs/vfscache/downloaders`, `maxDownloaderIdleTime = 5 * time.Second` is hard-coded. A downloader
     that has fetched everything asked of it (the end of the request plus `--vfs-read-ahead`, which was 0) stops
     after 5 s with no new request.
   - Each turn of a file asks for 17 × 32 KiB = 544 KiB: the READ the app waits on plus 16 read-ahead READs. With 8
     files queued on a serial server, the file's next turn comes more than 5 s later, so it needs a new GET and a
     new first-byte delay. The origin log shows offsets stepping by 557,056 bytes (0, 557056, 1081344, …), most of
     them aborted: 6 or 7 GETs per file instead of 2 in the DEBUG run of the old flags, 2 per file (one file 3) with
     the read-ahead.
   - The log of one file, `many/v02.mp4`, with the old flags:
     ```
     16:04:54.372 _readAt: size=32768, off=491520          <- last READ of this turn (end of a 544 KiB step)
     16:04:59.373 vfs cache: stopping download thread as it timed out   <- exactly 5.0 s later
     16:04:59.436 _readAt: size=32768, off=557056          <- the file's next turn
     16:04:59.436 ChunkedReader.openRange at 557056 length 134217728    <- new GET
     16:05:00.648 _readAt: size=32768, off=589824          <- 1.2 s later: a whole new first-byte delay
     ```
   - With `--vfs-read-ahead 2M` the downloader runs 2 MiB past the last request, so the whole 2 MiB span a file needs
     comes in one GET: one request per place a file is read.

**Rejected:**
- `--vfs-handle-caching` (15 s, 30 s): 90 and 91 requests, no change. It is only the grace timer in `Item.Close`; it
  does not keep a downloader alive.
- NFS read-ahead (`-o readahead=0`, `1`, `4`): fewer READs per turn sometimes avoid the cascade, but the result is
  bistable. `readahead=1` did not finish 12 files at once, `readahead=4` did not finish even 8.
- A larger `rsize` (64 KiB, 256 KiB, 1 MiB): better than the old flags at 8 files but worse than the read-ahead, and it
  makes the preview and the "last" jump worse (1 MiB: last 3.86 s, preview 27 s).
- Chunk streams (`--vfs-read-chunk-size 1M --vfs-read-chunk-streams 2`): twice the requests (163), and 20 MiB in order
  drops to 1.6 MiB/s.
- 1 MiB of read-ahead is about as fast but makes more requests (43 to 45, and 64 at 12 at once); 4 MiB is as fast and
  keeps 8 MiB more. 2 MiB is the middle choice.

**What shipped (2026-11-28):** route a adds **`--vfs-read-ahead 2M`**, fixed for this route and not following the
"Read ahead" setting (`MountCommandBuilder.nfsmountReadAhead`). Eight files at once: 98 → 32 s in all, slowest file
88 → 21.6 s, preview meanwhile 14 → 9.4 s, origin requests 91 → 40; stable at 12 at once (32.1 s, 47 requests).
Single files and in-order speed are unchanged (small 1.23 s; jumps 1.24 to 1.28 s; 20 MiB at 6.7 to 8.0 MiB/s).
What it costs: up to 2 MiB more kept per place read, so a preview's footprint is 25,360 KiB instead of 21,264 KiB
(4 MiB more), given back at the same time, about 50 s after closing. The R4 integration test measures it on a local
remote: two 8 MiB parts of a 320 MiB file keep 20,484 KiB (16,384 KiB read plus exactly 2 MiB per place).
`scripts/readperf.sh --check` now measures these flags; `--check before-readahead` measures the flags before this
change for comparison. Their runs (2026-11-28): before the change, eight files 98.5 s in all,
single files 16.0 to 87.6 s (median 80.0 s), 90 requests, the preview meanwhile 9.52 s; small 1.24 s, jumps 1.26 /
1.29 / 1.25 s, 20 MiB at 6.03 MiB/s, peak 21,264 KiB given back after 49.1 s. After: eight files 32.7 s in all, single
files 10.7 to 22.0 s (median 21.9 s), 43 requests, the preview 9.55 s; small 1.25 s, jumps 1.26 / 1.30 / 1.26 s,
20 MiB at 6.78 MiB/s, peak 25,360 KiB given back after 49.4 s. Both `check: passed`.

**The target is still NOT met.** The target was no file slower than about 3 times its one-at-a-time cost
(3 × 3.1 s = 9.3 s) and the preview within 3 first-byte delays (3.6 s). With the read-ahead the slowest file takes
21.6 s and the preview 9.4 s. No flag meets it: meeting it needs rclone's NFS server to answer requests concurrently,
an upstream change. `scripts/readperf.sh --check` reports the step's targets as INFO and does not fail on them
(`EIGHT_FAILS_CHECK` in `scripts/readperf/run.py`).

**Text for an upstream bug report (rclone), not filed:**

> nfsmount / serve nfs: go-nfs v0.0.4 handles the requests of a connection one at a time. One slow backend read
> (first-byte latency) blocks every other file on the mount; macOS opens one connection per mount. go-nfs master has
> `Server.ConcurrentHandlers`; rclone could upgrade and set it, which needs the VFS handler to be safe for concurrent
> use. A second issue: the hard-coded 5 s `maxDownloaderIdleTime` in `vfs/vfscache/downloaders` turns that queueing
> into one new GET per 544 KiB of a file when nothing reads ahead. Reproduction: 12 files, the first and last 2 MiB of
> each, 8 at a time, over an `http` remote with a 1.2 s first-byte delay: 98 s, against 3.1 s per file one at a
> time; `--vfs-read-ahead 2M` brings it to 32 s.

**What stays unknown on Google Drive in Finder** (previews and playback work there since 2026-11-29; none of this
has been reported or measured):
- Drive's real first-byte delay and its pacer or 403 rate limits. A longer or more variable delay grows the serial
  floor in proportion.
- How Finder, Quick Look and thumbnailing really read: how many files at once, which spans, with what NFS read-ahead.
  2 MiB may not cover a thumbnail read that jumps around inside a file (the `moov` index plus a frame).
- A folder of videos in icon view against list view: how slow icon view is there.
- Whether 2 MiB more per place read matters with many files open at once (a Finder grid of videos).
- The FUSE-T routes, which were not measured; this is route a only.
