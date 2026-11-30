# 06 — rclone probe: verified behaviour of the official binary

Date: 2026-11-27. Author: worker-3. Machine: macOS 27.0 (Darwin 27.0.0, arm64), no FUSE runtime installed.

This file records what the official rclone binary actually did when we ran it on this Mac. It
backs the subprocess-driving design in `05-mount-options.md` §2(e) and §4. Each claim below
cites a raw capture under `.re/rclone-probe/`. That directory is git-ignored and local only, per
`docs/CLEAN-ROOM.md` rule 8. Paths in the captures use the session scratchpad; below it is
written `$S`. Anything we did not observe is marked **UNVERIFIED**, with the reason.

All runs used **only** the local backend (an `alias` remote over a scratch folder), bound to
127.0.0.1, with no sudo, no FUSE runtime, no cloud account and no remote holding credentials.

---

## 1. Binary: download, verification, signature

| Item | Verified value | Capture |
|---|---|---|
| Current stable (`downloads.rclone.org/version.txt`) | `rclone v1.76.0` | `01-version.txt` |
| Artifact | `https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-osx-arm64.zip` | `01-download-verify.txt` |
| Zip SHA-256 (ours = `SHA256SUMS`) | `e72dc90b70f4947a7b72b61bde4a4fbba5777b2874fb448951ffdde67ebd0ab7`. `shasum -a 256 -c` → `OK` | `01-download-verify.txt` |
| `SHA256SUMS` PGP signature | `Good signature` from key `FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA` (rclone's release key from `rclone.org/KEYS`, imported into a throwaway keyring). The key is not certified in our web of trust, as expected for a fresh keyring | `01b-pgp-verify.txt` |
| Binary SHA-256 | `da7c43d491e41966f4af7f5f4ac34f7dac2c8866e3675393ef0316ebc57ccd42` | `01-download-verify.txt` |
| `codesign -dv` | `Identifier=a.out`, `flags=0x20002(adhoc,linker-signed)`, `Signature=adhoc`, `TeamIdentifier=not set` | `01-download-verify.txt` |
| `spctl -a -vv -t exec` | `rejected` (exit 3): not notarized and not Developer ID signed | `01-download-verify.txt` |
| xattrs after `curl` + `unzip` | only `com.apple.provenance`, no `com.apple.quarantine`, and it ran without a Gatekeeper prompt | `01-download-verify.txt` |
| `rclone version` | `go1.27.3`, `go/linking: dynamic`, **`go/tags: cmount`** | `01-download-verify.txt` |

Installed at `.tools/rclone/rclone-v1.76.0-osx-arm64/rclone`. `.tools/` was added to `.gitignore`.

**Design consequence:** the binary is only ad-hoc signed and `spctl` rejects it. If FlashDrive
downloads rclone itself with `URLSession`, the file gets no quarantine flag and runs as-is. If
the user downloads it in a browser, it will be quarantined. The SHA-256 + PGP check above is the
integrity gate the app should repeat for any binary it fetches. Whether a browser-quarantined
copy is blocked when spawned from our app is **UNVERIFIED**: we fetched with curl, which adds no
quarantine.

## 2. Mount commands in this build

Captures: `02-mount-commands.txt`, `02-help-*.txt`, `02-planned-flags.txt`.

| Command | Present? | Note |
|---|---|---|
| `rclone mount` | yes | FUSE mount via cgofuse. `cmount` is an **alias** (`Aliases: mount, cmount`) |
| `rclone cmount` | yes (alias of `mount`) | |
| `rclone nfsmount` | yes | built-in NFS server + macOS `mount_nfs`; no third-party runtime |
| `rclone mount2` | **no** (`unknown command`, exit 2) | Linux-only |
| rc `mount/types` | `["cmount","nfsmount"]` | see §3. **nfsmount can be started over rc** |

`rclone mount` with no FUSE installed fails at once. It exits 1 with the `critical` line
`Fatal error: failed to mount FUSE fs: mount stopped before calling Init: mount failed: cgofuse: cannot find FUSE`
(`05-fatal-fuse-mount-no-runtime.*`). That message is the signal for "FUSE-T/macFUSE missing".

Flags we plan to use, as this build's `--help` describes them (verbatim descriptions are in `02-planned-flags.txt`):

| Flag | Default | Meaning (our words) |
|---|---|---|
| `--vfs-cache-mode off\|minimal\|writes\|full` | off | `full` gives a sparse, range-aware on-disk cache |
| `--vfs-cache-max-size` | off | cap on total cache size |
| `--vfs-cache-max-age` | 1h | evict entries not accessed for this long |
| `--vfs-write-back` | 5s | delay after last use before a written file is uploaded |
| `--vfs-read-ahead` | 0 | extra read-ahead beyond `--buffer-size` (full mode) |
| `--buffer-size` | 16Mi | in-memory read buffer per open file |
| `--dir-cache-time` | 5m | how long directory listings are cached |
| `--poll-interval` | 1m | remote change polling (only on remotes that support it) |
| `--attr-timeout` | 1s | kernel attribute cache time |
| `--volname` | — | volume name (macOS/Windows) |
| `--addr` (nfsmount) | none documented | NFS server bind address; we always pass `127.0.0.1:0` |
| `--nfs-cache-type memory\|disk\|symlink` | memory | NFS handle cache |
| `--noappledouble` | true | documented as "OSX only", but `._*` files still reached the backend under nfsmount (§6) |
| `--daemon`, `--daemon-wait` | off / 5s | background mode (not tested) |
| `--rc`, `--rc-addr`, `--rc-user`, `--rc-pass` | `--rc-addr` default `localhost:5572` | remote-control server |
| `--use-json-log`, `--log-level`, `--log-file` | NOTICE | structured logging |
| `--config`, `--cache-dir` | `~/.config/rclone/rclone.conf`, `~/Library/Caches/rclone` | **always pass both explicitly** (§6) |
| `--sudo` (nfsmount) | off | exists; we never use it |

## 3. rc API over `rclone rcd`

### 3.1 Verified command line

```sh
rclone rcd --rc-addr 127.0.0.1:<free-port> --rc-user fdprobe --rc-pass <random> \
  --config $S/conf/rclone.conf --cache-dir $S/cache --use-json-log --log-level INFO
```

Every call is an HTTP **POST** with a JSON body and HTTP Basic auth:

```sh
curl -sS -i -u fdprobe:<pass> -H 'Content-Type: application/json' -X POST -d '<json>' \
  http://127.0.0.1:<port>/<method>
```

Each capture in `03-rc/<name>.txt` starts with the command actually run (password masked),
followed by the full HTTP response with headers. The real port of the rcd run was 60388.

### 3.2 Envelope

| Aspect | Observed |
|---|---|
| Success | `200`, `Content-Type: application/json`, header `X-Rclone-Jobid: <n>`, `Server: rclone/v1.76.0`; body is the method's object (tab-indented) |
| Error (any method error) | JSON `{"error": str, "input": <echo of request>, "path": "<method>", "status": int}` with the same HTTP status |
| Status codes seen | 400 bad/missing input, 404 unknown method or missing path, 500 everything else (bad remote, no VFS, "mount not found") |
| Wrong password / no credentials | `401`, `Content-Type: text/plain`, `Www-Authenticate: Basic realm=""`, body `401 Unauthorized` (**not JSON**) |
| `GET` instead of POST | `404`, body `Not Found` (text) |
| Large responses | `rc/list` came back `Transfer-Encoding: chunked` |

Error samples (`03-rc/err-*.txt`):

```json
{"error": "couldn't find method \"core/nosuch\"", "input": {}, "path": "core/nosuch", "status": 404}
{"error": "Didn't find key \"remote\" in input", "input": {"fs": "probe:"}, "path": "operations/list", "status": 400}
{"error": "didn't find section in config file (\"nosuchremote\")", "input": {"fs": "nosuchremote:", "remote": ""}, "path": "operations/list", "status": 500}
{"error": "error in ListJSON: directory not found", "input": {"fs": "probe:", "remote": "does/not/exist"}, "path": "operations/list", "status": 404}
{"error": "failed to read input JSON: invalid character 'n' looking for beginning of object key string", "input": {}, "path": "rc/noop", "status": 400}
```

### 3.3 Methods called, with response shapes

| Method | Input we sent | Response shape (keys → type) | Capture |
|---|---|---|---|
| `rc/noop` | `{"probe":"hello","n":1}` | echoes the input | `rc-noop.txt` |
| `core/version` | `{}` | `version` str, `decomposed` [int,int,int], `isGit` bool, `isBeta` bool, `os`, `arch`, `goVersion`, `linking`, `goTags`, `osVersion`, `osKernel`, `osArch` str | `core-version.txt` |
| `core/stats` | `{}` | `bytes`, `checks`, `deletes`, `deletedDirs`, `errors`, `listed`, `renames`, `transfers`, `totalBytes`, `totalChecks`, `totalTransfers`, `serverSide*` int; `elapsedTime`, `transferTime`, `speed` float; `eta` int\|null; `fatalError`, `retryError` bool. `transferring`/`checking` arrays appear only while active | `core-stats.txt`, `nfs1-core-stats-after-write.txt` |
| `config/listremotes` | `{}` | `remotes` [str] (empty → `[]`) | `config-listremotes*.txt` |
| `config/create` | `{"name":"probe","type":"alias","parameters":{"remote":"$S/data"}}` | `{}`; writes straight into the `--config` file | `config-create.txt` |
| `config/create` (local) | `{"name":"probelocal","type":"local","parameters":{}}` | `{}` | `config-create-local.txt` |
| `config/get` | `{"name":"probe"}` | the remote's key/values, e.g. `{"remote": "...", "type": "alias"}` | `config-get.txt` |
| `operations/list` | `{"fs":"probe:","remote":""}` (optionally `"opt":{"recurse":true}`) | `list` [ {`Path`, `Name` str, `Size` int, `MimeType` str, `ModTime` RFC3339-nano str, `IsDir` bool} ] | `operations-list*.txt` |
| `operations/about` | `{"fs":"probe:"}` | `total`, `used`, `free` int (local: the host disk) | `operations-about.txt` |
| `operations/fsinfo` | `{"fs":"probe:"}` | `Name`, `Root`, `String` str; `Precision` int (ns); `Hashes` [str]; `Features` {name→bool} (52 keys, e.g. `About`, `ChangeNotify`, `PutStream`, `CaseInsensitive`); `MetadataInfo` | `operations-fsinfo.txt` |
| `mount/types` | `{}` | `mountTypes` [str] = `["cmount","nfsmount"]` | `mount-types.txt` |
| `mount/listmounts` | `{}` | `mountPoints` [ {`Fs`, `MountPoint`, `MountedOn` str} ] | `mount-listmounts.txt`, `rcmount-mount-listmounts.txt` |
| `mount/mount` | `{"fs":"probe:","mountPoint":"$S/mnt/rc","mountType":"nfsmount","vfsOpt":{"CacheMode":"full"},"mountOpt":{"VolumeName":"fdprobe-rc"}}` | `{"mountPoint": "<path>"}`; mounted with no sudo | `mount-mount-nfsmount.txt` |
| `mount/unmount` | `{"mountPoint":"..."}` | `{}` on success; 500 `"mount not found"` for a CLI-started mount | `rcmount-mount-unmount.txt`, `nfs1-mount-unmount.txt` |
| `vfs/list` | `{}` | `vfses` [str]; each name is the **resolved backend root path**, not `probe:` | `vfs-list.txt`, `rcmount-vfs-list.txt` |
| `vfs/stats` | `{}` or `{"fs":"probe:"}` | `fs` str, `inUse` int, `metadataCache` {`dirs`,`files`}, `diskCache` {`bytesUsed`, `erroredFiles`, `files`, `hashType` int, `outOfSpace` bool, `path`, `pathMeta` str, `uploadsInProgress`, `uploadsQueued` int}, `opt` {VFS options; durations are **int nanoseconds**, `CacheMode` is an **int** (3 = full)} | `rcmount-vfs-stats.txt`, `nfs1-vfs-stats-*.txt` |
| `vfs/refresh` | `{"recursive":"true"}` / `{"dir":"sub"}` | `result` {dir → `"OK"`}; root is the key `""` | `rcmount-vfs-refresh-str.txt`, `rcmount-vfs-refresh-dir.txt` |
| `vfs/forget` | `{}` / `{"file":"hello.txt"}` | `forgotten` [str] | `rcmount-vfs-forget*.txt` |
| `vfs/queue` | `{}` | `queue` [ {`name` str, `id` int, `size` int, `expiry` float s, `tries` int, `delay` float s, `uploading` bool} ] | `drain-vfs-queue.json` |
| `vfs/queue-set-expiry` | `{"id":1,"expiry":-1e9}` | `{}`; the item uploads at once | `04-drain.txt` |
| `rc/list` | `{}` | `commands` [ {`Path`, `Title`, `Help` str, `NoAuth`, `NeedsRequest`, `NeedsResponse` bool} ]; 97 commands | `rc-list.txt` |
| `core/quit` | `{"exitCode":N}` | `{}`; the process exits with N after ~1.3–1.7 s | `core-quit.txt`, `05-rcd-exitcodes.txt` |

`vfs/*` with no VFS active returns 500 `no VFS active and "fs" parameter not supplied`.
`vfs/stats` with `fs` set to an alias when no VFS is up returns 500 `no VFS found with name "<resolved path>"`.
With exactly one VFS active, calling with no `fs` works. With several, pass `fs`. Both
`"probe:"` and the resolved path matched the same VFS (`rcmount-vfs-stats-fs-alias.txt`,
`rcmount-vfs-stats-fs-path.txt`).

Trimmed samples:

```json
// mount/listmounts (rc-started nfsmount)
{"mountPoints": [{"Fs": "$S/data", "MountPoint": "$S/mnt/rc", "MountedOn": "2026-11-27T13:25:55.132405+05:30"}]}
// vfs/stats at the end of the CLI nfsmount session (nfs1-vfs-stats-final.txt), fields trimmed
{"diskCache": {"bytesUsed": 144703488, "erroredFiles": 0, "files": 9, "outOfSpace": false,
  "uploadsInProgress": 0, "uploadsQueued": 0, "path": "$S/cache-cli/vfs/local/..."},
 "fs": "$S/data", "inUse": 1, "metadataCache": {"dirs": 2, "files": 3},
 "opt": {"CacheMode": 3, "WriteBack": 5000000000, "DirCacheTime": 300000000000, "CacheMaxSize": -1, "ReadAhead": 0}}
// vfs/queue with one pending upload
{"queue": [{"name": "first20.bin", "id": 1, "size": 20971520, "expiry": 59.986160333, "tries": 0, "delay": 60, "uploading": false}]}
```

## 4. Real mount: `rclone nfsmount` with no third-party runtime

### 4.1 Verified command line (this is what we recommend spawning)

```sh
rclone nfsmount probe: $S/mnt/cli \
  --addr 127.0.0.1:0 --vfs-cache-mode full --volname fdprobe \
  --rc --rc-addr 127.0.0.1:<free-port> --rc-user fdprobe --rc-pass <random> \
  --config $S/conf/rclone.conf --cache-dir $S/cache-cli --use-json-log --log-level INFO
```

Result: **it mounted with no sudo, no FUSE and no prompt** (`mount` shows
`localhost:/ on $S/mnt/cli (nfs, nodev, nosuid, mounted by <user>)`). `lsof` shows exactly two
listeners, both on `127.0.0.1`: the rc port and the NFS port (`04-nfs1-listen.txt`). At DEBUG,
rclone shows the command it runs: `mount -o port=<p> -o mountport=<p> -o tcp localhost:/ <mnt>`
(`05-log-signals-term_idle-filtered.jsonl`).

### 4.2 IO checks (`04-nfs1-*.txt`)

| Check | Result |
|---|---|
| Directory listing (`ls -la`, root and `sub/`) | correct names and sizes; directory sizes show as 0; owner is the mounting user |
| Byte-range read: 1 MiB at offset 20 MiB of a 50 MiB random file | bytes **match** the source (sha256 prefix `d3c1666a75954006`), 0.093 s |
| Sparse cache after that range read | cache file is 52,428,800 bytes logical but only **2,044 KiB on disk**, so `full` mode fetches only what was read |
| `cat` the whole 50 MiB | 0.12 s |
| `cp` 4 MiB in and out, then `cmp` | round-trip identical; 0.07 s in, 0.04 s out |
| 20 MiB writes (`cp`, a single `write()`, 1 MiB chunks) | 0.20–0.43 s each, in 5 runs (`04-nfs1-write-isolate.txt`, `04-nfs1-write-with-polling.txt`, `04-drain.txt`) |
| Write lands in backend | yes, about `--vfs-write-back` after close; hash matches (`04-nfs1-write-followup.txt`) |
| `vfs/stats` during IO | `uploadsQueued` goes 0→1 (or 2, counting the `._` sidecar) while waiting for write-back, then back to 0; `bytesUsed` only updated on the cache poll (it read 0 right after a read) |
| Unmount via rc | works for an **rc-started** mount (`mount/unmount` → `{}`, gone from `mount`). Does **not** work for a CLI-started one (500 `mount not found`); for those use `core/quit` |
| Clean exit | `core/quit` → mount gone, log notice `Unmounted rclone mount`, process gone in 1.42 s (`04-nfs1-core-quit.txt`) |

One anomaly: the **first** 20 MiB write on the first mount took **46.6 s** (~420 KB/s). The
write-back timer fired *during* that write and uploaded a 0-byte `written20.bin`. When the
write finished, it replaced that with the full file (`Copied (replaced existing)`, 20971520
bytes, hash OK) (`04-nfs1-write.txt`, `05-nfs1.stderr.log`). Five later 20 MiB writes took
0.20–0.43 s, including the first write on a brand-new mount at DEBUG level. The cause is
**UNVERIFIED**: it did not reproduce. Treat nfsmount write latency as occasionally very bad,
which matches the slow-path reports cited in 05 §2(a).

### 4.3 Timings (8 nfsmount starts and 5 rcd starts, measured by a parent process polling every 5–10 ms)

| Milestone | Range observed | Source |
|---|---|---|
| process start → rc answers `rc/noop` | **32–55 ms** | `05-*.launch.json`, `05-*.result.json`, `05-rcd-exitcodes.txt` |
| process start → mount visible in the mount table | **79–102 ms** | same |
| SIGTERM / SIGINT → process exit, mount gone | 0.18 s | `05-term_idle`, `05-int_idle` |
| `core/quit` → process exit | 1.27–1.67 s | `04-nfs1-core-quit.txt`, `05-quit_pending`, `05-rcd-exitcodes.txt` |

### 4.4 Signals, exit codes and pending writes

| Scenario (nfsmount unless noted) | Exit code | Mount after exit | Pending upload | Capture |
|---|---|---|---|---|
| SIGTERM, idle | **143** | gone | — | `05-term_idle.result.json` |
| SIGINT, idle | **130** | gone | — | `05-int_idle.result.json` |
| SIGTERM, 4 MiB file written & closed, `--vfs-write-back 10s` | 143 (after 0.18 s) | gone | **NOT uploaded**; still only in the VFS cache | `05-term_pending.result.json` |
| SIGINT, same | 130 | gone | **NOT uploaded** | `05-int_pending.result.json` |
| `core/quit`, same | 0 (after 1.66 s) | gone | **NOT uploaded** | `05-quit_pending.result.json` |
| Restart with the **same `--cache-dir`** | — | — | uploaded on restart, about write-back time after start (startup log: `to upload 1`) | `05-restart.stderr.log` |
| Drain first: `vfs/queue` → `vfs/queue-set-expiry {"id":…, "expiry":-1e9}` → poll until queue empty and `uploadsQueued==0 && uploadsInProgress==0` → `core/quit` | 0 | gone | **uploaded**, hash OK; drain took 0.11 s for 20 MiB | `04-drain.txt` |
| External `umount <mnt>` | 0 (rclone exits by itself) | gone | — | `05-fatal-missing-local-path.*` |
| rcd SIGTERM / SIGINT / `core/quit {"exitCode":0}` / `{"exitCode":3}` | 143 / 130 / 0 / 3 | — | — | `05-rcd-exitcodes.txt` |

**Neither a signal nor `core/quit` flushes the write-back queue, and nothing in the log warns
that it is being dropped.** The log just says `Signal received: terminated` … `Unmounted rclone
mount` … `Exiting...`. Data is not lost while the cache dir survives, because the next start on
the same cache uploads it. But a quit followed by deleting the cache would lose it.
FlashDrive's quit path must drain the queue first (the "Drain first" row above).

## 5. JSON log signals (`--use-json-log`)

Each line is one JSON object: `{"time": RFC3339, "level": "debug|info|notice|warning|error|critical", "msg": str, "source": "file.go:line", ["object": str, "objectType": str, "size": int]}`.

| Meaning | Level | `msg` (as observed) | `source` |
|---|---|---|---|
| rc server up | notice | `Serving remote control on http://127.0.0.1:<port>/` | `rcserver/rcserver.go:124` |
| NFS server listening (**not yet mounted**) | notice | `NFS Server running at 127.0.0.1:<port>\n` (note the trailing newline) | `nfs/server.go:63` |
| Mounted | — | **no log line at INFO/NOTICE.** At DEBUG, `Running mount command: [...]` and then an NFS RPC `mount.Mount` request. **Use the OS mount table** (getfsstat / `mount`) as the mounted signal | `nfsmount/nfsmount.go:94` |
| Upload queued / done | info | `vfs cache: queuing for upload in 5s` (repeated once **per NFS write chunk**: 129 lines for 4 MiB) / `Copied (new)` or `Copied (replaced existing)` with `size` / `vfs cache: upload succeeded try #1` | `vfscache/item.go:832`, `operations/copy.go:387`, `writeback/writeback.go:382` |
| Signal shutdown | info → notice → info | `Signal received: terminated` → `Unmounted rclone mount` → `Exiting...` | `atexit/atexit.go:51`, `mountlib/mount.go:431`, `atexit/atexit.go:53` |
| rc auth failure | info | `127.0.0.1:<port>: Unauthorized request from <username>` (the password is not logged) | `http/middleware.go:54` |
| Any rc method error | error | `rc: "<method>": error: <text>` | `rcserver/rcserver.go:160` |
| Fatal: missing mountpoint | critical | `Fatal error: failed to mount FUSE fs: mount: <mnt>: invalid file system.: failed to mount NFS volume: exit status 66` (exit 1, after rc was already up) | `mountlib/mount.go:339` |
| Fatal: unknown remote | critical | `Failed to create file system for "nosuchremote:": didn't find section in config file ("nosuchremote")` (exit 1) | `cmd/cmd.go:148` |
| Fatal: rc port in use | critical | `Failed to start remote control: failed to init server: listen tcp 127.0.0.1:<port>: bind: address already in use` (exit 1) | `cmd/cmd.go:448` |
| Fatal: no FUSE runtime (`mount`) | critical | `Fatal error: failed to mount FUSE fs: mount stopped before calling Init: mount failed: cgofuse: cannot find FUSE` (exit 1) | `mountlib/mount.go:339` |
| Non-fatal: subpath missing | error | `Statfs failed: directory not found`; **it still mounts** an empty directory | `vfs/vfs.go:733` |
| **False** fatal on `core/quit` | critical | `Fatal error: failed to umount FUSE fs: accept tcp 127.0.0.1:<p>: use of closed network connection`; seen once, **yet exit code 0** and clean unmount | `05-quit_pending.stderr.log` |
| **False** failure on rc unmount | error + notice | `Failed to unmount: ... failed to umount the NFS volume` + `unmount FAILED: ...use of closed network connection`, yet the volume **was** unmounted and the HTTP reply was 200 `{}` | `05-rcd.stderr.log` |
| Flag/usage errors | — | **plain text, not JSON**: `Error: invalid argument ...` + usage dump, exit **2** | `05-usage-error-*.stderr.log` |
| Env-var credentials at DEBUG | — | **plain text, not JSON**, printed before JSON logging starts: `DEBUG : Setting --rc-pass "<value>" from environment variable RCLONE_RC_PASS=...` | `05-env-credentials.txt` |

**Backend authentication failure** (for example an expired OAuth token or a wrong SFTP
password): **UNVERIFIED**. The task forbids remotes that hold credentials, so we could not
provoke one. The rc-side auth failure above is verified.

## 6. Pitfalls (each observed)

1. **Pass `--config` and `--cache-dir` every time.** The defaults are the user's real
   `~/.config/rclone/rclone.conf` and `~/Library/Caches/rclone`. Even `rclone version` created an
   empty `~/.config/rclone/` on first run. It is still there, empty; `rm` is blocked in this
   environment.
2. **rc-ready ≠ mounted.** The rc server answers about 40 ms in. A failed mount can follow it
   (missing mountpoint: rc up, then exit 1). Gate "mounted" on the OS mount table, and treat
   process exit before that as failure.
3. **The mountpoint directory must exist.** If it doesn't: exit 1, `exit status 66`, "invalid file system".
4. **A missing remote subpath still mounts** (empty), with only an `error` line. Validate with
   `operations/list` first.
5. **CLI-started mounts are invisible to `mount/listmounts`** and `mount/unmount` gives 500
   "mount not found". Use `core/quit`, a signal, or `umount <mnt>` for those. The alternative is
   to run one `rcd` and create mounts with `mount/mount` + `"mountType":"nfsmount"`. That works
   (§3.3) and contradicts the inference in 05 §2(e) that rc only accepts mount/cmount/mount2.
6. **Quit drops pending uploads silently** (§4.4). Drain with `vfs/queue` +
   `vfs/queue-set-expiry` first, and keep `--cache-dir` stable per remote so a crash recovers
   on the next start.
7. **Write-back can upload a half-written file.** A write that outlived `--vfs-write-back` got
   a 0-byte version uploaded first. On cloud remotes with versioning, that creates junk
   revisions. Consider a longer `--vfs-write-back`.
8. **macOS AppleDouble files reach the backend** under nfsmount (`._written20.bin` was
   uploaded, then deleted), despite `--noappledouble` defaulting to true.
9. **xattrs can't be written**: `cp` of a file with xattrs prints `could not copy extended
   attributes ... Operation not permitted` and **exits 1**, even though the data copied.
   Finder's behaviour on such copies is **UNVERIFIED**.
10. **Secrets in argv leak.** `--rc-pass` on the command line shows up in `ps`, and also in the
    DEBUG startup line (`starting with parameters [...]`). `RCLONE_RC_USER`/`RCLONE_RC_PASS` env
    vars work (200 / 401 verified) and stay out of `ps`, but at DEBUG they are echoed by the
    plain-text `Setting --rc-pass ... from environment variable` line. At INFO, neither form
    logs the password. **Use env vars, and never ship DEBUG logs unredacted.**
11. **Log parsing must tolerate non-JSON lines**: usage errors and early env-var lines are plain text.
12. **Don't treat `critical`/"FAILED" text as truth on shutdown paths**: two false alarms are
    shown in §5. Trust the exit code and the mount table.
13. **rc input types are strict**: `vfs/refresh` needs `"recursive":"true"` (a **string**; a
    bool gives 500 `value must be string`). `vfs/stats.opt` reports durations as int
    nanoseconds and `CacheMode` as an int.
14. **VFS names are resolved roots** (`$S/data`), not the remote name (`probe:`). Passing
    `"fs":"probe:"` still selects it.
15. **A 401 reply is text/plain**, not the JSON error envelope. Check the status code before parsing.
16. **`--volname` did not show in `mount` output** (`localhost:/`), and the DEBUG mount command
    passed no name option. Whether Finder shows it is **UNVERIFIED** (Finder was not driven).

## 7. Not tested (UNVERIFIED) and why

| Item | Why not tested |
|---|---|
| Backend auth-failure log lines | needs a remote with credentials (forbidden) |
| FUSE `rclone mount` / `-o backend=fskit` | FUSE-T/macFUSE install forbidden; only the missing-runtime failure was observed |
| TCC "Network Volumes" prompt when spawned from a GUI app | runs came from a terminal agent; no prompt appeared, but a GUI parent may differ |
| Finder behaviour (Trash, thumbnails, volume name, xattr copy dialog) | Finder not driven |
| `--daemon` mode | out of scope; foreground child is our design |
| Cause of the one-off 46.6 s write | did not reproduce in 5 later attempts |
| Quarantined (browser-downloaded) binary launch | we downloaded with curl, which adds no quarantine |
| Exit code of the very first CLI nfsmount after `core/quit` | that process was orphaned from its launcher; exit codes were measured in the later parented runs instead |

## 8. Cleanup proof

`09-final-cleanup-check.txt`: `mount` lists no scratch or `localhost:/` NFS mounts;
`pgrep -x rclone` → exit 1 (no process); `lsof -c rclone` shows no listener. Every process we
started was stopped by `core/quit`, a signal or the harness, and each was confirmed gone.
Four DEBUG logs that contained the throwaway rc password in argv were redacted in place
(`<REDACTED-by-worker-3>`).
