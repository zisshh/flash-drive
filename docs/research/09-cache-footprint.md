# 09 — How much of the Mac's disk a mounted drive uses when a big file is read

Measured 2026-11-27 with rclone v1.76.0 (osx-arm64, the verified binary in `.tools/`), route a
(`rclone nfsmount`), a named `local` remote and a 5 GiB sparse source file. No cloud account
was used. Raw samples, logs and per-run summaries are in `.re/cache-footprint/` (file names are
given next to each number below). Requirement: R4 in `docs/REQUIREMENTS.md`.

> **Note (2026-11-28):** the built-in mode no longer uses `writes`; see the Recommendation below and
> research 12, section 6.

## Answer to the owner's question, in plain words

- **Opening a 5 GB file does not copy 5 GB.** Only the parts actually read are kept, plus a
  small read-ahead of about 80 MB. Watching the first tenth of a 5 GiB file put **593 MiB** on
  disk (B). Watching 50 MB at the start and 50 MB in the middle put **262 MiB** on disk, and the
  2.87 GiB in between was never fetched (C).
- **Watching all of it, start to end, is different.** With the settings we planned to ship
  (limit 2 GB), the cache grew in step with playback to **5.00 GiB**, the whole file. The
  2 GB limit did **not** hold while the file was being played: rclone tried to trim the file
  every 30 s and skipped it each time because it had just been read (its "grace period") (A). So, today, a full play of a
  file larger than the limit can take up to the file's size for a while.
- **Yes, the space is given back by itself, without pressing anything.** In A, the whole 5 GiB
  was freed **19 s after playback stopped reading** (on this route, even before the file was
  closed; see the note under A) and stayed at 0 for the 5 minutes we
  watched. That was the size limit acting: once reads stopped, the file was over the limit
  and no longer counted as busy. When the file was under the limit (B, C), it was freed by the
  age rule, about **2 minutes after the last read** in the test (test value 2 min; the shipped
  value will be 15 min, so expect about 15 minutes, which is inferred, not measured).
- **The old defaults (10 GB, 30 days) would have left the full 5 GiB behind**: still there 5
  minutes after closing, and still there after rclone quit (D).
- **Finder's "on disk" figure is not the real number.** Through this route the mounted file
  reports its full 5 GiB as "on disk" whether 0 or 593 MiB is cached (F). The app's own cache
  figure is the true number.
- **The limit can be made to hold with one extra flag.** With `--vfs-handle-caching 0` and a
  10 s poll, two full plays peaked at 2.11 and 2.12 GiB (E2, E2b). That flag's cost on a real
  cloud drive is not measured yet, and rclone still cannot make the limit a hard guarantee.

### What the other cache modes change (round 2, scenarios G1–G7)

- **With `--vfs-cache-mode writes`, playing the whole 5 GiB file put nothing on disk: 0 KiB in
  every sample** (G1). rclone used about 100 MiB of memory, the same as full mode, and the read
  finished without errors in the same time. The modes `minimal` and `off` also stayed at 0 (G5,
  G6).
- **Jumping around in a video was just as quick, on this test rig.** In 20 random jumps, the
  first byte after each jump took a median of 0.6 ms in `writes` mode and 0.8 to 1.4 ms in
  full mode. Reading 8 MB after a jump took about 55 ms in `writes` mode and about 26 ms in
  full mode. Full mode left 1.4 to 1.6 GiB of read-ahead on disk after those 20 jumps; `writes`
  left none (G2). The source here was a local folder, so network latency is not in these
  numbers. On a cloud drive every jump in `writes` mode is a new download request (**inferred,
  not measured**).
- **Folders and copies still work in `writes` mode.** Creating a folder and a nested folder,
  copying a 200 MB file and a small file, appending, renaming over an existing file, and
  writing into the middle of a file all worked. Both copies arrived identical (SHA-256) about
  31 s later, which is the write-back delay (G3, G4).
- **Copying in costs disk until the upload is done and the copy ages out.** The 200 MB copy
  held about 208 MiB in the cache while it uploaded and was still there after the upload
  (G3). Changing a few bytes inside an existing 1 GiB file brought the **whole** 1 GiB into
  the cache. That happens in full mode too (G4, G4F).
- **`off` is not usable for a drive you write to.** On this route rclone served the drive
  read-only: every folder creation, copy, append, rename and write failed with "Permission
  denied" (G6).
- **On this route, Finder-style tools open files read-only.** `sips` and a Quick Look thumbnail
  opened the image and the video read-only, and `mdls` never reached rclone. Only `cp` opened
  files for writing (G7). This is what makes `writes` mode cheap here. The FUSE-T route
  opens every file read+write (architecture §4.2, not tested here). There, `writes` mode
  would copy whole files to disk on every open. **So the recommendation below applies to this
  route only.**

## Setup (all runs)

- Source: one file `big5g.bin`, 5,368,709,120 bytes (5 GiB), made by seeking to the last byte
  and writing one byte from Python. It takes 16 KiB on disk, so only the cache costs real space.
  Its content is zeros plus one final byte; reads were counted, not compared.
- Throwaway config with one remote `[fdc] type = local`. Mount source is the remote's name, a
  colon, then the folder path (`fdc:$S/data`), per the trap found in 06.
- Each scenario used its own mount point, `--cache-dir`, `--config`, and rc port, all on
  127.0.0.1, no sudo. `$S` below is the session scratch folder.
- Reader: one `open()`, then 1 MiB `read()` calls throttled to 25,000,000 bytes/s (≈ 25 MB/s,
  imitating playback), the handle held open 30 s after the last read, `close()`, then 5 minutes
  more of sampling (3 min for the E runs).
- Sampler, every 2 s: `du -sk` of the cache folder (allocated KiB, since the cache file is
  sparse), `vfs/stats` → `diskCache.bytesUsed`, the cache file's logical size, free space, and
  (B, C only) `stat` of the mounted file. rclone's own INFO log also prints one line per cache
  poll: `vfs cache: cleaned: objects N (was N) in use N, … total size X (was Y)`.
- A ran alone. B, C, D, E1, E2, E3 ran at the same time; C2, E2b and E4 later, alongside the end of D.
  Each has its own cache folder, so `du` and `bytesUsed` are per scenario; only the system-wide
  free-space column is mixed in the parallel runs, and it is quoted only for A.

### Exact commands

Mount (scenario A; the others differ only in name, port and the flags shown in each table):

```sh
rclone nfsmount fdc:$S/data $S/mnt-A --addr 127.0.0.1:0 \
  --rc --rc-addr 127.0.0.1:53921 \        # RCLONE_RC_USER / RCLONE_RC_PASS from the environment
  --config $S/conf/rclone.conf --cache-dir $S/cache-A \
  --log-file <raw>/A.rclone.log --log-level INFO --use-json-log \
  --vfs-cache-mode full --vfs-cache-max-size 2G --vfs-cache-min-free-space 5G \
  --vfs-cache-max-age 2m --vfs-cache-poll-interval 30s --vfs-read-ahead 64M --buffer-size 16M
```

**`--vfs-cache-max-age` was shortened to 2m so the test could finish. The shipped value will be
15m.** Everything else in A is the planned shipping set (architecture §4.2 with the R4 changes).

Every run's command line and reading plan is in `<name>.cmd.txt`. The runner is a short Python
script that spawns rclone, waits for the mount to appear in the mount table, samples, reads,
then stops rclone with `core/quit`. Each scenario's reduction is in `<name>.summary.txt`,
produced from the raw files by a second script.

## Scenario A: planned shipping flags, full 5 GiB read

Files: `A.samples.csv`, `A.events.jsonl`, `A.reader.jsonl`, `A.rclone.log`, `A.summary.txt`.

| Measure | Value |
|---|---|
| File opened / last read / closed | t = 6.1 s / 220.9 s / 250.9 s (read took 214.8 s) |
| Peak footprint (`du`) | **5,242,884 KiB = 5.00 GiB** at t = 218.1 s |
| Peak `bytesUsed` | 5,166,329,856 B (4.81 GiB) at t = 210.1 s (it updates only on each 30 s poll) |
| Did the 2 GB limit hold while open? | **No** |
| Over 2 GiB | from t = 90.1 s to 238.1 s, **148 s**, all of it while the file was open; worst excess **3.00 GiB** |
| What rclone did each poll while over | `purgeClean item.Reset big5g.bin: Grace period item skipped, freed 0 bytes` (5 polls: t = 90, 120, 150, 180, 210 s) |
| Footprint when the reader stopped reading (t ≈ 220 s) | 5.00 GiB |
| When it fell | rclone log t = 240.2 s: `RemoveNotInUse (maxAge=0 …): item big5g.bin was removed, freed 5368709120 bytes`. First sample at 0: t = 240.1 s → **4 KiB**, then 0 |
| Footprint just after close (t = 252.1 s) | **0 KiB** (already freed 11 s before close; see note) |
| Footprint 5 min after close (t = 550.1 s) | 0 KiB |
| Free disk (system-wide, A ran alone) | 145,851,424 KiB at t = 238.1 s → 151,098,784 KiB at t = 240.1 s: **+5.0 GiB back** |
| Cache folder after rclone quit | 0 KiB |

**Note on the early free.** rclone's NFS server has no notion of an open file: each NFS read
briefly opens the file inside rclone and closes it after `--vfs-handle-caching` (5 s by
default). So after the last read, rclone counted the file as unused (`in use 0`) while the
reader still held it open. At the next poll it was over the limit and was removed. Under the
FUSE-T route rclone sees the real open and close, so this will differ (**inferred, not
tested**): probably kept until close, then removed at the next poll.

Time series (every 30 s; `du` and free space from `A.samples.csv`, read position from
`A.reader.jsonl`, rclone total from `A.rclone.log`):

| t (s) | read so far | cache `du` (MiB) | `bytesUsed` (MiB) | rclone "total size" | free disk (MiB) |
|---|---|---|---|---|---|
| 0.1 | 0 | 0 | 0 | 0 | 147,933 |
| 30.1 | ≈ 0.6 GB | 638 | 635 | 634.996Mi | 147,279 |
| 60.1 | ≈ 1.35 GB | 1,353 | 1,351 | 1.319Gi | 146,543 |
| 90.1 | ≈ 2.1 GB | 2,068 | 2,066 | 2.018Gi, reset skipped | 145,694 |
| 120.1 | ≈ 2.85 GB | 2,784 | 2,781 | 2.716Gi, reset skipped | 144,807 |
| 150.1 | ≈ 3.6 GB | 3,499 | 3,496 | 3.414Gi, reset skipped | 144,086 |
| 180.1 | ≈ 4.35 GB | 4,214 | 4,212 | 4.113Gi, reset skipped | 143,354 |
| 210.1 | ≈ 5.1 GB | 4,929 | 4,927 | 4.812Gi, reset skipped | 142,630 |
| 238.1 | done (5,368,709,120 B) | 5,120 | 4,927 | | 142,433 |
| 240.1 | (holding open) | 0 | 0 | 0 (was 5Gi), removed | 147,557 |
| 270.1 – 540.1 | closed at 250.9 | 0 | 0 | 0 | 147,238 – 147,661 |

"Read so far" is computed from the 25 MB/s rate and the open time (t = 6.1 s) and matches
the reader log (for example 951,058,432 B at t = 44.2 s and 4,736,417,792 B at t = 195.6 s). The cache ran
about 65 MiB ahead of the read position, which is the read-ahead.

## Scenario B: same flags, stop after the first 10 percent

Files: `B.*`. Read 536,870,912 B (512 MiB) from offset 0, in 21.5 s.

| Measure | Value |
|---|---|
| Peak footprint | **607,236 KiB = 593 MiB** at t = 34.2 s (512 MiB read plus read-ahead) |
| Over the limit? | No |
| Just after close (t = 58.2 s) | 593 MiB |
| When it fell | rclone log t = 150.1 s: `RemoveNotInUse (maxAge=120000000000 …) … freed 621801472 bytes`, the **age** rule. That is 122 s after the last read (t = 27.7 s) and 92 s after close (t = 57.7 s) |
| After | 0 KiB to the end (t = 356.2 s); cache folder 0 after quit |

The sampler `stat`-ed the mounted file every 2 s and that did **not** restart the age timer:
the file went 2 minutes after its last *read*.

## Scenario C: seek

Files: `C.*`, plus `C2.*` (a repeat of the same plan that copied rclone's cache metadata,
`C2.vfsMeta.json`, before quitting). Read 50 MiB at offset 0, then jumped to 60 % of the file
(offset 3,221,225,472) and read 50 MiB there.

| Measure | Value |
|---|---|
| Footprint (both runs) | **268,292 KiB = 262 MiB** (`bytesUsed` 274,718,720 B) of a 5 GiB file |
| Ranges actually cached (`C2.vfsMeta.json`, field `Rs`) | `Pos 0, Size 137,359,360` and `Pos 3,221,225,472, Size 137,359,360`: each 131 MiB = 50 MiB read + ≈ 81 MiB read-ahead |
| Not fetched | everything from 137,359,360 to 3,221,225,472: **3,083,866,112 B (2.87 GiB)** |
| When it fell | t = 150.1 s, age rule, `freed 274718720 bytes`, then 0 |
| Cache folder after quit | C: 0 KiB. C2 quit **before** the age limit: **268,292 KiB was still there after rclone exited** (`C2.events.jsonl`) |

## Scenario D: old defaults (10G, 720h), full read

Files: `D.*`. Flags as A but `--vfs-cache-max-size 10G --vfs-cache-max-age 720h`.

| Measure | Value |
|---|---|
| Peak footprint | 5,242,884 KiB = **5.00 GiB** |
| Just after close (t = 252.1 s) | 5.00 GiB |
| 5 min after close (t = 550.1 s) | **5.00 GiB**: nothing freed; every poll reports `total size 5Gi` |
| Cache folder after rclone quit | **5,242,884 KiB still on disk** (`D.events.jsonl`, `rclone_exit`) |

With these defaults the 5 GiB would have stayed for 30 days or until 10 GB of other files
pushed it out.

## Scenario E: what rclone itself offers to bound the cache while a file plays

A exceeded the limit, so E tried rclone's own flags. Each flag was first checked in this
version's help (`rclone nfsmount --help`): `--vfs-cache-poll-interval` ("Interval to poll the
cache for stale objects") and `--vfs-handle-caching` ("Time to keep file handle and downloaders
alive after last close", default 5s) both exist. The help also states the limits are soft:
"the cache may exceed these quotas … because it is only checked every
`--vfs-cache-poll-interval` … [and] because open files cannot be evicted".

What the logs show: on each poll while over the limit, rclone tries to reset the file. That
works only if, at that instant, the file is neither inside its handle grace period (`Grace
period item skipped`) nor in the middle of a read (`In-access item skipped`). When it works it
drops the file's whole cached data, not just the oldest part (`Item reset completed, freed
2181033984 bytes`, or `RemoveNotInUse … removed`), and playback refetches from where it is.
All runs below read every byte (5,368,709,120 B) with no error lines in the logs.

All E runs use A's flags plus the extra flags shown; 3 min of sampling after close.

| Run | Extra flags | Peak `du` | Time over 2 GiB (first–last sample) | Worst excess | Trims while playing (log) | Files |
|---|---|---|---|---|---|---|
| A | none | 5.00 GiB | 148 s (90–238 s) | 3.00 GiB | 0 of 5 tries (all "Grace period") | `A.*` |
| E3 | `--vfs-cache-poll-interval 10s` | 3.05 GiB | 54 s (174–228 s) | 1.05 GiB | 1 at 90.2 s; then 5 "Grace period" skips | `E3.*` |
| E4 | `--vfs-cache-poll-interval 5s` | 5.00 GiB | 138 s (90–228 s) | 3.00 GiB | **0 of 28 tries** (all "Grace period", 90–225 s) | `E4.*` |
| E1 | `--vfs-handle-caching 0` | 2.67 GiB | 33 samples between 90 and 238 s | 0.67 GiB | 2 (120.4 s, 240.4 s); 2 "In-access" skips | `E1.*` |
| E2 | `--vfs-handle-caching 0 --vfs-cache-poll-interval 10s` | **2.12 GiB** | **4 s** (174–178 s) | **0.12 GiB** | 2 (90.4 s, 180.4 s) | `E2.*` |
| E2b | repeat of E2 | **2.11 GiB** | **4 s** (174–178 s) | **0.11 GiB** | 2 (90.4 s, 180.4 s) | `E2b.*` |

In E2 and E2b each trim came at the first poll after the cache crossed 2 GiB (it refills at
25 MB/s, so about every 86 s). After the last trim the file is under the limit, so what is left
when playback ends waits for the age rule: E2 and E2b both held **996,356 KiB (973 MiB)** from
the end of reading until t = 350.2 s, when `RemoveNotInUse (maxAge=120000000000 …)` freed
1,020,264,448 B, which is 129 s after the last read.

**What works:** `--vfs-handle-caching 0` is the flag that lets the size rule act during
playback; the poll interval only decides how soon after crossing the limit it acts. With both
(E2, E2b, two runs) the footprint stayed within 0.12 GiB of 2 GiB, over it for 4 s. A shorter
poll alone does **not** help: E4 at 5 s skipped all 28 tries; E3's single trim at 10 s was
luck of timing. Nothing in rclone makes the limit a hard one.

**Cost not measured here:** `--vfs-handle-caching` keeps rclone's downloader alive between
reads. With a local remote, reopening is free. With Google Drive or Dropbox under nfsmount,
setting it to 0 could mean a new ranged HTTP request after every gap in reading, which could
slow playback and use API quota. **Inferred, not tested** (no cloud account allowed). It is
also unknown whether the FUSE-T route has the same grace-period behaviour, since rclone there
sees the real open handle.

## Scenario F: what the mounted file says it uses on disk

Files: `B.samples.csv`, `C.samples.csv`, column `mount_st_blocks_kib` (`st_blocks × 512 / 1024`
from `stat` on the mounted file, which is what Finder's Get Info "on disk" is based on).

| When | Cache really held | Mounted file's `st_blocks` |
|---|---|---|
| Before any read (B, t = 0.2 s) | 0 | 5,242,880 KiB (5 GiB) |
| During and after the read (B, t = 32.2 s to 144.2 s) | 590,848 – 607,236 KiB | 5,242,880 KiB |
| After the cache was freed (B, t = 160.2 s to 352.2 s) | 0 | 5,242,880 KiB |
| C, whole run | 0 – 268,292 KiB | 5,242,880 KiB |

Through nfsmount the mounted file always reports its full size as allocated, so Get Info would
say "5.37 GB on disk" even when nothing is cached (Finder itself was not driven; that last step
is inferred from `st_blocks`). That space is **not** used on the Mac. The FUSE-T route may
report something else; it could not be tested here (no FUSE runtime may be installed).

## Round 2: cache modes that do not keep read data on disk

### Setup for G1–G7

- Same rig as above: `nfsmount`, remote `fdc:`, the same sparse 5 GiB source, 127.0.0.1, its own
  `--config`, `--cache-dir`, rc port and mount point per run. A second runner script spawns
  rclone, samples every 2 s (`du -sk` of the cache folder, `vfs/stats`, and the rclone
  process's resident memory from `ps -o rss`), runs the actions, then stops rclone with
  `core/quit`. Peak memory is also cross-checked with the OS's maximum resident size for the
  finished child (`children_maxrss_kib` in `<name>.events.jsonl`).
- Common flags F for every round-2 run, which are the shipped set with the real 15 min age:
  `--vfs-cache-max-size 2G --vfs-cache-min-free-space 5G --vfs-cache-max-age 15m
  --vfs-cache-poll-interval 30s --vfs-read-ahead 64M --buffer-size 16M --vfs-write-back 30s`.
  Only `--vfs-cache-mode` changes, plus the extras named per run.
- Every command line is in `<name>.cmd.txt`. Per-run reductions are in `round2-summary.txt`
  (full reads and write tests) and `G2-scrub-summary.txt` (jumps). rclone logs are in
  `<name>.rclone.log`. A copy of this version's help text is in
  `rclone-nfsmount-help-v1.76.0.txt`.
- G1, G3, G4, G5a, G5c, G6a and G6c ran at the same time, each with its own folders. The jump
  runs (G2*, G5b*, G6b*) ran **one at a time with nothing else running**, twice each, the second
  pass in reverse order (`-r2`). G7, G1F and G4F ran last; G1F overlapped G7 and G4F.

Example (G1):

```sh
rclone nfsmount fdc:$S/data $S/mnt-G1 --addr 127.0.0.1:0 --rc --rc-addr 127.0.0.1:53941 \
  --config $S/conf/rclone.conf --cache-dir $S/cache-G1 \
  --log-file <raw>/G1.rclone.log --log-level INFO --use-json-log \
  --vfs-cache-mode writes --vfs-cache-max-size 2G --vfs-cache-min-free-space 5G \
  --vfs-cache-max-age 15m --vfs-cache-poll-interval 30s --vfs-read-ahead 64M \
  --buffer-size 16M --vfs-write-back 30s
```

### What this version's help says about the modes

Checked in `rclone nfsmount --help` (v1.76.0) before running anything:

- **off**: "the cache will read directly from the remote and write directly to the remote
  without caching anything on disk". The help also lists what is not possible: "Files can't
  be opened for both read AND write", "Files opened for write can't be seeked", and "Existing
  files opened for write must have O_TRUNC set".
- **minimal**: "very similar to "off" except that files opened for read AND write will be
  buffered to disk".
- **writes**: "files opened for read only are still read directly from the remote, write only
  and read/write files are buffered to disk first. This mode should support all normal file
  system operations." Failed uploads are retried.
- **full**: reads are also "buffered to disk", into sparse files.
- **NFS on macOS**: "When using NFS mount on macOS, if you don't specify |--vfs-cache-mode| the
  mount point will be read-only."
- **Fingerprinting**: "`hash` is slow with the `local` and `sftp` backends as they have to read
  the entire file and hash it". `--vfs-fast-fingerprint` skips the hash. This explains the
  first-open stall under G2.

### G1: `writes` mode, whole 5 GiB file read start to end at 25 MB/s

Files: `G1.*`, plus `G1F.*` (the same read in full mode with flags F, for comparison).

| Measure | G1 `writes` | G1F `full` (shipped flags F) |
|---|---|---|
| Read completed | yes, 5,368,709,120 B in 214.8 s, no error or warning lines in the log | yes, 5,368,709,120 B in 214.8 s, no error lines |
| Peak disk footprint (`du` of cache) | **0 KiB in every one of 117 samples** | **3,581,952 KiB = 3.42 GiB** at t = 148 s |
| Peak rclone memory (RSS, sampled / OS maximum) | 102,720 / 102,768 KiB (≈ 100 MiB) | 105,456 / 105,520 KiB (≈ 103 MiB) |
| What rclone did on its polls | nothing to trim | t = 90 s and 120 s: `Grace period item skipped`; t = 150 s: `Item reset completed, freed 3732926464 bytes` |
| Cache after rclone quit | 0 KiB | **1,679,940 KiB = 1.60 GiB** still on disk (refilled after the trim; the 15 min age had not passed) |

G1F's single trim was timing luck, like E3 in round 1. Without it G1F would have grown to
5 GiB, like A. Right after that trim, `vfs/stats` reported `bytesUsed` = −16,777,216 for
15 consecutive samples (`G1F.samples.csv`, t = 150–178 s). That is another reason not to show
`bytesUsed` to the user as is.

### G2: jumps in `writes` mode, compared with full mode

Two patterns:

- **Scenario C's seek**: 50 MiB at offset 0, then 50 MiB at 60 %, both at 25 MB/s. Only
  in G2 and G2F.
- **Scrub**: 20 jumps on one open file to positions drawn with a fixed seed. Each position is
  rounded to 64 KiB, and the list is in `G2.scrub.jsonl`, field `pos`. After each jump the
  runner times the first 64 KiB `read()` (time to first byte, TTFB), then reads on to 8 MiB
  as fast as it can.

Every jump in every run returned all 8,388,608 bytes. The logs have no error lines.

| Run | Mode / extra flags | TTFB median / 90th pct / max (ms) | 8 MiB after a jump, median / max (ms) | Cache after the 20 jumps | Peak RSS |
|---|---|---|---|---|---|
| G2F | full, F | 0.8 / 4.9 / 6.6 | 25.2 / 31.0 | 1,697,088 KiB (1.62 GiB, includes the C seek's 251,900 KiB) | 461,248 KiB (450 MiB) |
| G2F-r2 | full, F | 1.4 / 4.4 / **8,714.2** (first jump) | 26.8 / 8,748.8 | 1,428,744 KiB (1.36 GiB) | 492,976 KiB (481 MiB) |
| G2F-ff | full, F + `--vfs-fast-fingerprint` | 2.0 / 5.2 / 6.8 | 26.6 / 52.1 | 1,428,744 KiB (1.36 GiB) | 488,208 KiB (477 MiB) |
| G2H | full, F + `--vfs-handle-caching 0 --vfs-cache-poll-interval 10s` | 1.8 / 10.8 / **8,672.7** (first jump) | 109.7 / 8,771.7 | 384,612 KiB (376 MiB) | 100,816 KiB (98 MiB) |
| G2H-r2 | same as G2H | 2.3 / 6.6 / **8,711.3** (first jump) | 109.3 / 8,840.0 | 361,412 KiB (353 MiB) | 101,424 KiB (99 MiB) |
| G2 | **writes**, F | 0.6 / 0.9 / 1.7 | 57.4 / 65.3 | **0** | 101,120 KiB (99 MiB) |
| G2-r2 | writes, F | 0.6 / 1.1 / 2.3 | 55.6 / 68.6 | **0** | 100,592 KiB (98 MiB) |
| G5b / G5b-r2 | minimal, F | 0.6 / 1.2 / 5.6 and 0.6 / 1.1 / 6.9 | 55.8 / 75.0 and 55.6 / 81.5 | 0 / 0 | 100,080 / 100,704 KiB |
| G6b / G6b-r2 | off, F | 0.7 / 1.1 / 3.3 and 0.6 / 0.8 / 3.0 | 55.4 / 64.2 and 52.8 / 62.3 | 0 / 0 | 99,568 / 100,032 KiB |

C's seek pattern:

- **G2, writes:** each 50 MiB read took 2.102 s, which is the throttle. The cache stayed at 0.
- **G2F, full:** the first read took **8.864 s**, the second 2.101 s, and the cache ended at
  251,900 KiB. That matches round 1's C (262 MiB).

What this shows:

- **First-open stall in full mode.** Without `--vfs-fast-fingerprint`, the first read of the
  5 GiB file waited **8.7 s** every time it was the run's first access (G2F-r2, G2H, G2H-r2,
  and G2F's first C read). The other modes did not wait.
  - With the flag the stall went away (G2F-ff, first jump 5.2 ms).
  - The cache's saved fingerprint confirms the cause: `G2F-r2.vfsMeta.json` holds
    `5368709120,<modtime>,aa0e3a018a6bbd0bd34824da287ad2ab` (size, time and MD5), and
    `G2F-ff.vfsMeta.json` holds size and time only.
  - This is the help's "hash is slow with the `local` … backends". It comes from using a local
    test remote. Drive and Dropbox report hashes in their listings, so this stall is **not
    expected there (inferred)**.
- **Without that stall, jumps were as quick or quicker with no read cache.**
  - TTFB was below 7 ms in every jump of every `writes` / `minimal` / `off` run (below 2.5 ms
    after the first jump). In full mode it was below 16 ms in every jump after the first.
  - Full mode delivered the next 8 MiB faster (≈ 26 ms against ≈ 55 ms). To do that it fetched
    and stored about 70 MiB of read-ahead per jump (1,428,744 KiB / 20 jumps). Turning handle
    caching off made full mode the slowest (≈ 110 ms).
- **Full mode with handle caching on used about 4.6 to 4.9 times the memory** when scrubbing
  (450–481 MiB against ≈ 100 MiB). That fits one live downloader, each with its own 16 MiB
  buffer, kept for each recent jump (**inferred** from `--vfs-handle-caching`'s help text, not
  traced).
- **The cost of smoothness on a real cloud drive is not in these numbers.** With a local folder
  as the "cloud", a jump costs microseconds. On Drive or Dropbox each jump becomes a new
  ranged HTTP request in every mode, probably 100–300 ms (**inferred, not measured**).
  - Full mode's read-ahead helps only when playback continues past the jump or comes back to a
    range already fetched.
  - `writes` mode keeps up to `--buffer-size` (16 MiB) ahead in memory but refetches anything
    seen before.

### G3: `writes` mode, the write path the owner cares about

Files: `G3.*`, `round2-summary.txt`. All inside the mounted folder `w-G3/`.

| Step | Result | Cache `du` |
|---|---|---|
| `mkdir FolderA` | ok | 0 |
| `mkdir FolderA/Nested` | ok | 0 |
| `cp` a 200 MiB random file (209,715,200 B) into `FolderA/` | ok in 3.591 s | 213,124 KiB right after |
| `cp` a 260 B file into `FolderA/Nested/` | ok | 213,132 KiB |
| Both files in the backing folder with matching SHA-256 (`84e4f8f7ffb2831b…`, `d9d06f15083f4c39…`); folders present | **yes, 31.4 s after the copies** (write-back 30 s) | 213,132 KiB |
| 5 s after the upload | | **213,132 KiB (208 MiB) still held** |
| After rclone quit | | 213,132 KiB still on disk |

`cp` exited with status 1 on both copies only because it "could not copy extended attributes
… Operation not permitted". The data copied in full, as the SHA-256 shows. The same happens in
full mode (G7). Finder's own copy, which also writes extended attributes, was not tried.

After uploading, the copied file stays in the cache like any cached file. It goes when the age
rule (15 min) or the size rule removes it. The age rule was proven in full mode in round 1;
that it works the same in `writes` mode is **inferred**, because this run quit first.

### G4: `writes` mode, read-write opens, append and rename over a file

Files: `G4.*`, plus `G4F.*` (the same steps in full mode). The backing test files were created
before mounting: a sparse 1 GiB file, a 200 MiB file, a 14,000 B text file, and small files
for the rename and partial-write steps. "Checked" below means the backing folder was read
directly after the write-back delay.

| Step | G4 `writes` | G4F `full` |
|---|---|---|
| Open the 1 GiB file `O_RDWR`, read 1 MiB, close | ok; cache **0** | ok; cache 67,584 KiB (the read range plus read-ahead) |
| Open it `O_RDWR`, write 4 KiB at 512 MiB, close | ok; cache **1,048,580 KiB = the whole 1 GiB file** | ok; cache 1,048,580 KiB, the same |
| Checked | the write is there after 32.2 s, size unchanged | after 32.2 s, the same |
| Append 9 B to the 14,000 B file | ok; checked after 30.2 s: 14,009 B | ok; 30.2 s, 14,009 B |
| Append 5 B to the 200 MiB file | ok; cache +200 MiB to 1,253,408 KiB (whole file) | ok; the same, 1,253,408 KiB |
| Checked | 209,715,205 B after 31.5 s | after 30.7 s |
| `rename` a file over an existing one | ok; at once the target has the new content and the source is gone | the same |
| Open `O_WRONLY` without `O_TRUNC`, write 2 B at offset 4 | ok; checked after 30.2 s: `0123XY6789…` (the rest kept) | the same |
| Cache at the end / after quit | 1,253,416 KiB / 1,253,416 KiB | 1,253,416 KiB / 1,253,416 KiB |
| Peak RSS | 99,616 KiB | 120,944 KiB |

What this shows:

- **Reads stay read-only on this route.** The `O_RDWR` open that only read cached nothing in
  `writes` mode. NFS has no open call, so rclone only sees a read (G7 confirms the reads arrive
  as `O_RDONLY`).
- **Changing any part of an existing file brings in the whole file.** That was 1 GiB for a
  4 KiB write, and 200 MiB for a 5-byte append, **in both modes**. In full mode the rest of the
  file is fetched because the whole file must be uploaded again. So `writes` mode is no worse
  than full mode here, but neither keeps edits to big files small.
- A side effect of the test: the sparse 1 GiB backing file became fully allocated after the
  write was uploaded (1,061,884 KiB). Only the scratch folder was involved.

### G5: `minimal` mode

Files: `G5a.*` (full read), `G5b.*` and `G5b-r2.*` (scrub), `G5c.*` (G3's and G4's steps in one
run).

| Measure | Result |
|---|---|
| Full 5 GiB read (G5a) | ok in 214.8 s; cache **0** throughout; peak RSS 103,008 KiB; no error lines |
| Scrub (G5b, G5b-r2) | in the G2 table: same as `writes` |
| Folders and copies (G5c) | all ok; 200 MiB copy 3.489 s; both files identical in the backing folder after 30.3 s; cache 213,740 KiB |
| `O_RDWR` read-only use / 4 KiB write into the 1 GiB file / 5 B append to 200 MiB | cache unchanged / **+1 GiB (whole file)** / **+200 MiB (whole file)**, all checked correct in the backing folder |
| Rename over a file; `O_WRONLY` partial write | ok; ok (`0123XY6789…`) |
| Cache at end / after quit | 1,467,156 KiB / 1,467,156 KiB |

On this route `minimal` behaved exactly like `writes` in every step we measured. The help says
`minimal` cannot seek in a file opened write-only and ignores `O_APPEND`. Yet the append and
the partial `O_WRONLY` write worked. G7 shows why: on this route, the opens that write data
arrive as `O_RDWR` (the only write-only open in G7 was `cp`'s `O_WRONLY|O_EXCL` create
probe), and `minimal` buffers those. So `minimal` has no measured advantage over
`writes`, and it carries the help's extra restrictions if rclone ever opens a file write-only.

### G6: `off` mode, the floor

Files: `G6a.*` (full read), `G6b.*` and `G6b-r2.*` (scrub), `G6c.*` (write steps).

| Measure | Result |
|---|---|
| Full 5 GiB read (G6a) | ok in 214.8 s; cache 0; peak RSS 101,472 KiB |
| Scrub (G6b, G6b-r2) | in the G2 table: same as `writes` |
| rclone log at start | warning `NFS writes don't work without a cache, the filesystem will be served read-only` |
| `mkdir FolderA` | **fails**: `EACCES` (Permission denied) |
| `mkdir FolderA/Nested`, both `cp` | fail (`ENOENT` / "No such file or directory", because the parent was never made) |
| `O_RDWR` open, both appends, rename over a file, `O_WRONLY` write | **all fail with `EACCES`** |
| Backing folder afterwards | unchanged (14,000 B text file, `012345678901`, 1 GiB file still 16 KiB allocated) |
| Peak RSS | 62,272 KiB in the write run |

**In `off` mode on this route every write fails, not only some of them**, because rclone
serves the NFS share read-only. It reads exactly like `writes`, with no disk gain. It cannot
be the default for a drive the owner copies files into.

### G7: how macOS tools open files on this route

Files: `G7b.*` and `G7b.open-flags-by-command.txt`, plus the thumbnails in `G7b-thumbs/`.

- **Setup.** The mount was in full mode with flags F and `--log-level DEBUG`. Each command ran
  on its own copy of a 64×64 PNG (7,858 B) or a 3 s H.264 MP4 (17,281 B). The MP4 was made
  with an ffmpeg already on the machine; nothing was installed.
- **Attribution.** Before and after each command the runner sent rc `rc/noop` with a marker,
  so the debug log shows which `OpenFile: flags=…` lines belong to which command. An earlier
  attempt, `G7.*`, used timestamps only, gave an ambiguous attribution and is not used.
- **No GUI.** `qlmanage -t` (make a thumbnail, then exit) was used instead of `qlmanage -p`,
  which opens a preview window that stays. Every command exited 0. No `qlmanage` process
  was left, and every Quick Look service process running afterwards had started hours or days
  before the test (`G7b.quicklook-processes-after.txt`).

| Command (path inside the mount) | Opens that reached rclone |
|---|---|
| `mdls mdls-test.png` | **none** (served from file attributes) |
| `sips -g all sips-test.png` | 1 × `O_RDONLY` |
| `qlmanage -t -s 256 … qlmanage-test.png` | 1 × `O_RDONLY` |
| `mdls mdls-test.mp4` | none |
| `qlmanage -t -s 256 … qlmanage-test.mp4` | 5 × `O_RDONLY` |
| `cp small.txt` into the mount | 13 opens: `small.txt` as `O_WRONLY\|O_EXCL`, `O_RDWR\|O_CREATE\|O_TRUNC` and `O_RDWR`; plus `._small.txt` (`O_RDWR\|O_CREATE\|O_TRUNC`), the AppleDouble file macOS writes for extended attributes on NFS |

So on the NFS route, previews, thumbnails and metadata reads arrive read-only. `writes` mode
therefore streams them without touching disk (G1, G2). Writes arrive mostly as `O_RDWR`, which both
`minimal` and `writes` buffer to disk, as they must. **These are NFS-route results.** The
architecture notes say the FUSE-T FSKit backend opens every file read+write (§4.2). If so,
`writes` mode there would download every opened file whole, including a played video, before
use. That is far worse than full mode. **Not tested; inferred from the architecture notes.**
The same probe must be repeated on FUSE-T.

## What could not be tested

| Item | Why |
|---|---|
| FUSE-T FSKit route (c1), the shipped default | no FUSE runtime may be installed. Its open/close handling differs from NFS, so A's "freed before close" and E's grace-period race may not carry over. Above all, if it opens every file read+write, `writes` / `minimal` would buffer whole files (G7) |
| A real cloud remote (Drive, Dropbox) | no cloud accounts. Unknown: the throughput cost of `--vfs-handle-caching 0`; jump latency and refetch cost of `writes` mode, where nothing read is kept; whether the full-mode first-open stall (G2) is really absent |
| Finder copy and Finder preview | Finder was not driven; `cp` and `qlmanage -t` stood in for them (G3, G7) |
| The shipped 15-minute age | the test used 2 min to finish. The 15-min timing is inferred from B and C: freed at about age + up to one poll interval after the last read |
| Disk nearly full (`--vfs-cache-min-free-space 5G` acting) | about 145 GB was free, so this rule never triggered |
| Real video players | they may read ahead, seek back, or keep files open differently from the throttled reader |
| Repeatability | round 1: one run per configuration, except E2 (E2 + E2b) and C (C + C2). Trimming is timing-dependent (E3 vs E4, G1F), so exact numbers will vary. Round 2: the jump runs ran twice each; the full reads and write tests once each |
| Finder's Get Info | Finder was not driven; F reports `stat` only |

## Recommendation: the default cache mode and flags on this route (nfsmount)

Three candidates, all with flags F (2G limit, 5G minimum free, 15 min age, 64M read-ahead,
16M buffer, 30 s write-back). Every figure is measured on this route with a local remote
unless it is marked otherwise.

| | 1. Full mode as now | 2. Full mode + `--vfs-handle-caching 0 --vfs-cache-poll-interval 10s` | 3. `--vfs-cache-mode writes` |
|---|---|---|---|
| Peak disk for a full play of a 5 GiB file | **5.00 GiB** (A). 3.42 GiB in G1F, only because one trim landed by luck. 1.60 GiB was still on disk when that run ended | **2.11–2.12 GiB** (E2, E2b, round 1, run with a 2 min age; age does not affect the peak) | **0 KiB** (G1) |
| Disk left after 20 scrub jumps (8 MiB read at each) | 1.36–1.62 GiB (G2F, G2F-r2) | 353–376 MiB (G2H, G2H-r2) | 0 (G2, G2-r2) |
| Time to first byte after a jump, median / worst (excluding the first-open stall) | 0.8–1.4 ms / 6.6 ms | 1.8–2.3 ms / 15.3 ms | 0.6 ms / 2.3 ms |
| Time to 8 MiB after a jump, median | ≈ 25–27 ms | ≈ 110 ms | ≈ 56 ms |
| First access to a big file, local remote | 8.7 s stall for the MD5 fingerprint, removed by `--vfs-fast-fingerprint` (G2) | the same 8.7 s stall (G2H) | none |
| rclone memory, full play / scrub | ≈ 103 MiB / **450–481 MiB** | not sampled in the full play / ≈ 98–99 MiB | ≈ 100 MiB / ≈ 98–99 MiB |
| Folder creation, copies, append, rename, partial writes | all work (G4F, G7) | **not run with these flags**; same write code as candidate 1, so expected to work (**inferred**) | all work; copies identical after ≈ 31 s (G3, G4) |
| Disk cost of writing | the copied file until it ages out; a whole file for any change to it (G4F) | the same (**inferred** from G4F) | the same: 208 MiB for a 200 MB copy; 1 GiB for a 4 KiB change to a 1 GiB file (G3, G4) |
| Main risks | R4 not met while a big file plays; the limit is soft | limit still soft (it overshot by 0.12 GiB); on a cloud drive every gap in reading may need a new download (**not measured**) | nothing read is kept, so rewatching or seeking back fetches again from the cloud (**cost not measured**); depends on reads arriving read-only, true here (G7) and **possibly false on FUSE-T** |

`minimal` behaved the same as `writes` in every measurement (G5), but it has more
restrictions in the help, so it is not a separate candidate. `off` serves the drive read-only
on this route (G6), so it is not a candidate either.

### Recommendation

> **Superseded on 2026-11-28 by `docs/research/12-read-performance-built-in-mode.md`, section 6
> ("Measured outcome").** This recommendation was measured on a local folder with no delay. Against a
> stand-in with a cloud drive's first-byte delay, `writes` mode turned every 32 KiB NFS read into a new
> download (15.8 s for a 200 KiB file). Route a now ships `--vfs-cache-mode full --vfs-cache-max-age 30s
> --buffer-size 0`. The text below is kept as it was written.

**On the nfsmount route, make `--vfs-cache-mode writes` the default, with the other flags F
unchanged.**

- It is the only candidate that meets R4's "almost no disk while a big file plays": 0 KiB for a
  5 GiB play and 0 after scrubbing (G1, G2).
- It keeps every write operation the owner needs (G3, G4).
- On this rig it was as quick as full mode or quicker to the first byte after a jump.
- What remains on disk is only data being written. It is bounded by the same limit and age
  rules (**inferred**: the age rule was proven in full mode only).

Changes this implies:

- **The architecture's settings section (decision 07 D4, citing §4.2)** says `MountCommandBuilder`
  always emits `--vfs-cache-mode full`.
  This recommendation makes the mode depend on the route: `writes` for `nfsmount`, `full`
  everywhere else until the FUSE-T checks below are done. That is a design change for the
  manager. Nothing in the code was changed here.
- **R4's honest limits** should then say: "a file you copy in, or change, uses its full size on
  disk until it is uploaded and ages out; playing or previewing a file uses none."
- If full mode stays on any route, keep the round-1 items:
  - call the limit soft (A);
  - add `--vfs-handle-caching 0 --vfs-cache-poll-interval 10s` only after the cloud check;
  - add `--vfs-fast-fingerprint` only if a local or sftp remote is ever offered (G2). It is not
    needed for Drive or Dropbox (**inferred** from the help text).

### Rules that stay the same whatever the mode

- **Age `--vfs-cache-max-age 15m`.** Under the limit, a cached file goes at the first poll after
  the age has passed since its last read (B 122 s, C 132 s, E2 129 s for a 2 min age). For
  15 min that is inferred to be about 15 minutes plus up to one poll. The old 720h left the
  whole file behind (D).
- **Minimum free space `--vfs-cache-min-free-space 5G`.** Not exercised here (inferred to
  follow the same trim-on-poll rule).
- **The app's cache figure should come from the folder's allocated size (`du`-style), not
  `bytesUsed`.**
  - `bytesUsed` changes only on each poll (A: 4.81 GiB reported while 5.00 GiB was on disk).
  - It even read −16,777,216 for about 30 s after a trim (G1F).
  - The mounted file's own size says nothing (F).
- **Quitting rclone does not empty the cache.** That held in every mode that cached anything:
  C2 262 MiB, D 5 GiB, G1F 1.60 GiB, G3 208 MiB, G4 1.20 GiB. R4's "given back soon after
  use" therefore needs the age rule to run while mounted, or CacheJanitor to clear clean cache
  on eject or quit. That is a design decision for the manager.

### What must still be checked before shipping

**On the FUSE-T route (c1, the shipped default; c1n), which could not be run here:**

1. **Repeat G7 with rclone at debug level.** Do previews, thumbnails, `sips` and playback
   arrive as `O_RDONLY` or `O_RDWR`? If FSKit opens every file read+write (architecture §4.2),
   `writes` mode would download each opened file whole. That would put the whole 5 GiB on disk
   before playback, and **`writes` must then not be used on that route**.
2. If they arrive read-only, **repeat G1 and G3** there: peak disk for a full play, and folder
   creation and copies with SHA-256 checks.
3. Repeat A and E2 to see whether the grace-period race and the "freed before close" behaviour
   exist when rclone sees real open and close calls.

**On a real cloud account (Drive and Dropbox, part of R4's manual check and M-3):**

1. **Play a large video in `writes` mode** on the nfsmount route and scrub through it. Watch
   for stalls, and record time to first frame after a jump against full mode. Here a jump costs
   microseconds; there it is an HTTP range request.
2. **Count API requests or bytes downloaded for one rewatch** in `writes` mode, which refetches
   everything, against full mode, which reuses its cache.
3. Measure candidate 2's cost: playback smoothness and request count with
   `--vfs-handle-caching 0`.
4. Confirm that the first-open fingerprint stall seen with the local remote (G2) does not
   happen on Drive or Dropbox.
5. Confirm uploads of a copied folder tree, and that the cache empties when the copy ages out
   in `writes` mode.
