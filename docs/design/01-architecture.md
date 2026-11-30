# 01 — FlashDrive v0.1: architecture and build plan

Status: design, now being built in the slices of §9. Facts learned during the build round are folded in where they apply and the interface changes are listed in §15. Working title **FlashDrive**, placeholder bundle id **`com.example.flashdrive`**.
Route: **(e)+(c1)**: a menu-bar app drives the official rclone `mount -o backend=fskit` on FUSE-T. **Fallback (c2):** the same command line on macFUSE 5.5's FSKit backend. **FUSE-T NFS fallback (c1n):** the c1 command line with `-o backend=nfs`, for when the FSKit extension can't be switched on. It needs no extension (SETUP §2.5). **Escape hatch (a):** `rclone nfsmount`. It needs no install at all, and the first-run checklist offers it only with the user's explicit consent (§6.4). c1, c2 and a come from `docs/research/05-mount-options.md` §4. c1n and the consented (a) come from review round 1 (§13).

This is an original design. Names, screens and internals are our own and are not modelled on any other product (CLEAN-ROOM.md rules 1–3, 7).

**How to read citations.**
- `05 §x`, `04 §x`, `03 §x` and `00 §x` point to our own docs. `[S#]` numbers are 05's source list.
- `06 §x` points to `docs/research/06-rclone-probe.md`: behaviour of the official rclone v1.76.0 binary that worker-3 observed on this Mac (local backend, no FUSE runtime).
- `[R#]` numbers are listed in §12 at the end of this doc.
- `(build: <file>)` points to a build-round review file in the fleet's local `.team/flashdrive-fleet/reviews/` folder (git-ignored): `S0-contracts.md` … `S7-contracts.md` are each slice builder's notes, and `I1-exit-code-finding.md` is the 25-run measurement of rclone's SIGTERM exit code. These record what was built and measured, so where they disagree with older text here, they win.
- **UNVERIFIED** marks a claim nobody has tested yet. Each one is tied to a test or manual check that will settle it.
- *(Design)* marks a choice we made, not a fact.

---

## 0. Architecture in one picture

```
┌──────────────── FlashDrive.app (LSUIElement, ad-hoc signed, no sandbox, no entitlements) ───────────────┐
│ NSStatusItem + panel ── AppEnvironment (composition root) ── AppDelegate (quit gate) ── SystemEventObserver│
│        │                        │                                                                        │
│        ▼                        ▼                                                                        │
│  FlashDriveCore (pure Swift package, all logic, all unit tests)                                          │
│   Environment: RcloneLocator · FuseRuntimeDetector · MountProbe                                          │
│   Remotes:     RemoteStore (drives `rclone config …`) · RemoteIndex                                     │
│   Credentials: KeychainSecretStore · ConfigPasswordProvider · PasswordHelper (helper mode of our binary)  │
│   Mount:       MountCommandBuilder · MountReducer (pure state machine) · MountManager (actor) · MountPointGuard│
│   RC:          RcClient (HTTP → 127.0.0.1:<random port>, Basic auth)                                      │
│   Telemetry:   ActivityMonitor · JSONLogTailer · ErrorClassifier                                           │
│   Lifecycle:   QuitCoordinator · CacheJanitor                                                             │
│   Settings:    SettingsStore        Presentation: MenuPresenter · FirstRunChecklistBuilder · AddRemoteFlow│
└───────────────┬──────────────────────────────────────────────────────────────────────────────────────────┘
                │ one child process per mounted remote (spawned, supervised, signalled)
                ▼
   rclone mount <id>: ~/FlashDrive/<name>  --config <id>.conf  --rc 127.0.0.1:<port> …   (official binary)
                │ libfuse API via cgofuse; CGOFUSE_LIBFUSE_PATH selects the runtime
                ▼
   FUSE-T (c1, FSKit backend)  |  FUSE-T (c1n, NFS backend)  |  macFUSE 5.5 (c2, FSKit backend)  |  none: rclone nfsmount (a, consented)
                │
                ▼
   Finder sees a volume. rclone talks straight to Google Drive or Dropbox with the user's own OAuth client. No backend of ours.
```

Key decisions *(Design)*, each justified later:
1. **One rclone process per mounted remote**, not one shared `rclone rcd`. A crash then affects one remote only, restart is per remote, and we use the plain documented `rclone mount` CLI rather than `mount/mount` over rc, whose macOS FSKit option passing is UNVERIFIED.
2. **One rclone config file per remote** (`remotes/<id>.conf`). rclone rewrites its config when it refreshes OAuth tokens. Separate files mean two rclone processes never write the same file.
3. **We pick the FUSE runtime explicitly** with `CGOFUSE_LIBFUSE_PATH`. Without it, cgofuse tries macFUSE's `libfuse.2.dylib` *before* `libfuse-t.dylib`, so macFUSE silently wins when both are installed [R9].
4. **Encrypted rclone config files. The only key is in the login Keychain**, handed to rclone through `--password-command` running our own binary in helper mode (§5).
5. **The VFS cache lives in Application Support, not `~/Library/Caches`**, because the cache holds not-yet-uploaded writes (§4.3).

---

## 1. Scope of v0.1

### 1.1 The Musts (01-product.md §12), mapped

"rclone" means rclone's VFS or backend already does it; we only pass flags. "Ours" means FlashDrive code. Slices are defined in §9.

| # | Must | Who does it | How | Slices |
|---|---|---|---|---|
| M1 | Mount as a Finder location with real sizes, zero bytes on disk | **rclone + FUSE-T** for the volume, sizes from listings, sparse cache. **Ours:** mount lifecycle, mount root, volume name | `rclone mount … -o backend=fskit --volname` [R1]; volume size from the remote's `about` data (05 §2(a) [S1]); sparse cache with `--vfs-cache-mode full` [R1] | S3, S4, S10 |
| M2 | Byte-range reads with read-ahead | **rclone** | `--vfs-cache-mode full` downloads only the ranges read, into sparse files; `--vfs-read-ahead` on disk, `--buffer-size` in memory [R1]. On route a the mode is `full` too, with a fixed 30 s age, `--buffer-size 0` and a fixed `--vfs-read-ahead 2M` (§3.6, §4.6): what is read, and up to 2 MiB beyond each place read, is kept for up to about a minute after the last read, also while the file is open but idle | S3 |
| M3 | Bounded LRU cache + clear-cache | **rclone** for bounding and eviction. **Ours:** clear-cache | `--vfs-cache-max-size` / `--vfs-cache-min-free-space` evict "least accessed files … first", and `--vfs-cache-max-age` evicts by time since last access [R1]. Defaults are owner requirement R4's small, short-lived cache: 2 GiB, 15 min, keep 5 GiB free (§3.6). Clear-cache is our CacheJanitor, which refuses while uploads are pending (§7). Since R4, the same janitor also gives a remote's cache back by itself after a drained eject, at quit and at startup, and keeps it while uploads are owed (`CacheJanitor.reclaim`, §4.3) | S3, S8, S9 |
| M4 | Google Drive with our own OAuth client; refresh tokens in the Keychain | **rclone** for OAuth and refresh. **Ours:** collecting the user's client ID and secret, sign-in UX, Keychain-held key | `rclone config create <id> drive client_id=… client_secret=… scope=drive` [R4][R5]. **Partial:** the refresh token lives in an *encrypted* rclone config whose key is only in the Keychain (§5). Whether rclone uses PKCE is UNVERIFIED; it does use the user's own client and a loopback redirect [R5] | S5, S9 |
| M5 | Writes: durable staging, resumable chunked uploads, offline queue | **rclone** | Full cache mode stages writes on disk; files not yet uploaded "will be uploaded next time rclone is run with the same flags" [R1]; the upload queue retries with backoff (`tries`, `delay` in `vfs/queue`) [R3]; Drive and Dropbox upload in chunks [R5][R6]. **Limit:** after a restart, rclone re-sends the whole file, not from the last chunk; deferred, because it is out of our control | S3, S7 |
| M6 | Remote change detection | **rclone** polls (`--poll-interval`, Drive changes API, Dropbox longpoll — 04 §1.7, §2.4). **Ours:** a "Refresh" action via `vfs/refresh` [R3] | **Partial:** FUSE-T sends no kernel notifications on FSKit (05 §2(c) [S24]), so Finder sees changes only when it re-reads after `--dir-cache-time` or `--attr-timeout` expire. Instant Finder refresh is deferred: it is a platform limit | S3, S2, S9 |
| M7 | Safe eject; quit with pending uploads | **Ours** | QuitCoordinator and the eject path read `vfs/queue` / `vfs/stats` (`uploadsInProgress`, `uploadsQueued`) [R3], offer "upload now" (`vfs/queue-set-expiry` with a large negative expiry [R3]), then SIGTERM (rclone unmounts on SIGINT/SIGTERM [R1]) | S4, S8, S9 |
| M8 | Minimal menu-bar status: connection, upload queue with progress and cancel, quota or rate-limit errors | **Ours**, from rclone data | `core/stats` (`transferring`, `lastError`, `errors`) and `vfs/queue` [R3]; JSON log lines classified (§7). **Cancel:** rclone has no "cancel this VFS upload" call. v0.1 offers **Postpone** (large positive expiry [R3]) and **Upload now**. A true cancel (discard local changes) is deferred | S6, S7, S9 |
| M9 | First-run guide to enabling the extension | **Ours** | Checklist (§6.4) backed by FuseRuntimeDetector (`pluginkit -m -v -p com.apple.fskit.fsmodule`, 00 §4) and a **probe mount** of a local temp folder, which is authoritative | S1, S6 |
| M10 | Credentials only in the Keychain; no backend | **Ours** + rclone | No backend: rclone talks directly to the providers. Credentials: §5. **Partial:** tokens sit in rclone config files encrypted with a Keychain-only key, because rclone must read and rewrite tokens itself on refresh. Storing each token as its own Keychain item is deferred (§5.4, option K2) | S5 |

**No Must is dropped.** Four are partial for platform or rclone reasons, each stated above: M4 (PKCE UNVERIFIED), M5 (no mid-file resume after restart), M6 (no instant Finder refresh), M10 (encrypted file rather than per-token Keychain items). M8's "cancel" is delivered as "postpone".

**Owner requirements** (`docs/REQUIREMENTS.md`). These are the owner's own words, and the design must satisfy them:
- R1 (the drive appears in Finder) is **M1**.
- R2 (a folder created on the drive is created on Google Drive straight away) and R3 (a file dragged onto the drive in Finder uploads to Google Drive) are **M5**. Folder creation passes straight through the mount; files are staged in the cache and uploaded after `--vfs-write-back`.
- R4 (use almost none of the Mac's disk, and give it back after use) is **M3** with small defaults: at most 2 GiB of cache, pieces removed about 15 minutes after their last use, at least 5 GiB of the disk left free, all three adjustable in Settings (§3.6, §4.2). Two later decisions serve it too: route a keeps what is read for up to about a minute after the last read (§3.6; a file being read can still take the disk below the keep-free amount), and the CacheJanitor gives each remote's cache back after a drained eject, at quit and at startup (§4.3).

Tests: I6 (§8.2) and M-1, M-18, M-19 (§8.3). Slices: §9.1.

### 1.2 Shoulds and Coulds

| Item | v0.1? | Reason |
|---|---|---|
| Dropbox | **Yes** | rclone backend; costs only an add-remote form (S5, S9) |
| Multiple accounts | **Yes** | One remote per account, already part of the model (one process and one config per remote) |
| Storage usage | **Yes** (read-only line) | `rclone about <id>: --json` or `operations/about` [R3] |
| Trash safety | **Yes, by default** | Drive's `--drive-use-trash` defaults to true [R5]; Dropbox keeps deleted files (UNVERIFIED for this volume type; 05 §2(a) lists Finder delete semantics as open) |
| SFTP | v0.2 | Needs host-key pinning and key-file UX (04 §3, §7.3); rclone backend exists |
| Copy share link | v0.2 | `operations/publiclink` exists [R3]; without a Finder extension it needs a file picker; low value in v0.1 |
| Conflict copies | v0.2 | rclone VFS behaviour on concurrent remote edits needs study first |
| Global search hotkey, drop-on-icon upload, POSIX niceties | v0.2+ | Not needed to prove the route |
| Cache-size setting | **Yes** | Needed for M3 (Settings) |
| Bandwidth limit | v0.2 | `--bwlimit` / `core/bwlimit` [R3]; trivial later |
| Client-side encryption | v0.3 | An rclone `crypt` remote wrapping a Drive remote; needs key-management UX |
| Offline pinning, import, local MCP server, walkthroughs | later | Out of scope |

**v0.2 candidates from the reference studies.** These are recorded only, not designed. The ids (07 D…, 07 L…, 08 D…) are labels from two study notes of an MIT-licensed open-source project of the same kind. Those notes are not part of this repository; §14 says what was taken from them.

| Id | Candidate | Precondition before designing it |
|---|---|---|
| 07 D6 (Dropbox part) | Long dir cache (`1000h`) with `--poll-interval 30s` for Dropbox, as v0.1 does for Drive (§4.2) | Its own M-12 run on Dropbox longpoll |
| 07 D8 | `--vfs-read-chunk-size 8M` instead of the 128M default for video seeks | A timed A/B on a 1 GB video (first frame, 5 seeks) |
| 07 D13 (offline size) | Pass the last-known `about.total` as `--vfs-disk-space-total-size` when a mount starts offline | A manual check showing Finder displays a nonsense size offline |
| 07 D14 | Optional "Shared with me" folder through a `combine` remote in the same `<id>.conf` | It needs `--disable About` plus a fixed total size, or Finder doubles free space |
| 07 D19 | Direct "Upload to FlashDrive…" through rc `operations/copyfile` `_async`, with `job/stop` as a true cancel | 06-style probing of the rc job API |
| 07 D20 | Native Drive-only resumable uploader | Only if acceptance shows interrupted multi-GB uploads matter |
| 07 D21 | Hidden "Verbose logs" setting, INFO details only, never DEBUG (§4.1) | — |
| 07 D22 | Server-side name search and share links (see the rows above) | Whether Drive `backend/command query` exists (UNVERIFIED) |
| 08 D7 | System notifications on entering Sign-in needed, Storage full or Cache disk full, once per episode | — |
| 08 D8 | Launch at login through `SMAppService.mainApp` (§1.3) | Whether `SMAppService` accepts an ad-hoc-signed app (UNVERIFIED) |
| 08 D9 | Finder right-click entry for share links through an `NSServices` Service, with an explicit "anyone with the link" confirmation | — |
| 08 D10 | Drop-to-upload through a panel shown under the icon; implies AppKit `NSStatusItem` | A 10-minute spike: do drops reach a `MenuBarExtra` icon on macOS 26/27? |
| 08 D11 | Global hot key through Carbon `RegisterEventHotKey`, rebindable | Whether it needs no Accessibility permission (UNVERIFIED) |
| 08 D12 | Upload speed, aggregate percent and a "recently finished" ring in `ActivityMonitor` | — |

**Rejected from the reference studies:**
- 07 D13 (scaling): the (1000/1024)⁴ Finder-size scaling would show a figure that is no longer the byte count.
- 07 D18: LaunchAgent-supervised mounts would bypass the drain gate (F8), remount after a Finder eject (F10) and outlive quit.
- 08 D13: a side uploader outside rclone's VFS duplicates the write-back queue, and F8 would have to watch two queues.
- 08 D14: a launchd-owned mount hides the pid, rc credentials and exit status the reducer needs.
- 08 D15: polling `rclone about` every 15 min for auth is slow and loose, and a second process would rewrite the token (§3.3).
- 08 D16: colour-only icon states and a per-frame redrawn icon fail colour-blind users and cost battery; §6.1 stays.

### 1.3 Explicit non-goals for v0.1
- No FSKit module of our own: it needs paid ADP (05 §1, 03 §11).
- No File Provider.
- No bundling of rclone, FUSE-T or macFUSE. The user installs them; the licences forbid bundling or allow non-commercial use only (05 §2(c) [S20][S23]).
- No auto-update, no notarization (00 Verdict: local ad-hoc builds need neither), no Launch-at-login (Could, v0.2).

---

## 2. Repo layout

```
flash-drive/
├── project.yml                         # xcodegen spec (the .xcodeproj is generated, git-ignored)
├── .swiftlint.yml
├── App/                                # macOS app target "FlashDrive"
│   ├── Sources/
│   │   ├── Entry.swift                 # @main: helper mode (password) first, then --render-snapshots, then
│   │   │                               # --self-test-shell (DEBUG); else single-instance check (a second copy
│   │   │                               # hands over to the first), then the SwiftUI app
│   │   ├── FlashDriveApp.swift         # App (one placeholder scene), MenuBarLabel, MenuRoot
│   │   ├── MenuBar/                    # StatusItemController (NSStatusItem), MenuPanel (own panel), ShellSelfTest (DEBUG)
│   │   ├── WindowHost.swift            # the app's windows as AppKit windows hosting SwiftUI views
│   │   ├── MainMenuFallback.swift      # logs the main menu at launch; adds ⌘W and the Edit commands if missing
│   │   ├── AppDelegate.swift           # applicationShouldTerminate → QuitCoordinator
│   │   ├── AppEnvironment.swift        # composition root: builds real Core objects
│   │   ├── System/SystemEventObserver.swift   # NSWorkspace sleep/wake + NWPathMonitor → SystemEvent
│   │   └── Views/…                     # MenuContentView, RemoteRowView, ChecklistView, AddRemoteView,
│   │                                   # SettingsView, QuitSheet, ActivityView
│   └── Resources/Assets.xcassets
├── FlashDriveCore/                     # SwiftPM package: no AppKit or SwiftUI imports, fully unit-testable
│   ├── Package.swift                   # platforms: .macOS(.v26); targets: FlashDriveCore,
│   │                                   # FlashDriveCoreTests, FlashDriveIntegrationTests
│   ├── Sources/FlashDriveCore/
│   │   ├── Interfaces/                 # ALL public protocols and value types (S0; frozen contract)
│   │   ├── Support/                    # SystemProcessRunner, LocalFileSystem, AppPaths, Redactor, Quoting
│   │   ├── Environment/  RC/  Settings/  Mount/  Remotes/  Credentials/  Telemetry/  Lifecycle/  Presentation/
│   └── Tests/
│       ├── FlashDriveCoreTests/        # unit tests + Fakes/ + Fixtures/
│       └── FlashDriveIntegrationTests/ # gated by env vars; real rclone, local backend
├── scripts/
│   ├── bootstrap.sh        # xcodegen generate
│   ├── build.sh            # xcodebuild, ad-hoc sign, prints codesign summary
│   ├── build-clt.sh        # fallback without the full Xcode: Debug only, SwiftPM + swiftc into build/clt/
│   ├── toolchain.sh        # sourced: detects "only the Command Line Tools" and sets their test/lint settings
│   ├── test.sh             # cd FlashDriveCore && swift test
│   ├── integration.sh      # FLASHDRIVE_INTEGRATION=1 [FLASHDRIVE_FUSE=1] swift test --filter Integration
│   ├── lint.sh             # swiftlint
│   ├── style.sh            # `xcrun swift-format` (named "style" because the agent hook blocks the word; 00 §5)
│   └── check-prereqs.sh    # read-only: rclone path/version/tags, FUSE-T/macFUSE files, pluginkit list
└── docs/
```

**project.yml essentials** *(Design)*. The build facts come from 00 §1–3: xcodegen 2.46.0, Xcode 26.5, SDK 26.5, no signing identities. The OS floor is 26 because FUSE-T's FSKit backend needs macOS 26+ (05 §2(c)).
- Target `FlashDrive`, type `application`, platform macOS, deployment target `26.0`.
- `PRODUCT_BUNDLE_IDENTIFIER = com.example.flashdrive`
- `INFOPLIST_KEY_LSUIElement = YES`: menu-bar only, no Dock icon.
- `CODE_SIGN_IDENTITY = "-"`, `CODE_SIGN_STYLE = Manual`, `DEVELOPMENT_TEAM = ""`: ad-hoc signing (00 §2: zero identities, so ad-hoc is the only option).
- `ENABLE_APP_SANDBOX = NO`, `ENABLE_HARDENED_RUNTIME = NO`, and no `.entitlements` file. Why no sandbox: a sandboxed app's children inherit the sandbox, so the spawned rclone could not reach `/usr/local/bin`, the mount root or FUSE *(Design reasoning)*.
- Dependency: local package `FlashDriveCore`, product `FlashDriveCore`.

**Building without the full Xcode** *(As built, fix/statusitem)*. Xcode is the normal path. When only the Command Line Tools are active (`xcode-select -p` ends in `CommandLineTools`; Swift 6.2, SDK 26.0 on the build Mac), `scripts/build-clt.sh` does the Debug build by hand: FlashDriveCore with SwiftPM (`--scratch-path build/clt/spm`, warnings as errors), then every `App/Sources` file with `swiftc` in one step (`-swift-version 6 -strict-concurrency=complete -warnings-as-errors -D DEBUG -D NO_PREVIEW_MACROS -Onone -g`, target `arm64-apple-macos26.0`), linked with the Core object files into one executable. The bundle `build/clt/Debug/FlashDrive.app` gets the Info.plist keys Xcode generates from this file (read from `project.yml`), `PkgInfo`, an empty `Resources` folder (the asset catalog holds only an empty accent colour, which Xcode compiles to nothing as well) and an ad-hoc signature without entitlements. Differences from the Xcode build: one executable instead of Xcode's Debug stub plus `FlashDrive.debug.dylib` and `__preview.dylib`; the SDK keys say 26.0 and there are no `DTXcode`, `DTXcodeBuild` or `DTCompiler` keys; the app links against SDK 26.0, not 26.5; `#Preview` blocks are compiled out (`#if !NO_PREVIEW_MACROS`, because the tools have no Previews macro plugin). No Release build. `scripts/toolchain.sh`, sourced by the test, integration, lint and install scripts, adds what the tools need: swift-testing's framework folder, macro plugin and rpath, cross-import overlays off (the tools' `_Testing_Foundation` has no module files), and `TOOLCHAIN_DIR` for swiftlint. With Xcode active it changes nothing.

---

## 3. FlashDriveCore module design

Every module sits behind a protocol declared in `Interfaces/`. Concrete types live in their module folder. Fakes live in `Tests/FlashDriveCoreTests/Fakes/`. Everything is `Sendable`; mutable services are `actor`s. Swift 6 strict concurrency applies (00 §1: Swift 6.3.2).

### 3.0 Shared types and support (`Interfaces/Types.swift`, `Interfaces/Processes.swift`, `Interfaces/FileSystem.swift`)

```swift
public typealias RemoteID = String            // ^[a-z][a-z0-9_]{0,31}$ ; also the rclone remote name and config file stem
public enum ProviderKind: String, Codable, Sendable { case googleDrive = "drive", dropbox, local, sftp }

public struct ByteCount: Codable, Hashable, Comparable, Sendable {
    public var bytes: Int64
    public init(bytes: Int64)
    public static func gib(_ n: Int64) -> ByteCount
    public static func mib(_ n: Int64) -> ByteCount
    public var rcloneSuffix: String           // e.g. "10G", "64M" (rclone SizeSuffix, base 1024 [R2])
}

public struct SemanticVersion: Codable, Comparable, Sendable { public var major, minor, patch: Int
    public init?(parsing: String) }           // accepts "v1.76.0", "1.76.0-beta…"

public struct RemoteRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: RemoteID
    public var displayName: String            // free text; used for the mount folder and --volname
    public var provider: ProviderKind
    public var autoMount: Bool
    public var createdAt: Date                // whole seconds (remotes.json is ISO 8601)
    public var rootPath: String?              // path inside the remote to mount; nil = the remote root (build: S5-contracts.md)
    public init(id:displayName:provider:autoMount:createdAt:rootPath: String? = nil)
}

public struct AppPaths: Equatable, Sendable {
    public var appSupport: URL     // ~/Library/Application Support/com.example.flashdrive
    public var remotesDir: URL     // appSupport/remotes        (<id>.conf, encrypted)
    public var remotesIndex: URL   // appSupport/remotes.json
    public var settingsFile: URL   // appSupport/settings.json
    public var cacheDir: URL       // appSupport/vfs-cache      (--cache-dir; holds pending uploads!)
    public var runDir: URL         // appSupport/run            (<id>.json: pid, rc endpoint, for orphan cleanup)
    public var logsDir: URL        // ~/Library/Logs/com.example.flashdrive
    public static func standard(home: URL, bundleID: String = "com.example.flashdrive") -> AppPaths
    public func configFile(for id: RemoteID) -> URL
    public func logFile(for id: RemoteID) -> URL
    public func runFile(for id: RemoteID) -> URL
}

// Processes
public struct ProcessSpec: Equatable, Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]  // the FULL child environment (no inheritance; see §4.1)
    public var currentDirectory: URL?
    public var qualityOfService: QualityOfService      // Foundation; mount children .userInitiated (§4.2), others .default
    public init(executable: URL, arguments: [String], environment: [String: String], currentDirectory: URL? = nil,
                qualityOfService: QualityOfService = .default)
    public var redactedDescription: String    // argv + env keys only, via Redactor; safe to log
}
public struct ProcessResult: Equatable, Sendable { public var exitCode: Int32; public var stdout: Data; public var stderr: Data }
public enum ProcessError: Error, Equatable { case launchFailed(String), timedOut, executableMissing(URL) }

public protocol RunningProcess: AnyObject, Sendable {
    var pid: Int32 { get }
    var stderrLines: AsyncStream<String> { get }       // line-buffered
    var stdoutLines: AsyncStream<String> { get }
    func waitForExit() async -> Int32                  // termination status, or 128+signal
    func signal(_ sig: ProcessSignal)
}
public enum ProcessSignal: Int32, Sendable { case interrupt = 2, terminate = 15, kill = 9 }

public protocol ProcessRunning: Sendable {
    /// Short-lived command; collects output; kills it after `timeout`. `stdin == nil` → the child's stdin is /dev/null.
    func run(_ spec: ProcessSpec, stdin: Data?, timeout: Duration) async throws -> ProcessResult
    /// Long-lived child (rclone mount, rclone config create). stdin is always /dev/null.
    func launch(_ spec: ProcessSpec) throws -> any RunningProcess
}

// File system (so tests never touch the real disk unless they mean to)
public protocol FileSystemProbing: Sendable {
    func exists(_ url: URL) -> Bool
    func isDirectory(_ url: URL) -> Bool
    func isExecutable(_ url: URL) -> Bool
    func contentsOfDirectory(_ url: URL) throws -> [URL]
    /// Mount-table lookup via getfsstat(MNT_NOWAIT): never touches the mounted FS, so it cannot hang.
    /// This is THE "is it mounted" signal: rc answering is not enough (06 §6 item 2).
    func mountEntry(at url: URL) -> MountEntry?
    func extendedAttribute(_ name: String, of url: URL) -> Data?     // e.g. com.apple.quarantine
    func createDirectory(_ url: URL) throws
    func removeItem(_ url: URL) throws
    func directorySize(_ url: URL) throws -> Int64    // sum of ALLOCATED sizes, not lengths: the VFS cache is sparse (§6.2)
    func setExcludedFromBackup(_ url: URL) throws
    // Added in S0 so settings.json, remotes.json, run/<id>.json and the log tailer stay fake-testable (build: S0-contracts.md):
    func readFile(_ url: URL, offset: Int64, maxLength: Int?) throws -> Data   // maxLength nil = to the end
    func writeFile(_ data: Data, to url: URL, posixPermissions: Int16?) throws // atomic replace; mode applied if set
    func moveItem(at source: URL, to destination: URL) throws                 // replaces an existing destination
    func fileSize(_ url: URL) -> Int64?                                        // nil if missing
}
extension FileSystemProbing { public func readFile(_ url: URL) throws -> Data }   // whole file

public struct MountEntry: Equatable, Sendable { public var mountedOn: URL; public var from: String; public var fsTypeName: String }

public protocol Clock: Sendable { func now() -> Date; func sleep(for: Duration) async throws }
```

Support implementations (S0): `SystemProcessRunner` (Foundation `Process` with pipes; no shell is ever involved), `LocalFileSystem`, `SystemClock`, and `Redactor`.
- **`SystemProcessRunner` contract** (07 D17, 08 D1):
  - Every child gets `standardInput` = `/dev/null` unless `run` is given `stdin` data. A child that tries to prompt then reads EOF and fails fast instead of hanging.
  - It copies `spec.qualityOfService` to `Process.qualityOfService`. A menu-bar app's mount child must not run at background priority; the reference app had to undo exactly that (07 L8). Whether our children would be demoted without it is UNVERIFIED; the setting costs nothing.
  - **As built** (build: S0-contracts.md, S0.2-contracts.md): the child environment is exactly `spec.environment`, nothing inherited. On `run` timeout it sends SIGTERM, waits a 2 s grace, sends SIGKILL, then throws `.timedOut`. A death by uncaught signal reports 128+signal. Line streams strip `\r`. Tests pin `/dev/null` stdin by `stat` of `/dev/stdin` in the child, and QoS for five values.
- **Other S0 placements** (build: S0-contracts.md): `Clock` is declared in `Types.swift` and shadows `Swift.Clock` inside the module (use `ContinuousClock` explicitly for the stdlib one). `Duration.minutes(_:)`/`.hours(_:)` are added there, because Swift lacks them. The `AppPaths` struct is in `Types.swift`, its `standard(home:bundleID:)` factory in `Support/AppPaths.swift`. `PasswordHelperFlag.argument == "--rclone-config-password"` is in `Credentials.swift`. `RcEndpoint.random(portAllocator:)` is implemented in `RC.swift`. Every public struct has a public memberwise init. Concrete S5–S9 types are **not** in `Interfaces/`; their signatures are comments there.

```swift
public enum Redactor {
    /// Masks values for keys: client_secret, app_secret, token, access_token, refresh_token, pass, password,
    /// rc-pass, RCLONE_RC_PASS, RCLONE_CONFIG_PASS; and any JSON {"access_token": …} blob.
    public static func redact(_ text: String) -> String
    public static func redact(arguments: [String]) -> [String]
}
```
Rule *(Design)*: every log line, error message and UI string built from process output passes through `Redactor`. Tests assert that no fixture secret ever reaches a recorded log (S0, S5).

### 3.1 RcloneLocator (`Interfaces/Environment.swift`, impl `Environment/RcloneLocator.swift`)

Finds the **official** rclone binary and checks it.

```swift
public struct RcloneInstall: Equatable, Sendable {
    public var url: URL
    public var version: SemanticVersion
    public var goTags: [String]           // from `rclone version` "- go/tags:" line
    public var supportsMount: Bool        // goTags contains "cmount" and not "brew"
}
public enum RcloneProblem: Error, Equatable, Sendable {
    case notFound(searched: [URL])
    case quarantined(URL)                 // com.apple.quarantine xattr present
    case homebrewBuild(URL)               // no mount support
    case tooOld(found: SemanticVersion, minimum: SemanticVersion)
    case unrunnable(URL, detail: String)  // exec failed / killed by Gatekeeper
}
public protocol RcloneLocating: Sendable {
    static var minimumVersion: SemanticVersion { get }   // 1.76.0 = the version 05 researched [S48]
    func locate(override: URL?) async -> Result<RcloneInstall, RcloneProblem>
}
```
Search order: the Settings override, then `/usr/local/bin/rclone`, `~/bin/rclone`, `~/.local/bin/rclone`, then `/opt/homebrew/bin/rclone`. The last one is probably a Homebrew build; it is only reported, with a clear message. A GUI app does not inherit the shell's `PATH`, so we probe fixed paths *(Design)*.

Checks:
1. The file exists and is executable.
2. No quarantine xattr. rclone documents `xattr -d com.apple.quarantine rclone` [R12] (05 §2(a) [S36]).
3. `rclone version` exits 0 within 5 s.
4. Parse the `rclone v1.76.0` line and the `- go/tags:` line.

Homebrew builds are compiled with the `brew` tag, whose `mount` only returns "not supported on MacOS when rclone is installed via Homebrew" [R10].
- The official v1.76.0 arm64 build reports **`go/tags: cmount`** (06 §1, verified). It is only ad-hoc signed and `spctl` rejects it, yet it runs when spawned (verified from a terminal; from a GUI parent UNVERIFIED, 06 §7).
- Every probe call passes `--config <appSupport>/probe.conf` and `--cache-dir <appSupport>/vfs-cache`. Even `rclone version` creates `~/.config/rclone/` otherwise (06 §6 item 1).
- The S1 fixture `official.txt` is copied from 06's captured output.
- **As built** (build: S1-contracts.md):
  - `locate` checks **only the first existing candidate** in the search order. It never falls through past a broken one, so a quarantined `/usr/local/bin/rclone` is reported even if a good `~/bin/rclone` exists.
  - The checks run in this order: executable → quarantine xattr → `rclone version` (5 s; exit ≠ 0, a throw or unparsable output → `.unrunnable(detail)`) → `brew` tag → minimum version.
  - A non-Homebrew build whose go/tags lack `cmount` is a **success with `supportsMount == false`**, not a `RcloneProblem`. The probe refuses such a build without launching it, and the UI (S9) must show it.
  - `RcloneLocator.childEnvironment(home:)` (internal) is the §4.1 base environment, for reuse by S4.

### 3.2 FuseRuntimeDetector (+ MountProbe)

```swift
public enum FuseRuntimeKind: String, Codable, Sendable { case fuseT, macFUSE }
public struct FuseRuntime: Equatable, Sendable {
    public var kind: FuseRuntimeKind
    public var libraryPath: URL       // passed as CGOFUSE_LIBFUSE_PATH
    public var version: String?       // best effort
}
public enum ExtensionState: Equatable, Sendable { case enabled, disabled, notListed, unknown }
public struct FuseRuntimeReport: Equatable, Sendable {
    public var installed: [FuseRuntime]
    public var extensionState: [FuseRuntimeKind: ExtensionState]   // from pluginkit (advisory)
    public func preferred(_ choice: FuseRuntimeKind?) -> FuseRuntime?  // choice, else FUSE-T, else macFUSE
}
public enum ProbeResult: Equatable, Sendable {
    case ok(fsTypeName: String?)            // mounted, listed, unmounted cleanly
    case extensionDisabled(detail: String)  // classified from the probe's JSON log file (stderr stays empty once --log-file is open; §3.5)
    case timedOut
    case failed(detail: String)             // redacted summary of the probe log's error/critical lines (+ any plain-text stderr)
}
public protocol FuseRuntimeDetecting: Sendable {
    func detect() async -> FuseRuntimeReport
}
public protocol MountProbing: Sendable {
    func probe(runtime: FuseRuntime, rclone: RcloneInstall, scratch: URL) async -> ProbeResult
}
```
- **FUSE-T present** if `/usr/local/lib/libfuse-t.dylib` exists (05 §2(c); also cgofuse's lookup path [R9]). `/Library/Application Support/fuse-t` is a second signal.
- **macFUSE present** if `/usr/local/lib/libfuse.2.dylib` and `/Library/Filesystems/macfuse.fs` exist [R9] (05 §0).
- **Extension state (advisory):** parse `pluginkit -m -v -p com.apple.fskit.fsmodule` (00 §4). The first column is the election: `+` means use, `-` means ignore. Match lines whose bundle ID or path contains `fuse-t` or `macfuse`. **UNVERIFIED:** the FSKit module bundle IDs of FUSE-T and macFUSE. Unmatched means `.notListed`.
  - **As built** (build: S1-contracts.md): matching is case-insensitive. Any `+` line → `enabled`; else any `-` → `disabled`; else `unknown`. `extensionState` always holds **both** kinds; a pluginkit failure or non-zero exit gives `.unknown` for both. The FUSE-T enabled, disabled and both-runtimes fixtures are hand-made (only the Apple lines are real captures), so they share the bundle-ID caveat. macFUSE's version is read from `macfuse.fs/Contents/Info.plist`.
- **MountProbe (authoritative, FSKit routes c1 and c2 only).** It runs this exact argv, with the §4.1 environment and the `CGOFUSE_LIBFUSE_PATH` of the runtime under test. It sets no `RCLONE_RC_*` and passes no `--rc`:
  ```
  <rclone> mount :local:<scratch>/src <scratch>/mnt
    --config <scratch>/probe.conf --cache-dir <scratch>/cache
    -o backend=fskit --vfs-cache-mode off
    --log-file <scratch>/probe.log --log-level INFO --use-json-log
    --log-file-max-size 10M --log-file-max-backups 3
  ```
  - **As built** (build: S1-contracts.md): `--config` points into the scratch folder, not `<appSupport>/probe.conf`, because `MountProbing.probe` is given no `AppPaths` (finding 13). The log-rotation flags are added so the probe uses the same log flags as a real mount. `RcloneLocator`'s `rclone version` call still uses `<appSupport>/probe.conf` and `<appSupport>/vfs-cache` (§3.1). The caller owns `scratch` and removes it; the probe creates `src`, `mnt` and `cache` and deletes a stale `probe.log`. Stop: SIGTERM, KILL after 5 s; unmount grace 2 s, then `/sbin/umount <mnt>`.
  - Classification order (build: S1-contracts.md): `extensionDisabled` first (even over a timeout), then `timedOut`, then `failed` (did not exit / left mounted / listing failed / exited), then `ok(fsTypeName)`.
  - **The extension-disabled markers are placeholders.** `MountProbe` treats a probe-log error line containing `disabled`, `not enabled`, `enable the` or `login items` as `.extensionDisabled`. None of these has been seen from a real FUSE-T, because no FUSE runtime is installed on the build Mac (build: S1-contracts.md). They stay UNVERIFIED until I4 runs with the extension off (`FLASHDRIVE_FUSE_EXTENSION=off`; I4 prints `probe.log`) or M-3 captures the line, which then becomes the F3 fixture.
  - rclone's `:backend:path` on-the-fly syntax needs no config entry [R2]. `--config` and `--cache-dir` are still passed explicitly, because the defaults are the user's own `~/.config/rclone` and `~/Library/Caches/rclone` (06 §6 item 1). `probe.conf` is never encrypted, so there is no `--password-command`.
  - Wait until `mountEntry(at: mnt)` exists, list the folder, SIGTERM, and wait for exit. Timeout 60 s, the same as an FSKit mount's startup watch (§3.5; raised from 20 s by 07 D1, because FSKit start times are unmeasured here and the reference allows 120 s). No cloud account is involved.
  - If the probe log shows the FUSE-T start race (`mount stopped before calling Init` **without** `cannot find FUSE`; §3.5 `fuseInitRace`), the probe waits 5 s and runs once more before reporting `.failed` (07 L1).
  - `ProbeResult` is classified from `probe.log`, not from stderr (§3.5, finding 3).
  - Routes c1n and a need no extension, so they are not probed. Their first real mount is the check.
- A missing runtime is recognised by the verified critical line `cgofuse: cannot find FUSE` (exit 1; 06 §2, §5).
- nfsmount appeared in the mount table 79–102 ms after start (06 §4.3). FUSE timings are UNVERIFIED, hence the generous timeout.

### 3.3 RemoteStore

Lists and adds remotes **through rclone itself**, never by editing config files. One encrypted config file per remote.

```swift
public enum NewRemote: Sendable, Equatable {
    case googleDrive(displayName: String, clientID: String, clientSecret: String)
    case dropbox(displayName: String, appKey: String, appSecret: String)
    case local(displayName: String, path: URL)          // dev and tests only; hidden in release UI
}
public enum AuthProgress: Equatable, Sendable {
    case starting
    case openBrowser(URL)          // http://127.0.0.1:53682/auth?state=… parsed from rclone output
    case waitingForBrowser
    case saving
    case finished(RemoteRecord)
}
public enum RemoteStoreError: Error, Equatable, Sendable {
    case invalidInput(String), oauthPortBusy, browserTimedOut, providerRejected(String),
         configPasswordUnavailable, rcloneFailed(exitCode: Int32, summary: String), notFound(RemoteID)
}
public protocol RemoteStoring: Sendable {
    func list() async throws -> [RemoteRecord]                         // index ∩ `rclone listremotes --long` per file
    func add(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, Error>       // single flight app-wide with reconnect; cancel the consuming task → SIGTERM (08 D2)
    func reconnect(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, Error>   // re-run OAuth (--auto-confirm); same single flight and cancel
    func remove(_ id: RemoteID) async throws                           // caller guarantees: unmounted, queue empty
    func rename(_ id: RemoteID, displayName: String) async throws      // display only; id never changes
    func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage?        // `rclone about <id>: --json`; call ONLY while <id> is not mounted (mounted: RcClienting.about, §3.4)
}
public struct SpaceUsage: Codable, Equatable, Sendable { public var total, used, free, trashed, other: Int64? }   // `other`: Drive quota used outside Drive (Gmail, Photos)
```
Behaviour:
- `RemoteID` is a slug generated from the display name and made unique. It never changes, because the VFS cache path and pending uploads are keyed by the remote name [R3] (see the `vfs/stats` `path` example).
- **`add` runs two commands, always in this order** (verified, review round 1):
  1. `rclone config encryption set` on the **not-yet-existing** `<id>.conf` (§4.4). This writes an empty encrypted file with mode 0600. The helper is called once, with `RCLONE_PASSWORD_CHANGE=1`.
  2. `rclone config create` into that file. The file stays encrypted, and the plain path string was absent from it.
  - A failure of step 1 is a hard error: `.rcloneFailed`. **There is no create-then-encrypt fallback**, because `config create` into a new file writes **plaintext** (verified).
  - **The exit code of step 1 cannot be trusted** (build: S5-contracts.md; backlog S5 first-pass entry). When the password helper fails, `config encryption set` still **exits 0** and leaves an **empty, unencrypted** file, and its `password command failed` line goes to **stdout**, not stderr. So `RemoteStore` judges step 1 by three things: no config-password failure line on **either** stream (`AuthOutputParser.isConfigPasswordFailure`), and the file's first content line starting with the marker. Only then does step 2 run.
  - **The encrypted file does not start with the marker.** rclone writes a comment line `# Encrypted rclone configuration File`, a blank line, then `RCLONE_ENCRYPT_V0:` (build: S5-contracts.md). The check skips comment and blank lines before looking for `RCLONE_ENCRYPT_V0:`.
- `add` reads stdout and stderr line by line. It turns the auth URL into `.openBrowser`. rclone also tries to open the browser itself; the app opens the URL with `NSWorkspace` only if the user presses *Open the browser again* *(Design)*. `.waitingForBrowser` follows `.openBrowser` at once, so `AddRemoteFlow.reduce` keeps the URL in `AddRemoteFlowState.signingIn(_, browserURL:)` and the button stays for the whole wait (Δ47). The URL is never logged or shown.
- **`config create` stdout is secret.** On success rclone prints the finished remote section to stdout. Verified: `[fd2]` / `type = alias` / `remote = …`. For Drive and Dropbox that section includes `client_id`, `client_secret` and `token = {…}`. `AuthOutputParser` therefore keeps only two kinds of line: the auth-URL line and the "address already in use" line. Raw stdout/stderr lines are never logged, stored or shown. `SecretLeakTests` include that INI section as a fixture. The same rule covers `config reconnect`.
- It times out after 5 minutes, sends SIGTERM and deletes the half-written `<id>.conf`. 08 D2 proposed 10 minutes; we keep 5 (the `signInTimeout` default in S5), because no evidence favours either and it avoids an interface change.
- Port 53682 is fixed by rclone [R5][R6], so only one sign-in can run at a time. "address already in use" maps to `.oauthPortBusy`.
- **Single flight** (08 D2). `RemoteStore` is an actor and runs at most one OAuth child (`config create` or `config reconnect`) app-wide. A second `add` or `reconnect` while one is in flight finishes at once with `.oauthPortBusy` ("Another sign-in is still open"), without launching rclone. The one exception is a flight whose consumer has cancelled and which is only stopping its child (SIGTERM, SIGKILL after `terminateGrace`, then deleting the half-written file): a new `add` or `reconnect` waits for that flight to end, then runs, so *Sign in* pressed right after *Cancel* is not turned down by our own leftover child (Δ48). The flight ends once its child has exited and closed its output, usually within `terminateGrace` of the SIGTERM. That is not guaranteed: a grandchild that holds rclone's output open (the password helper at a Keychain question) keeps it going. So the wait is bounded: after `RemoteStore.cancelledFlightWait` (`terminateGrace` + 2 s) on the injected clock the new flight finishes with `.oauthPortBusy` ("Another sign-in is still open"), without launching rclone. Cancelling the waiting flight ends its wait at once with a cancel; it launches nothing, and the slot stays free for the next. Only the owner's ticket can mark the slot as stopping or free it (`Flight`), so a late cancel from an ended flight or from a waiter never lets a new flight in while one is really running.
- **Cancel** = the caller cancels the task that consumes the stream. The stream's termination handler marks the flight as stopping and cancels the flight's task. `runOAuth`'s cancellation handler then sends SIGTERM to the child (SIGKILL after `terminateGrace`), and for `add` the catch in `performAdd` deletes the half-written `<id>.conf` before the slot is freed. `reconnect` never deletes a file. Once rclone has finished and the flight is saving, there is nothing left to cancel: the save completes without a pause. A timeout is reported as `.browserTimedOut` ("Sign-in timed out").
- Secrets travel only as `key=value` argv to `config create`. They are never logged, because `ProcessSpec.redactedDescription` masks them (§5.3 discusses the argv exposure).
- `spaceUsage` runs a second rclone process on `<id>.conf`. It is used **only while the remote is unmounted**. A mounted remote gets its usage from its own rc (`RcClienting.about(fs: "<id>:")`, verified over a mount's rc), so two processes never refresh and rewrite the same OAuth token. That race is UNVERIFIED, but the cost of avoiding it is zero.
- `RemoteIndex` (`remotes.json`) stores the `RemoteRecord`s, which hold no secrets.
- **Local remotes carry their folder in `RemoteRecord.rootPath`** (build: S5-contracts.md). A named `local` remote has no root option, and its bare `<id>:` means **rclone's working directory**, not the folder the user chose. So `add(.local)` stores the folder's standardized absolute path in `rootPath` (persisted in `remotes.json`; the key is omitted when nil, and an older file without it loads as nil), and the mount source is `<id>:<rootPath>` (§4.2). Drive and Dropbox records keep `rootPath == nil`, so their source stays `<id>:`. The conf also keeps `description=<path>`, which `listremotes --long` shows; it is redundant but harmless. A folder path is not a secret, so plain `remotes.json` is acceptable. I2 proves the trap: `rclone lsf <id>:` with the working directory set to scratch lists the scratch folder, while `<id>:<rootPath>` lists the chosen folder.
- **S5 as built** (build: S5-contracts.md): `RemoteStore.terminateGrace` is 5 s; `isSignInInFlight` is `nonisolated`. `spaceUsage(id)` returns nil **without running rclone** while `run/<id>.json` exists. `PasswordHelper` exits 0 (printed), 1 (unavailable) or 64 (called without the flag). `KeychainSecretStore` throws `KeychainError(status)` and is exercised only by I5, which has not been run yet.

### 3.4 RcClient

```swift
public struct RcEndpoint: Equatable, Sendable {
    public var port: UInt16          // host is always 127.0.0.1
    public var user: String          // 16 random URL-safe chars
    public var password: String      // 32 random URL-safe chars
    public static func random(portAllocator: any PortAllocating) throws -> RcEndpoint
}
public protocol PortAllocating: Sendable { func freeLoopbackPort() throws -> UInt16 }  // bind :0, read, close

public struct QueueItem: Codable, Equatable, Sendable {      // vfs/queue [R3]
    public var name: String; public var id: Int; public var size: Int64
    public var expiry: Double; public var tries: Int; public var delay: Double; public var uploading: Bool
}
public struct VfsStats: Codable, Equatable, Sendable {      // vfs/stats [R3]
    public var fs: String
    public var diskCache: DiskCache?
    public struct DiskCache: Codable, Equatable, Sendable {
        public var bytesUsed: Int64; public var erroredFiles: Int; public var files: Int
        public var outOfSpace: Bool; public var path: String; public var uploadsInProgress: Int; public var uploadsQueued: Int
        public var pathMeta: String     // vfsMeta dir; with `path`, the ONLY dirs CacheJanitor may delete (§4.3)
    }
}
public struct CoreStats: Codable, Equatable, Sendable {     // core/stats [R3]
    public var bytes: Int64; public var errors: Int; public var fatalError: Bool; public var retryError: Bool
    public var lastError: String?   // only present once an error happened; STICKY for the process lifetime: classify only when `errors` grows
    public var speed: Double; public var transfers: Int
    public var transferring: [Transfer]?
    public struct Transfer: Codable, Equatable, Sendable {
        public var name: String; public var size: Int64; public var bytes: Int64; public var percentage: Int?; public var speed: Double?
    }
}
public enum RcError: Error, Equatable, Sendable { case unreachable, unauthorized, http(status: Int, body: String), decoding(String) }

public protocol RcClienting: Sendable {
    func pid() async throws -> Int32                                    // core/pid → {"pid": Int} (verified) — health check
    func version() async throws -> String                               // core/version
    func coreStats() async throws -> CoreStats                          // core/stats {short:false}
    func vfsStats() async throws -> VfsStats                            // vfs/stats
    func vfsQueue() async throws -> [QueueItem]                         // vfs/queue → {"queue": [...]}; empty is {"queue": []} (verified)
    func setQueueExpiry(id: Int, expiry: Double) async throws           // vfs/queue-set-expiry; expiry = seconds from now
    func refresh(dirs: [String], recursive: Bool) async throws          // vfs/refresh: dirs → keys "dir","dir2",…; empty = root; recursive → "recursive":"true" (STRING)
    func about(fs: String) async throws -> SpaceUsage                   // operations/about {"fs":"<id>:"} → {free,total,used} (verified; Drive adds `other`, UNVERIFIED here); used while mounted
    func quit() async throws                                            // core/quit
}
public protocol RcClientMaking: Sendable { func client(for endpoint: RcEndpoint) -> any RcClienting }
```
- Every call is `POST http://127.0.0.1:<port>/<command>` with a JSON body and `Authorization: Basic …` [R3] (06 §3.1). Timeouts:
  - 2 s for `core/pid`;
  - 120 s for `refresh(…, recursive: true)`, because a whole-tree refresh of a large drive can take long (`_async` is UNVERIFIED and not used);
  - 10 s for the rest.
- **Pins verified in review round 1** (nfsmount over the mount's own rc; S2 fixtures copy these):
  - `core/pid` → `{"pid": 83889}`.
  - An empty queue is `{"queue": []}`.
  - `operations/about {"fs":"<id>:"}` → `{"free","total","used"}`. `SpaceUsage.trashed` stays optional.
  - Idle `core/stats {"short":false}` has **no** `lastError` and **no** `transferring` key, so both stay optional. `speed` arrives as the JSON integer `0` and must decode into `Double`.
  - `vfs/refresh {"dir":"sub"}` → `{"result":{"sub":"OK"}}`.
  - `vfs/stats.diskCache` carries `path` and `pathMeta`.
  - `serve webdav` exposes the same `vfs/*` calls.
  - **Correction (build: I1-exit-code-finding.md):** review round 1 recorded that `serve webdav` exits 0 on SIGTERM. Measured over 25 runs of I1, it exits **0 or 143 at random** (15 × 0, 10 × 143; a standalone harness gave 10–45 % 143 per batch, whether SIGTERM came 0 s, 0.5 s or 2 s after `core/pid` answered). Two goroutines race when the signal arrives: rclone's signal handler runs the exit hooks and calls `os.Exit(128+15)`, while the serve command returns normally once its server is closed. Both outcomes log `Signal received: terminated`; only the 143 runs also log `Exiting...`.
- Wire details verified in 06 §3.2 and §6:
  - Errors come back as JSON `{"error","input","path","status"}` with HTTP 400, 404 or 500.
  - **401 is `text/plain`**, so check the status code before decoding.
  - `vfs/refresh` needs `"recursive":"true"` **as a string**; a bool gives 500.
  - `vfs/stats.opt` holds durations as int nanoseconds; we don't decode `opt`.
  - With no VFS active, `vfs/*` returns 500 `no VFS active`, which maps to `.http(500, …)` and means "not mounted yet".
- Each process has a single VFS, so the `fs` parameter is omitted. The rc docs allow this "if there is only one VFS in use" [R3].
- **rc auth covers every call.** With `RCLONE_RC_USER`/`RCLONE_RC_PASS` set, unauthenticated `vfs/stats`, `vfs/queue` and `core/stats` get `401 Unauthorized` (verified, review round 1). rc help's `NoAuth` flag only means "callable when no rc auth is configured", and we always configure it.
- **Unmount does not use rc.** For a CLI-started mount, `mount/unmount` returns 500 "mount not found" (06 §3.3, §6 item 5, verified).
  - We unmount by SIGTERM, after the drain when the user waited for it (§3.5 `draining` → `unmounting`). The process exits with 143 in about 0.18 s (06 §4.3–4.4).
  - **Rule: after our own SIGTERM, exit 0 and exit 143 both mean a clean stop.** The race behind `serve webdav`'s random code sits in rclone's shared signal path, so it very likely affects `mount` and `nfsmount` too, even though 06 only saw 143 there (build: I1-exit-code-finding.md). Nothing that follows a SIGTERM we sent may treat 0 or 143 as abnormal (§3.5). I1 accepts both, and also requires `Signal received: terminated` in the log and no `panic:`.
  - `core/quit` is only used for orphans (F15). 06 also showed that `mount/mount` with `mountType:"nfsmount"` works over rc, which contradicts 05 §2(e). The single-`rcd` design stays a later option; v0.1 keeps one CLI process per remote for isolation.
- **S2 as built** (build: S2-contracts.md):
  - `RcClient.init(endpoint:session:timeouts: RcTimeouts = .standard)` and `RcClientFactory.init(session:timeouts:)`. `RcTimeouts.standard` holds the three timeouts above.
  - A **timeout maps to `.unreachable`**; `RcError` has no timeout case. Task cancellation throws `CancellationError`, not an `RcError`.
  - Any 401 → `.unauthorized` after **exactly one** request. CFNetwork re-sent the request on a 401 with `Www-Authenticate`, so the client cancels the Basic challenge.
  - `.http(status:body:)` carries the envelope's `error` **string**, not the whole JSON; a non-JSON body is kept as trimmed text capped at 1 KiB. "Not mounted yet" is `.http(500, b)` with `b.hasPrefix("no VFS active")`.
  - **`vfs/refresh` reports a per-directory failure with HTTP 200**, e.g. `{"result":{"gone":"file does not exist"}}` (seen live in I1). `RcClient` throws `.http(status: 200, body: "vfs/refresh gone: file does not exist")` for the first failing dir in key order.
  - `.decoding(msg)` names the command, coding path and expected type, never the payload. Bodies are compact JSON with sorted keys; commands without parameters send `{}` and no `fs`.
  - The rc password travels only in the `Authorization` header, is scrubbed from every error text, and `RcClient` logs nothing. `serve webdav`'s INFO log prints `Using --user <rc user> --pass XXXX`: the rc **user** reaches the log, the password does not.
  - `LoopbackPortAllocator` binds 127.0.0.1:0, reads the port and closes; another process can take the port before rclone binds it, which is the `.portInUse` relaunch path (§3.5).

### 3.5 MountManager (+ MountCommandBuilder, MountReducer, MountPointGuard, ExitClassifier)

```swift
public enum MountRoute: String, Codable, Sendable { case fuseTFSKit, fuseTNFS, macFUSEFSKit, nfsmount }   // c1, c1n, c2, a

public struct MountPlan: Equatable, Sendable {
    public var remoteID: RemoteID
    public var mountPoint: URL
    public var route: MountRoute
    public var rc: RcEndpoint
    public var spec: ProcessSpec
}
public protocol MountCommandBuilding: Sendable {
    func plan(remote: RemoteRecord, route: MountRoute, runtime: FuseRuntime?, rclone: RcloneInstall,
              settings: FlashDriveSettings, paths: AppPaths, rc: RcEndpoint, helperExecutable: URL) throws -> MountPlan
    /// The route rule below. nil = no usable route (→ blocked(.noFuseRuntime)). Pure; also used by AppEnvironment for the checklist.
    func route(for report: FuseRuntimeReport, settings: FlashDriveSettings) -> MountRoute?
}

public enum Prerequisite: Error, Equatable, Sendable {   // `Error` and `mountPointUnavailable` added in S9b (§15, Δ41, Δ42)
    case rclone(RcloneProblem), noFuseRuntime, extensionDisabled(FuseRuntimeKind),
         mountPointNotEmpty(URL), mountPointIsFile(URL), configPasswordUnavailable,
         staleMountNotCleared(URL),         // moved here from MountError: only checkPrerequisites can find it
         mountPointUnavailable(URL, detail: String)   // folder can't be created, or a name the builder refused; detail is log-only
}
public enum MountHealth: Equatable, Sendable { case healthy, offline, authExpired, rateLimited, quotaExceeded, cacheFull }
public enum MountError: Error, Equatable, Sendable {
    case mountTimeout, rcUnreachable, volumeVanished, authExpired, spuriousUnmount,
         unknownRemote(summary: String), usageError(summary: String),
         exited(code: Int32, summary: String),
         fuseInitRace                       // FUSE-T start race (07 D1); its own case so the supervisor can leave it out of `history`
}
public enum UnmountReason: Equatable, Sendable { case user, quit, clearCache, remoteRemoved, settingsChanged, reconnect }

/// Why an rclone child exited. Produced by ExitClassifier from the JSON log (NOT stderr: with --log-file, stderr stays empty; review round 1).
public enum ExitCause: Equatable, Sendable {
    case portInUse, configPasswordUnavailable, fuseMissing, mountPointMissing, unknownRemote,
         authExpired, usageError, unmountDetected, signalled(Int32), other,
         fuseInitRace                       // "mount stopped before calling Init" WITHOUT "cannot find FUSE" (07 D1)
}
public struct ExitReport: Equatable, Sendable {
    public var code: Int32                 // exit status, or 128+signal (§3.0)
    public var cause: ExitCause
    public var logSummary: String          // redacted msg of every error/critical log line since launch, + plain-text stderr; ≤ 2 KB
    public var mountStillPresent: Bool     // mountEntry(at: mountPoint) != nil, checked right after exit
    public var lastKnownPending: Int       // vfs/queue count from the last successful poll (0 if none)
}
/// Where a stop that FlashDrive started will end once the process has really exited.
public enum StopNext: Equatable, Sendable {
    case backoff(last: MountError)         // → backingOff, or failed(last) if the restart window is exhausted
    case unmounted(UnmountReason)
    case remount(UnmountReason)            // settingsChanged / reconnect → preparing
    case failed(MountError)
    case blocked(Prerequisite)
}

public enum MountPhase: Equatable, Sendable {            // "MountState" in review notes
    case unmounted(lastKnownPending: Int)
    case blocked(Prerequisite)
    case preparing                                       // locate rclone, detect runtime, choose route, guard mount point
    case starting(attempt: Int)                          // process launched; waiting for volume + rc
    case mounted(MountHealth)
    case draining(remaining: Int, reason: UnmountReason) // eject/restart with wait; remaining = -1 until the first poll
    case unmounting(UnmountReason)                       // SIGTERM sent after drain or "Eject now"; 10 s watch
    case unmountStuck(UnmountReason)                     // still running/mounted 10 s after SIGTERM; only Force or exit leave
    case stopping(next: StopNext)                        // SIGTERM sent on a failure path; SIGKILL + force-unmount after 5 s
    case backingOff(attempt: Int, until: Date, last: MountError)
    case failed(MountError)                              // process is gone; needs the user; no auto-retry
}
public struct MountStatus: Equatable, Sendable {
    public var remoteID: RemoteID; public var phase: MountPhase; public var mountPoint: URL; public var route: MountRoute?
}

public protocol MountManaging: Sendable {
    var updates: AsyncStream<[RemoteID: MountStatus]> { get }
    func statuses() async -> [RemoteID: MountStatus]
    func mount(_ id: RemoteID) async                                   // also "Retry" / "Retry now"
    func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async   // wait: draining → unmounting
    func forceEject(_ id: RemoteID) async                              // force-unmount now; SIGKILL after 5 s
    func unmountAll(reason: UnmountReason) async                       // no drain: callers drain first (QuitCoordinator)
    func restart(_ id: RemoteID, reason: UnmountReason) async          // .settingsChanged waits for the drain; .reconnect does not
    func recheckBlocked() async                                        // environment changed: every blocked remote → preparing
    func rcClient(for id: RemoteID) async -> (any RcClienting)?
    func report(_ id: RemoteID, health: MountHealth) async            // from ActivityMonitor
    func handle(_ event: SystemEvent) async                           // sleep / wake / network
    func adoptOrCleanOrphans() async                                  // at launch, from runDir records
}
```

**Route rule** (`MountCommandBuilding.route`, pure; S3). The runtime is `report.preferred(settings.preferredRuntime)`.
1. FUSE-T → `fuseTNFS` if `settings.useFuseTNFSBackend`, else `fuseTFSKit`.
2. macFUSE → `macFUSEFSKit`.
3. No runtime → `nfsmount` if `settings.allowNFSFallback`, else `nil`, which means `blocked(.noFuseRuntime)`.

`allowNFSFallback` is set only by the consented checklist action or by Settings (§6.4). It is never set automatically.

**MountCommandBuilder as built** (build: S3-contracts.md, S5-contracts.md). `init(home: URL, temporaryDirectory: URL)`; it is pure.
- `plan(...)` throws `MountCommandBuilderError`: `.runtimeMismatch(route:runtime:)` (c1/c1n need FUSE-T, c2 needs macFUSE; `.nfsmount` ignores the runtime) or `.invalidDisplayName(String)` (empty, `.`, `..`, or containing `/` or NUL). A throw is a FlashDrive bug. S3 suggests S4 maps it to `failed(.usageError(summary:))`; S4's in-progress build maps it to `.rclone(.unrunnable)` for lack of a closer `Prerequisite` (S4's request in the fleet's archived `requests.md`; proposal in §15).
- The caller passes `report.preferred(settings.preferredRuntime)` as the runtime.
- `mountPoint = settings.mountRoot/<displayName>`; `spec.currentDirectory` is nil; `spec.qualityOfService = .userInitiated` on every route.
- **Mount source** = `MountCommandBuilder.source(for:)` = `"<id>:" + (rootPath ?? "")`, one unquoted argv element, on every route (e.g. `photos:/path/to/My Photos`, `gdrive:`). **S4 must pass the `RemoteRecord` exactly as `RemoteStore.list()` or `.finished(record)` returns it**; a record rebuilt from the id alone loses `rootPath`, and a local remote would mount rclone's working directory (§3.3).

`checkPrerequisites` reports `.extensionDisabled(kind)` for an FSKit route when `report.extensionState[kind] == .disabled` (advisory). The MountProbe result shown in the checklist is authoritative.

**MountReducer: a pure state machine.** It is a free function with no side effects. Every transition is table-tested.

```swift
public enum MountEvent: Equatable, Sendable {
    case mountRequested, environmentChanged,
         prerequisitesOK(MountPlan), prerequisiteFailed(Prerequisite),
         launched(pid: Int32), startupConfirmed, startTimedOut,
         processExited(ExitReport),
         rcUnhealthy, volumeVanished, healthReported(MountHealth),
         ejectRequested(wait: Bool, reason: UnmountReason), restartRequested(reason: UnmountReason, wait: Bool),
         drainProgress(remaining: Int), queueDrained, forceRequested,
         unmountTimedOut, stopWatchFired, retryTimerFired,
         wake, networkLost, networkRestored
}
public enum MountEffect: Equatable, Sendable {
    case checkPrerequisites, launch(MountPlan), writeRunRecord, deleteRunRecord,
         startStartupWatch(timeout: Duration), startHealthPolling(every: Duration), stopHealthPolling,
         flushQueueNow, startDrainPolling(every: Duration), stopDrainPolling,
         signal(ProcessSignal), startStopWatch(timeout: Duration), startUnmountWatch(timeout: Duration),
         forceUnmount, clearStaleMount,                 // the supervisor knows its own mount point
         scheduleRetry(at: Date), cancelRetry, refreshRoot
}
public struct RestartPolicy: Equatable, Sendable {
    public var baseDelay: Duration = .seconds(2); public var maxDelay: Duration = .seconds(60)
    public var maxAttemptsInWindow: Int = 5; public var window: Duration = .seconds(600)
    public var settleAfterUnmount: Duration = .seconds(5)   // no launch on a mount point sooner after its last exit (07 D1)
    public var fuseStartupTimeout: Duration = .seconds(60)  // startup watch on c1, c1n, c2 (07 D1; FUSE timings UNVERIFIED)
    public var nfsStartupTimeout: Duration = .seconds(20)   // startup watch on route a (06 §4.3: mounted in 79–102 ms)
    public var uncountedInitRaces: Int = 3                  // fuseInitRace backoffs per window left out of `history`
}
public func reduceMount(_ s: MountPhase, _ e: MountEvent, now: Date, history: [Date],
                        policy: RestartPolicy) -> (MountPhase, [MountEffect])
```

**Definitions used by the table.**
- `k` = number of `history` dates inside `policy.window`, plus 1. The supervisor appends `now` to `history` each time it enters `backingOff`, **except** for `backingOff(_, _, .fuseInitRace)` while fewer than `policy.uncountedInitRaces` such entries fall inside the window. The supervisor keeps that small count itself (07 D1).
- **startupTimeout(route)** = `policy.nfsStartupTimeout` for `.nfsmount`, else `policy.fuseStartupTimeout`. Reconciliation: 06 §4.3 measured only nfsmount (79–102 ms), so route a keeps 20 s. The FUSE routes take the field-evidenced 60 s (07 L1), since 06 could not time them.
- **Settle after unmount** (07 D1). The supervisor records `lastExitAt` for its mount point: the moment a `processExited` arrives, or a `clearStaleMount`/`forceUnmount` finishes. It is **not** the moment SIGTERM is sent. So a stop through `stopping`, `unmounting` or `unmountStuck` counts from the real exit. The `checkPrerequisites` effect then reports its result no earlier than `lastExitAt + policy.settleAfterUnmount`. The reducer is unchanged: `preparing` simply lasts up to 5 s longer. This covers every path into a launch: retry, *Retry now*, `.reconnect`, `.settingsChanged`, `.clearCache` and wake. If the phase changes during the wait, the late result is ignored like any other stale effect result. Whether the FUSE-T race is per mount point or global is UNVERIFIED (§11).
- **backoff(e)** means `backingOff(k, now + min(baseDelay·2^(k−1), maxDelay), e)` with effect `scheduleRetry`. If `k > maxAttemptsInWindow`, it means `failed(e)` instead.
- **next(r)** is `.remount(r)` for `r ∈ {.settingsChanged, .reconnect}`, else `.unmounted(r)`.
- **resolve(n, x)** is where `stopping(next: n)` lands when `processExited(x)` arrives:
  - `.backoff(e)` → **backoff(e)**;
  - `.unmounted` → `unmounted(x.lastKnownPending)`;
  - `.remount` → `preparing` + `checkPrerequisites`;
  - `.failed(e)` → `failed(e)`;
  - `.blocked(p)` → `blocked(p)`.
- **stop(n)** means effects `stopHealthPolling, stopDrainPolling, signal(.terminate), startStopWatch(5 s)` and phase `stopping(next: n)`.
- **Exit effects** (on every `processExited` row): `deleteRunRecord, stopHealthPolling, stopDrainPolling`, plus `clearStaleMount` when `x.mountStillPresent`. A SIGKILL or an NFS "unmount detected" leaves a stale mount; review round 1 verified that `/sbin/umount` clears it without sudo.
- **Invariant (finding 2):** `preparing`, `starting`, `backingOff`, `blocked`, `failed` and `unmounted` are reachable from a running process only through `processExited`. So a new launch can never overlap the old process on the same VFS cache (SETUP §6.5). `stopping` and `unmountStuck` always end, because SIGKILL always produces an exit.
- **Drain cap:** the reducer has no drain timeout.
  - A user eject shows *Eject now* for the whole drain.
  - QuitCoordinator caps quit at 10 min (F8).
  - A drain while offline simply waits; the row says "Offline".
- **Reasons:** `.clearCache`, `.remoteRemoved`, `.user` and `.quit` end in `unmounted`. CacheJanitor needs that window to delete, then calls `mount`. `.settingsChanged` and `.reconnect` end in `preparing`.
- Timer events carry no payload. The supervisor cancels a phase's timers whenever the phase changes, so a late timer never reaches the reducer.
- **Unmount timers, and when `unmountAll` returns** (fix/rig-teardown, merged 2026-11-28). After SIGTERM the unmount watch waits 10 s; a stuck unmount is then forced, and SIGKILL follows 5 s later. After rclone has exited, the supervisor may still run `forceUnmount` or `clearStaleMount` (`/usr/sbin/diskutil unmount force`, `/sbin/umount`), each with a 15 s timeout, while the phase already reads `unmounted`.
  - **Before:** `unmountAll` returned once no rclone ran and the phase allowed no process. So it could return while one of those commands still held the mount, and a quit (`QuitCoordinator.finalize()`, S8) could end with the volume still mounted.
  - **Now:** for each remote it also waits until no force-unmount or stale-mount command it started is still running (`MountSupervisor.waitForUnmountCommands()`, the same tasks `startPrerequisites` already waits for). That costs at most one more command, up to 15 s, in the worst case. A `diskutil umount force` that rclone itself started and left behind when it was killed (parent pid 1) is not FlashDrive's and is not waited for.
  - **When it matters:** under load macOS can be slow to let go of a freshly mounted NFS volume. In 40 stop cycles with other NFS mounts busy, rclone took more than 4 s to exit after SIGTERM in about a quarter, and twice 15 s, which is when the 10 s watch and the forced unmount come into play. The cache mode made no difference. So an eject or quit normally takes a second or two, but can take up to about half a minute when the Mac is busy with other network volumes. A user's eject is not forced by itself: after 10 s its row reads "Files still open" with *Force eject*, even when no file is open, and it usually ends on its own a few seconds later.
  - Unit test: `MountTeardownTests` (`unmountAllWaitsForTheStaleMountClearItStarted`: it fails without the wait and passes with it). The integration rig's own "gone" check waits up to 45 s, because rclone's orphaned `diskutil` can outlive it by about 20 s.

Transition table. Anything not listed is ignored and logged at debug level.

| From | Event | To | Effects |
|---|---|---|---|
| unmounted / failed / blocked | mountRequested | preparing | checkPrerequisites |
| blocked | environmentChanged | preparing | checkPrerequisites |
| blocked / failed / preparing | ejectRequested(_, _) | unmounted(0) | — |
| blocked / failed | restartRequested(_, _) (e.g. *Sign in again* after `failed(.authExpired)`, F4) | preparing | checkPrerequisites |
| backingOff | restartRequested(_, _) | preparing | cancelRetry, checkPrerequisites |
| preparing | prerequisiteFailed(p) | blocked(p) | — |
| preparing | prerequisitesOK(plan) | starting(k) | launch(plan), startStartupWatch(startupTimeout(plan.route)) (60 s on c1/c1n/c2, 20 s on a) |
| starting(n) | launched(pid) | starting(n) | writeRunRecord |
| starting(n) | prerequisiteFailed(p) (the launch itself threw, e.g. `executableMissing`) | blocked(p) | — |
| starting(n) | startupConfirmed. The startup watch sends it only when `mountEntry(at:)` exists **and** `core/pid` answers: rc answers ~40 ms in, but the mount can still fail afterwards (06 §6 item 2) | mounted(.healthy) | startHealthPolling(5 s) |
| starting(n) | startTimedOut | stopping(.backoff(.mountTimeout)) | stop |
| starting(n) | ejectRequested(_, r) | stopping(.unmounted(r)) | stop |
| starting(n) / mounted(h) | processExited(x) | per the **exit table** below | exit effects |
| mounted(h) | healthReported(h′) | mounted(h′) | — |
| mounted(h) | rcUnhealthy (the health poller sends it after 3 consecutive failed `core/pid` polls, or at once on wake) | stopping(.backoff(.rcUnreachable)) | stop |
| mounted(h) | volumeVanished (health poll: rc answers but `mountEntry(at:)` is gone on **2 checks ≥ 10 s apart**; 07 D2. Gate: until M-16 shows that a Finder eject on FSKit makes rclone exit by itself, this row stands. If M-16 shows rclone stays alive, S4 changes the target to `stopping(.unmounted(.user))`, which respects F10; no interface change either way) | stopping(.backoff(.volumeVanished)) | stop |
| mounted(h) | networkLost | mounted(.offline) | — (rclone keeps the queue and retries itself) |
| mounted(.offline) | networkRestored | mounted(.healthy) | refreshRoot |
| mounted(h) | wake | mounted(h) | refreshRoot (after the health check; see §7) |
| mounted(h) | ejectRequested(wait: true, r) / restartRequested(r, wait: true) | draining(−1, r) | flushQueueNow, startDrainPolling(1 s) |
| mounted(h) | ejectRequested(wait: false, r) / restartRequested(r, wait: false) | unmounting(r) | stopHealthPolling, signal(.terminate), startUnmountWatch(10 s) |
| draining(m, r) | drainProgress(m′) (each drain poll also re-applies expiry −1e9 to items that arrived since, as part of the poll) | draining(m′, r) | — |
| draining(m, r) | queueDrained (the poller sends it only when `vfs/queue` is `[]` **and** `uploadsQueued == 0 && uploadsInProgress == 0`; 06 §4.4) | unmounting(r) | stopDrainPolling, stopHealthPolling, signal(.terminate), startUnmountWatch(10 s) |
| draining(m, r) | ejectRequested(wait: false, _) ("Eject now") | unmounting(r) | stopDrainPolling, stopHealthPolling, signal(.terminate), startUnmountWatch(10 s) |
| draining(m, r) | forceRequested | stopping(next(r)) | stop + forceUnmount |
| draining(m, r) / unmounting(r) / unmountStuck(r) | processExited(x) (any code; after our own SIGTERM, 0 and 143 are both a clean stop because rclone's exit code races (build: I1-exit-code-finding.md), and 130 after SIGINT. Ignore "critical"/"FAILED" log text on shutdown, which 06 §5 saw as false alarms; trust the exit and the mount table) | resolve(next(r), x) | exit effects |
| unmounting(r) | unmountTimedOut (process alive or mount present 10 s after SIGTERM) | unmountStuck(r) | — (UI offers *Force eject*) |
| unmounting(r) / unmountStuck(r) | forceRequested | stopping(next(r)) | forceUnmount, startStopWatch(5 s) |
| unmountStuck(r) | mountRequested | unmountStuck(r) | — (refused: the old process may still own the VFS cache; SETUP §6.5) |
| stopping(n) | processExited(x) | resolve(n, x) | exit effects |
| stopping(n) | stopWatchFired | stopping(n) | signal(.kill), forceUnmount (SIGKILL always produces an exit) |
| stopping(n) | forceRequested | stopping(n) | forceUnmount, signal(.kill) |
| stopping(n) | ejectRequested(_, r) | stopping(.unmounted(r)) | — (the stop is already running; only where it ends changes) |
| backingOff | retryTimerFired | preparing | checkPrerequisites |
| backingOff | mountRequested ("Retry now") | preparing | cancelRetry, checkPrerequisites |
| backingOff | networkLost | backingOff (timer cancelled) | cancelRetry |
| backingOff | networkRestored | preparing | checkPrerequisites |
| backingOff | ejectRequested(_, _) | unmounted(0) | cancelRetry |

**Exit table** for `processExited(x)` from `starting` or `mounted`. Rows are checked top to bottom. `x.cause` comes from `ExitClassifier`.

| Condition | To |
|---|---|
| `x.cause == .portInUse` (only the rc port can collide; `--addr 127.0.0.1:0` picks the NFS port itself) | preparing + checkPrerequisites. This re-plans with a fresh `RcEndpoint` and is **not** appended to `history` |
| `.configPasswordUnavailable` | blocked(.configPasswordUnavailable) |
| `.fuseInitRace` (07 D1; checked before `.fuseMissing`) | `backingOff(k, now + policy.settleAfterUnmount, .fuseInitRace)` with scheduleRetry: a fixed 5 s delay instead of the doubling one. The first `uncountedInitRaces` per window are not appended to `history`. Later ones are, so a race that never clears ends in `failed(.fuseInitRace)` when `k > maxAttemptsInWindow` |
| `.fuseMissing` | blocked(.noFuseRuntime) |
| `.authExpired` | failed(.authExpired) |
| `.unknownRemote` | failed(.unknownRemote(summary: x.logSummary)) |
| `.usageError` (exit 2; a FlashDrive bug, logged as such) | failed(.usageError(summary: x.logSummary)) |
| (`x.code == 0` or `.unmountDetected`) and **not** `x.mountStillPresent` | unmounted(x.lastKnownPending). F10: ejected outside FlashDrive; not auto-remounted |
| (`x.code == 0` or `.unmountDetected`) and `x.mountStillPresent` | **backoff(.spuriousUnmount)**. F17: under route a, another NFS client's unmount made rclone exit (verified) |
| `.mountPointMissing` (the guard recreates the folder) | preparing + checkPrerequisites. It **counts** as an attempt: appended to `history`, and if `k > maxAttemptsInWindow` → `failed(.exited(code: x.code, summary: x.logSummary))` |
| `.signalled` (a crash, e.g. SIGKILL → 137), `.other` (unclassified exit 1) | **backoff(.exited(code: x.code, summary: x.logSummary))** |

The `MountManager` actor owns one `MountSupervisor` per remote. A supervisor runs effects with `ProcessRunning`, `RcClientMaking`, `FileSystemProbing` and `Clock`, and turns process exits, timers and polls back into events.
- **Who produces each event:**
  - `MountManaging.mount` → `mountRequested`.
  - `recheckBlocked` → `environmentChanged`.
  - `eject` → `ejectRequested`, and `unmountAll` → `ejectRequested(wait: false, …)` for each remote.
  - `restart` → `restartRequested(r, wait: r == .settingsChanged)`.
  - `forceEject` → `forceRequested`.
  - `report` → `healthReported`.
  - `handle(.didWake)` → `wake`, `handle(.networkLost)` → `networkLost`, `handle(.networkRestored)` → `networkRestored`; `willSleep` is ignored.
  - The `checkPrerequisites` effect → `prerequisitesOK` or `prerequisiteFailed`.
  - `launch` → `launched`, or `prerequisiteFailed(.rclone(.unrunnable/.notFound))` if `ProcessRunning.launch` throws.
  - The startup watch → `startupConfirmed` / `startTimedOut`.
  - The health poller → `rcUnhealthy` / `volumeVanished`. Every 5 s it calls `core/pid` **and** `mountEntry(at:)` (mount table only, never a stat into the volume; §6 intro). It sends `volumeVanished` after 2 misses at least 10 s apart while rc still answers, and the same debounce applies on wake (07 D2). A poll still in flight makes the next tick skip, not queue (08 D5).
  - The drain poller → `drainProgress` / `queueDrained`.
  - The three timers → `unmountTimedOut`, `stopWatchFired`, `retryTimerFired`.
  - Process exit → `processExited`.
- **ExitClassifier** (S4, `Mount/ExitClassifier.swift`, concrete) turns an exit into `ExitReport`.
  - **Input:** the process's own `<logsDir>/<id>.log`, read from the byte offset recorded at launch, following rotation; only `error`/`critical` lines are used. Plain-text stderr lines are included too, because usage errors and pre-logging lines are not JSON (06 §6 item 11).
  - **Verified match strings** (06 §5 and review round 1):
    - `portInUse`: `Failed to start remote control` with `address already in use`.
    - `configPasswordUnavailable`: `password command failed` or `unable to decrypt configuration`.
    - `fuseMissing`: `cgofuse: cannot find FUSE`. 06 §5 verified that this line **begins** with `mount stopped before calling Init`, so the rule keys on `cannot find FUSE`, never on the prefix.
    - `fuseInitRace` (07 D1; field-reported, the exact rest of the line UNVERIFIED): `mount stopped before calling Init` **and not** `cannot find FUSE`. It is checked before `fuseMissing`. The two are disjoint by construction, so a transient race can never become a permanent `blocked(.noFuseRuntime)`.
    - `mountPointMissing`: `exit status 66`.
    - `unknownRemote`: `didn't find section in config file`.
    - `unmountDetected`: `unmount detected`, at level info, so it is matched at every level.
    - `usageError`: exit code 2.
    - `signalled(n)`: exit ≥ 129 with no critical line.
  - `authExpired` uses §7's strings, which are UNVERIFIED. Critical lines win over everything else.
- **MountPointGuard** runs inside `checkPrerequisites`:
  - It creates `<mountRoot>/<displayName>` if it is missing.
  - It refuses a non-empty folder. We never pass `--allow-non-empty` [R1].
  - The folder must exist before launch. A missing mount point makes rclone exit 1 with `exit status 66` (06 §6 item 3).
  - It finds stale mounts, where `mountEntry(at:)` exists but no live process of ours owns it. It clears them with `/sbin/umount`, then `/usr/sbin/diskutil unmount force`.
    - An external `umount` makes rclone exit 0 by itself (06 §4.4).
    - A SIGKILLed nfsmount leaves a stale entry, which `/sbin/umount` clears without sudo (verified, review round 1).
    - If both commands fail → `prerequisiteFailed(.staleMountNotCleared(url))` → `blocked`. The UI names the folder and offers *Retry*.
  - The `clearStaleMount` effect runs the same two commands. If it fails, the next `checkPrerequisites` reports the stale mount as above.

### 3.6 Settings

```swift
public struct FlashDriveSettings: Codable, Equatable, Sendable {
    public var mountRoot: URL                    = ~/FlashDrive
    public var cacheMaxSize: ByteCount           = .gib(2)      // owner requirement R4; rclone default off [R1]
    public var cacheMinFreeSpace: ByteCount      = .gib(5)      // owner requirement R4; rclone default off [R1]
    public var cacheMaxAge: Duration             = .minutes(15) // owner requirement R4: space comes back soon after use; rclone default 1h [R1]
    public var readAhead: ByteCount              = .mib(64)     // rclone default 0 [R1]
    public var bufferSize: ByteCount             = .mib(16)     // rclone default [R1]
    public var writeBack: Duration               = .seconds(5)  // rclone default [R1]
    public var dirCacheTime: Duration            = .minutes(5)  // rclone default [R1]; providers WITHOUT change polling only (Drive: 1000h, §4.2)
    public var pollInterval: Duration            = .minutes(1)  // rclone default; must be < dirCacheTime [R1]; same scope (Drive: 30s)
    public var preferredRuntime: FuseRuntimeKind? = nil         // nil = FUSE-T if present, else macFUSE
    public var allowNFSFallback: Bool            = false        // escape hatch (a); set only by the consented checklist action or Settings (§6.4)
    public var useFuseTNFSBackend: Bool          = false        // route c1n: FUSE-T with -o backend=nfs instead of fskit (§4.2)
    public var useNoMtime: Bool                  = false        // FUSE-T -o nomtime; off until §8.3 check M-7
    public var rclonePathOverride: URL?          = nil
    public static let `default`: FlashDriveSettings
    public func validated() -> [SettingsIssue]   // e.g. pollInterval ≥ dirCacheTime, cacheMaxSize < 1 GiB
}
public enum SettingsIssue: Equatable, Sendable { case pollNotBelowDirCache, cacheTooSmall, mountRootInsideCache, mountRootNotWritable }
public protocol SettingsStoring: Sendable {
    func load() async -> FlashDriveSettings           // missing or corrupt file → .default (corrupt file kept as .bak)
    func save(_ s: FlashDriveSettings) async throws
    var changes: AsyncStream<FlashDriveSettings> { get }
}
```
- **Cache defaults come from owner requirement R4** (`docs/REQUIREMENTS.md`, decision of 2026-11-27): a small, short-lived cache. The first design kept a large cache for weeks so that size (LRU), not age, governed eviction; R4 asks for the opposite, so the defaults are now `cacheMaxSize` 2 GiB, `cacheMaxAge` 15 min and `cacheMinFreeSpace` 5 GiB, and all three are adjustable in Settings (§6.3). The `cacheTooSmall` floor stays at 1 GiB, half the default. The measurement of the real cache footprint while reading a file larger than the limit is in `docs/research/09-cache-footprint.md`. It led to two further changes, so the limits are no longer the only change: the cache mode now follows the route (next bullet), and the cache is given back after a drained eject, at quit and at startup (§4.3).
- **There is no cache-mode setting** (07 D4), and **the mode follows the route** (owner requirement R4; manager decision, 2026-11-27, which replaces "always `full`"). `MountCommandBuilder.cacheMode(for:)` emits:
  - **`full` on route a (nfsmount), with fixed read values** (manager decision, 2026-11-28, which replaces `writes`; `docs/research/12-read-performance-built-in-mode.md`, Measured outcome). `MountCommandBuilder` keeps the route's read values in one place (`nfsmountCacheMode`, `nfsmountCacheMaxAge`, `nfsmountReadAhead`, `nfsmountBufferSize`): `--vfs-cache-mode full --vfs-cache-max-age 30s --vfs-read-ahead 2M --buffer-size 0`. The age, read-ahead and buffer do **not** follow *Free cached data after*, `readAhead` or `bufferSize`; the size limit and keep-free do.
    - *Why `writes` was withdrawn.* The macOS NFS client reads in 32 KiB calls, and rclone opens a new read handle for each one. In `writes` mode each handle started a download at offset 0 and then another at the call's offset, and calls are served one at a time. On a stand-in remote with a 1.2 s first-byte delay that was 15.8 s for a 200 KiB file and 17–39 s per jump in a 300 MiB file; the owner saw 11–33 s on Google Drive, and Quick Look never showed a PDF or an MP4. The earlier measurement (09 G1, G2: 0 KiB for a 5 GiB play, quick jumps) used a local folder with no delay, so it could not show this. The out-of-order-reads hypothesis was refuted (research 12).
    - *What `full` costs and gives.* Every per-call handle reopens the cache item, whose downloader stays alive for `--vfs-handle-caching` (5 s), so a jump costs one first-byte delay (1.25–1.31 s on the stand-in) and the small file opens in 1.24 s. What is read stays on disk for the 5 s handle grace after the last read, then until the 30 s age is passed at the next 30 s poll, whether or not the file is still open: 35–51 s after the last read on the stand-in, 57.8 s in I7 (the part read, which only the age can give back). A preview of the 300 MiB file kept 21 MiB, and 25 MiB with the read-ahead (2 MiB more per place read; I7 keeps 20,484 KiB for 16,384 KiB read in two places); a full play keeps the whole file while it is read, above the size limit, because a file in its grace is skipped by every clean-up (09 A; I7b kept 320 MiB with a 64 MiB limit, and the limit, not the age, gave it back 28.8 s after closing, at the first poll after the grace). For the same reason *Keep free on disk* (`--vfs-cache-min-free-space`) cannot trim a file being read: on a nearly full disk only a real out-of-space error makes rclone free it (3.7 MB left in a probe; research 12 §6). A jump costs one delay for one file at a time. With several files read at once, rclone's NFS server answers one request at a time, and a file waiting more than 5 s for its turn lost its downloader (rclone's fixed idle time) and paid a new first-byte delay every 544 KiB: eight files at once took up to 88 s each on the stand-in. *Why the 2 MiB read-ahead* (manager decision, 2026-11-28; research 12 §6.4): it keeps one download per place read, so the eight-files step went from 98 to 32 s (slowest file 21.6 s, a preview meanwhile 14 → 9.4 s, 91 → 40 requests), with single reads and in-order speed unchanged and stable at 12 files at once. It does not reach the target of about 3× the one-at-a-time time (9.3 s): the serial NFS server is upstream (go-nfs v0.0.4) and no flag changes it. NFS read-ahead, a larger `rsize`, longer handle caching and chunk streams were measured and rejected. Eject and quit give it back at once through the janitor (§4.3; I7c).
    - *On real Google Drive (owner, 2026-11-29).* The build of main at the merge of fix/readmany, installed with `scripts/install.sh` on the Command Line Tools path at 23:48 on 2026-11-28 and checked byte-identical to that build, with the drive's rclone (started 23:48:40) running exactly these four flags on macOS 27: the owner reported "the videos and pdfs are playing", so previews and playback of PDF and video files work there. On the `writes` build the same owner had seen Finder spin and no PDF or MP4 preview. This is the first confirmation on real Google Drive; every figure above is from the stand-in. At 00:18, with the drive mounted and idle, the cache folder held 16 KB in total. Not yet reported or measured there: how long a preview takes, a folder of videos in icon view against list view, the disk used during a play and how soon it is given back, new `.DS_Store` or `._` files at drive.google.com and Finder's message for a tagged copy (M-22), Google Docs, Sheets and Slides files, and the App Nap column. The owner has not yet said whether they accept the changed R4.
    - *Local remotes only:* `--vfs-fast-fingerprint` (`localFastFingerprint`). Full mode fingerprints a file on first open, and the `local` backend hashes the whole file for that: 3.5 s before the first byte of a 2 GiB file on route a, 0.002 s with the flag (research 12, Measured outcome; 09 G2 saw 8.7 s for 5 GiB). Cloud remotes list their hashes and do not get it.
  - **`full` on every FUSE route (c1, c1n, c2).** FUSE-T's FSKit backend may open every file read+write (§4.2). `writes` would then copy each opened file whole to disk before use, which is worse than full mode (09 G7). These routes stay `full` until manual check M-23 shows how files are opened there.
  - **Never `off`.** It refuses read+write opens (§4.2), and on nfsmount it serves the drive read-only (09 G6).
- **Per-provider flags** (07 D6, D7) are builder constants keyed on `RemoteRecord.provider`, not settings (§4.2). `dirCacheTime` and `pollInterval` apply only to providers without change polling.

**SettingsStore as built** (build: S0-contracts.md, S3-contracts.md):
- `actor SettingsStore`, `init(file:fs:)`. `load()`: a missing or unreadable file gives `.default`; a file that fails to decode is **moved** (not copied) to `<file>.bak`, replacing an older `.bak`, and `.default` is returned; missing keys take their defaults; the default is never written back. `save(_:)` writes pretty, sorted-key JSON atomically, creates the parent folder, and does **not** validate.
- `changes` is `nonisolated`; **each access returns a new stream** that gets every later successful save. Nothing is replayed, and failed saves and `load()` emit nothing. Subscribers (S4, S9) should take the stream once and keep it.
- The frozen `validated()` checks only the two field rules (`pollNotBelowDirCache`, `cacheTooSmall`). The full check is the S3 extension `validated(paths: AppPaths, fs: any FileSystemProbing)`, which adds, in order, `mountRootInsideCache` (mount root equals or is inside `paths.cacheDir`, by path components) and `mountRootNotWritable` (the mount root, or its nearest existing ancestor, is not a folder, or a probe file `.flashdrive-write-probe` cannot be written there; the mount root is never created). The Settings window uses this one.

Settings are JSON in `appSupport/settings.json`, which is easy to inject in tests. A change to any flag-affecting field marks mounted remotes "restart to apply". That includes a field that changes the route (`preferredRuntime`, `allowNFSFallback`, `useFuseTNFSBackend`). Those remotes restart only after their queue drains: `restart(id, reason: .settingsChanged)` → `draining` → `unmounting` → `preparing` (§3.5) *(Design)*.

### 3.7 Other modules (named here, specified in §9)
- **Credentials:** `SecretStoring`, `KeychainSecretStore`, `ConfigPasswordProvider`, `PasswordHelper` (§5).
- **Telemetry:** `ActivityMonitoring`, `JSONLogTailer`, `ErrorClassifier` (§7).
- **Lifecycle:** `QuitCoordinating`, `CacheJanitoring`, `SystemEvent` (§7).
- **Presentation:** `MenuPresenter`, `FirstRunChecklistBuilder`, `AddRemoteFlow` (§6).

---

## 4. rclone command lines

### 4.1 Child environment (all routes)

GUI apps get a minimal environment and children inherit it. We **build the whole child environment** instead of inheriting it *(Design)*:

```
HOME=<home>  TMPDIR=<user temp>  LANG=en_US.UTF-8  PATH=/usr/bin:/bin:/usr/sbin:/sbin
CGOFUSE_LIBFUSE_PATH=/usr/local/lib/libfuse-t.dylib     # c1, c1n   (c2: /usr/local/lib/libfuse.2.dylib; a: unset)
RCLONE_RC_USER=<random>  RCLONE_RC_PASS=<random>
```
- `CGOFUSE_LIBFUSE_PATH`: cgofuse loads this path first, otherwise it tries macFUSE's libfuse.2, then osxfuse, then libfuse-t, in that order [R9]. rclone's macOS `mount` is `cmount`, built on cgofuse [R10]. Setting it makes the route explicit and testable. **UNVERIFIED:** that rclone v1.76.0 vendors a cgofuse version that honours the variable. S4's FUSE integration test checks it by mounting with each route and recording `statfs` `f_fstypename`. Field evidence (07 D16): a working app selects FUSE-T exactly this way, with the latest rclone at its install time (07 §2.3). S4's route test stays, but as confirmation, not discovery.
- rc credentials go **in the environment, not argv**, so `ps` does not show them. rclone reads every flag from `RCLONE_<FLAG>` environment variables [R2]. **Verified** for `RCLONE_RC_USER`/`RCLONE_RC_PASS`: correct credentials get 200, wrong ones 401 (06 §6 item 10). With `--rc-pass` in argv, the password leaks into `ps` and into the DEBUG startup line.
- **Never run at `--log-level DEBUG`.** At DEBUG, rclone prints a plain-text `Setting --rc-pass "<value>" from environment variable` line (06 §5, §6 item 10). We use INFO, and `Redactor` also masks that pattern.
- `PATH` includes `/sbin` and `/usr/sbin`, because nfsmount uses `mount_nfs`/`umount` and config create opens a browser with `open` *(Design reasoning)*.

### 4.2 Route c1: FUSE-T FSKit (default)

```
<rclone> mount <id>:[<rootPath>] <mountRoot>/<displayName>   # rootPath only for local remotes (§3.3, §3.5)
  --config <appSupport>/remotes/<id>.conf
  --password-command "<quoted path to FlashDrive.app/Contents/MacOS/FlashDrive> --rclone-config-password"
  --ask-password=false
  --cache-dir <appSupport>/vfs-cache
  -o backend=fskit
  -o location=<displayName>
  [-o nomtime]                                   # only if settings.useNoMtime
  --volname <displayName>
  --vfs-cache-mode full
  --vfs-cache-max-size 2G
  --vfs-cache-min-free-space 5G
  --vfs-cache-max-age 15m
  --vfs-cache-poll-interval 30s
  --vfs-read-ahead 64M
  --buffer-size 16M
  --vfs-write-back 5s
  --dir-cache-time 5m                            # Drive: 1000h (change polling; 07 D6)
  --poll-interval 1m                             # Drive: 30s
  [--drive-chunk-size 64M]                       # Drive remotes only (07 D7)
  --exclude ._* --exclude .DS_Store              # argv elements, no shell, so no quotes (07 D3)
  --rc --rc-addr 127.0.0.1:<port>
  --log-file <logsDir>/<id>.log --log-level INFO --use-json-log
  --log-file-max-size 10M --log-file-max-backups 3
```

| Flag | Why | Source |
|---|---|---|
| `mount <id>: <path>` | Foreground FUSE mount; stops cleanly on SIGINT/SIGTERM, which our supervisor relies on | [R1] |
| `--config <id>.conf` | One config per remote, so concurrent token rewrites never collide. The default would be the user's own `~/.config/rclone/rclone.conf`, so always pass it | [R2]; 06 §6 item 1 |
| `--password-command …` | Supplies the config-encryption password from the Keychain through our helper. Arguments are space-separated, CSV-quoted ("if the path to the executable contains a space, it must be quoted too") | [R2] |
| `--ask-password=false` | Fail instead of prompting on a missing TTY if the password is unavailable | [R2] |
| `--cache-dir` | Pins the VFS cache to a non-purgeable, app-owned folder (§4.3). The default is `~/Library/Caches/rclone`. Pending uploads survive only if this stays stable: a restart on the same cache dir uploads them (verified, 06 §4.4) | [R2]; 06 §4.4, §6 item 6 |
| `-o backend=fskit` | Selects FUSE-T's (or macFUSE's) FSKit backend; `-o` passes libfuse options | 05 §2(c) [S14][S22]; [R1] |
| `-o location=<name>` | FUSE-T shows the volume as "localhost" unless `location=` is set. **UNVERIFIED** on the FSKit backend; manual check M-2 | 05 §2(c) [S24] |
| `-o nomtime` (opt-in) | Works around Finder preview touching mtime, which can trigger re-uploads | 05 §2(c) [S24][S1] |
| `-o nobrowse` (route a only) | rclone nfsmount passes it to `mount`, so the volume has no entry in Finder's sidebar or on the Desktop. Without it the sidebar listed route a as "localhost" (the NFS server host of `localhost:/`), and Finder refused drops onto that listing (owner's trial, §11). The drive is reached through its folder: *Open in Finder* opens it. Measured: the mount line carries `nobrowse` and `volumeIsBrowsable` is false (I3a) | docs/research/10-finder-presentation.md §4.2 |
| `--volname` | Finder volume name; default is remote name + path | [R1] |
| `--vfs-cache-mode full` | Sparse, range-aware read cache plus durable write staging (M2, M5). **Hard requirement on FSKit routes:** FUSE-T's FSKit backend opens every file read+write, and `off` mode refuses read+write opens ("Files can't be opened for both read AND write"). `MountCommandBuilder` emits `full` on every route; on route a with a fixed `--vfs-cache-max-age 30s` and `--buffer-size 0` (§3.6, §4.6); there is no cache-mode setting (07 D4) | [R1]; 05 §2(a); 07 L4; 09 G1–G7; 12 |
| `--vfs-cache-max-size 2G` / `--vfs-cache-min-free-space 5G` | Bounded cache; least-accessed files are evicted first (M3). Owner requirement R4: at most 2 GiB of cache, and at least 5 GiB of the Mac's disk left free. Not hard limits: checked every `--vfs-cache-poll-interval`, and open files are never evicted, so the cache can briefly exceed 2 GiB while a large file is open. On route a a file being read is skipped too (its handle grace), so on a nearly full disk it can take the free space below 5 GiB, to almost nothing, until an out-of-space error makes rclone free it (research 12 §6) | [R1]; REQUIREMENTS R4 |
| `--vfs-cache-max-age 15m` | Owner requirement R4: cached pieces are removed about 15 min after their last use, so the space comes back soon after a file is closed, without the user doing anything. Age counts from last access, not from when the piece was added, and is checked on each cache poll. The footprint during and after a large read is being measured (`docs/research/09-cache-footprint.md`) | [R1]; REQUIREMENTS R4 |
| `--vfs-cache-poll-interval 30s` | Size and free-space limits are enforced only on each cache poll (default 1m), so 30 s halves the overshoot during big writes. Reference field config (07 D5) | [R1]; 07 L10 |
| `--vfs-read-ahead` / `--buffer-size` | Read-ahead on disk and per-file memory buffer (M2). `--vfs-read-ahead` works only in full mode ("when using cache-mode full", v1.76.0 help). Route a carries a fixed `--vfs-read-ahead 2M`, so that several files read at once do not restart their downloads (§3.6), and a fixed `--buffer-size 0`, which fetches and keeps least per jump (§4.6) | [R1]; 12 |
| `--vfs-write-back 5s` | Upload 5 s after last close (rclone default, stated explicitly). Under nfsmount the timer fired *during* a slow write and uploaded a 0-byte version first (06 §6 item 7). That route uses 30 s (§4.6). Whether FUSE has the same effect is UNVERIFIED (check M-6) | [R1]; 06 §6 |
| `--dir-cache-time 5m` / `--poll-interval 1m` | Polling invalidates changed directories; poll must be shorter than dir-cache-time (M6). These are `settings.dirCacheTime`/`pollInterval`, used for providers without change polling (Dropbox in v0.1, local) | [R1] |
| Drive: `--dir-cache-time 1000h` / `--poll-interval 30s` (07 D6) | Drive implements change notification (`operations/fsinfo` `Features.ChangeNotify`, 06 §3.3), so polling, not expiry, keeps listings fresh, and a long dir cache saves API calls. The builder keys this on `RemoteRecord.provider == .googleDrive`, because it runs before rclone does. Recovery from a missed change: `refreshRoot` on wake and network restore (F6, F7), and the *Refresh* action. Dropbox follows after its own check (§1.2) | 07 D6 (reference field config); SETUP §7.4 |
| Drive: `--drive-chunk-size 64M` (07 D7) | Faster write-back of big files than the 8Mi default. Costs about 64 MB of RAM per active transfer, ×4 with the default `--transfers`. It must be a power of 2 ≥ 256k (rclone Drive docs; UNVERIFIED here) | 07 D7 |
| `--exclude ._*` / `--exclude .DS_Store` (07 D3) | Keep Finder sidecars out of the cloud on **every** route. `--noappledouble` alone let `._` files through (06 §6 item 8). rclone documents filters as controlling visibility, so I3a must prove they block uploads too (§8.2). If they only hide, fall back to FUSE-T's `-o noappledouble` (SETUP §7.5). **Measured on route a (build: S4-contracts.md):** they only hide; on their own they let the files upload, so FlashDrive holds helper files back and never uploads them, on every route (§4.6). Not yet measured on the FUSE-T routes (M-22, §11) | 06 §6 item 8; 07 L5 |
| Mount child `qualityOfService = .userInitiated` (07 D17) | Not a flag: set on the mount's `ProcessSpec` (§3.0), so rclone never runs at background priority | 07 L8 |
| `--rc --rc-addr 127.0.0.1:<port>` | Loopback-only control API with auth (user/pass from env) | [R3] |
| `--log-file … --use-json-log …` | Machine-readable logs for ErrorClassifier; rotated | [R2] |

We **leave out** `--allow-non-empty` (we want the guard to fail), `--vfs-refresh` (walks the whole tree at start; too expensive on large drives [R1]), `--daemon` (we supervise in the foreground), `--noappledouble` (already defaults to true [R1]; kept at its default, with the excludes above) and `--drive-stop-on-upload-limit` (it would make Google's daily upload limit fatal for the transfer, while rclone's queue should keep the file and retry after the reset; 07 D11).

**As built** (build: S3-contracts.md; goldens `Fixtures/argv/{c1,c1n,c2,a,c1-drive,a-local}.golden.txt`, each pinning executable, `qualityOfService`, argv and environment):
- `-o location=` and `-o nomtime` appear only on the FUSE-T routes (c1, c1n). Route a carries exactly one `-o`, `nobrowse`; c2 carries only `backend=fskit`. `--volname` is on every route, route a included, though nfsmount ignores it on macOS (docs/research/10-finder-presentation.md).
- The NFS-backed routes (c1n, a) write back at `max(settings.writeBack, 30s)`, so a user setting above 30 s is kept. Upload-delay text (S6) must use the same rule.
- `--password-command` is **one** argv element built by `PasswordCommandQuoting.quote(helper, ["--rclone-config-password"])` (RFC 4180 with a space separator: a field that is empty or contains whitespace or `"` is quoted, inner quotes doubled). The excludes are the bare elements `._*` and `.DS_Store`.
- The environment is exactly HOME, TMPDIR, `LANG`, `PATH`, `RCLONE_RC_USER`, `RCLONE_RC_PASS`, plus `CGOFUSE_LIBFUSE_PATH = runtime.libraryPath` on c1, c1n and c2. The quoting has not yet been run live against rclone with a path that contains a space (§11).

**Route c1n: FUSE-T NFS backend** (`settings.useFuseTNFSBackend`; the SETUP §2.5 fallback). It is identical to c1 except for two things:
- `-o backend=nfs` replaces `-o backend=fskit`.
- `--vfs-write-back 30s` replaces 5 s, for the same reason as route a (06 §6 item 7).

It needs no file-system-extension toggle. macOS may ask once to allow "Network Volumes" (05 §2(c) [S22]). FUSE-T's NFS server and its auth are FUSE-T's own; what rclone sees through it is **UNVERIFIED** (no FUSE runtime on this Mac). M-3b settles it. MountProbe is not run for c1n (§3.2).

### 4.3 Where the cache lives, and why

`--vfs-cache-mode full` writes unsent changes into the cache directory. They persist across restarts and upload "next time rclone is run with the same flags" [R1]. So:
- The cache directory goes in **`~/Library/Application Support/com.example.flashdrive/vfs-cache`**, not `~/Library/Caches`, which the system may purge to free disk space. That is Apple's general rule for Caches; whether macOS 27 purges it is UNVERIFIED. *(Design)*
- It is excluded from Time Machine with `setExcludedFromBackup` *(Design)*.
- **The flags that shape the cache path stay stable.** The `vfs/stats` example path is `<cache>/vfs/<remote>/<path>` [R3]. Changing the remote name or `--cache-dir` would orphan pending uploads, so `RemoteID` is immutable and the cache directory is fixed.
- **CacheJanitor never builds the path itself.** The directory name under `vfs/` depends on the remote type. Verified in review round 1:
  - a named `local` remote `fd1:` → `vfs/fd1/<path>`;
  - an `alias` remote → `vfs/local/<resolved path>`;
  - an on-the-fly `:local:` → `vfs/:local/<path>`.
- So CacheJanitor reads `vfsStats().diskCache.path` and `.pathMeta` from the remote's own rc **while it is mounted**.
  - It checks that both are strictly inside `paths.cacheDir`, then runs eject(wait: true, reason: .clearCache).
  - Once the phase is `unmounted`, it deletes exactly those two directories, then mounts again.
  - If the remote is not mounted, it mounts first just to read the paths. A remote that cannot mount gets "Clear cache" disabled with the reason.
  - S8's integration test uses a named `local` remote, never alias or `:local:`.
- **Giving the cache back without *Clear cache* (R4; as built, build: R4b-contracts.md, R4-reclaim-wiring-notes.md).** The two folders a mount reports are also persisted, in `appSupport/cache-reports/<id>.json` (0600, outside `cacheDir`, written by the ActivityMonitor on each poll and by the janitor), because `run/<id>.json` goes when rclone exits. `CacheJanitor.reclaim(id)` deletes exactly those two folders, with the same path checks as clear, and only when the remote is settled `unmounted`, no run file is left, the phase's `lastKnownPending` is 0, no other remote reports the same folder, and rclone's own item metadata under `pathMeta` is all `"Dirty": false` (the report's count is used only when there is no metadata to check). Otherwise it keeps the cache and says why. The composition calls it:
  - after a user *Eject* that waited for its uploads (`ejectThenReclaim`, in a detached task; *Eject now* and *Force eject* do not reclaim);
  - at startup, right after orphan cleanup and before auto-mount (`reclaimAll`);
  - at quit, right after `QuitCoordinator.finalize()` (`reclaimAll`).
  Each outcome other than "nothing to do" is one line in the os log (`com.example.flashdrive`, category `cache`) that names the remote ID only. A drain that ends with an empty queue now sets `lastKnownPending` to 0 (`MountSupervisor.drained(token:)`), so a fully uploaded remote is not refused (build: drainfix-notes.md).

### 4.4 Adding remotes

```
# Google Drive (user's own Desktop-app OAuth client, 04 §7.1)
<rclone> config create <id> drive client_id=<id>.apps.googleusercontent.com client_secret=<secret> scope=drive
  --config <appSupport>/remotes/<id>.conf --password-command "<helper>" --ask-password=false

# Dropbox (user's own scoped app, 04 §7.2 as corrected in §10)
<rclone> config create <id> dropbox client_id=<app key> client_secret=<app secret>
  --config <appSupport>/remotes/<id>.conf --password-command "<helper>" --ask-password=false

# Create the encrypted, still-empty config file FIRST (verified, review round 1: a new file gets mode 0600; helper called with RCLONE_PASSWORD_CHANGE=1)
# Exit 0 does NOT mean success: check both streams and the RCLONE_ENCRYPT_V0: marker line (§3.3; build: S5-contracts.md)
<rclone> config encryption set --config <appSupport>/remotes/<id>.conf --password-command "<helper>" --ask-password=false

# Re-authenticate an existing remote (token expired / revoked)
<rclone> config reconnect <id>: --config … --password-command "<helper>" --ask-password=false --auto-confirm

# Health and usage
<rclone> listremotes --long --config <id>.conf
<rclone> about <id>: --json --config <id>.conf …            # only while <id> is NOT mounted (§3.3); mounted → rc operations/about
```
- **Order:** `config encryption set`, then `config create` into the same path (§3.3). Verified: `config create` into a file that does not exist writes **plaintext**, while `config create` into a pre-encrypted file keeps it encrypted.
- **stdout of `config create` and `config reconnect` is secret.** It prints the whole remote section, including `client_secret` and `token` (§3.3).
- `config create` takes the default answer for every question it would ask, unless `--non-interactive` is used. For Drive, that means `config_is_local=true` (open a local browser) and "not a Shared Drive" [R4][R5]. rclone then serves `http://127.0.0.1:53682/` to catch the OAuth redirect [R5][R6].
- *(Design)* v0.1 uses the default-answer mode, because it is a single process and the UI only needs to show the URL. `--non-interactive` with its `State`/`Option` JSON protocol [R4] is the upgrade path if we ever need to ask the user a question, such as choosing a Shared Drive.
- `config reconnect` exists in rclone but its doc page was not fetched: **UNVERIFIED**. S5's fake-runner test fixes the argv, and human check M-9 confirms it.
- **`--auto-confirm` on reconnect** (07 D15, 08 D1). It makes rclone take the default answer to any follow-up question, such as Drive's "treat as a shared drive?", so a child with no terminal (stdin is `/dev/null`, §3.0) cannot stall on a prompt. It is field-used by a working app (07 §2.2), and the flag exists in v1.76.0 (`rclone help flags`). M-9 still confirms it with our encrypted config, and records which questions `reconnect` asks for Drive and Dropbox (UNVERIFIED).
- Inside the (decrypted) config, `client_secret` and `token` are stored **in clear**. `rclone config providers` marks them `IsPassword=false, Sensitive=true` for both drive and dropbox, so rclone does not obscure them (verified, review round 1). Their only protection is the file encryption (§5), and nothing may print a decrypted config (`config show` / `config dump` are never run).

### 4.5 Route c2: macFUSE 5.5 FSKit (fallback)

Identical to §4.2 except for `CGOFUSE_LIBFUSE_PATH=/usr/local/lib/libfuse.2.dylib` and no `-o location=` (a FUSE-T option). So it carries the excludes, the cache poll and the Drive-only flags too, and `full` cache mode is just as mandatory on this FSKit backend. macFUSE takes the same `-o backend=fskit` (05 §2(c) [S14]). Caveats from 05:
- On macOS 27, `close()` cannot report flush errors (05 §2(c)).
- A 2025 rclone report said reads and writes failed on this backend [S7], so manual check M-10 is required before relying on it.

### 4.6 Route a: `rclone nfsmount` (escape hatch, consented opt-in)

```
<rclone> nfsmount <id>: <mountRoot>/<displayName>  --addr 127.0.0.1:0
  --config … --password-command … --ask-password=false --cache-dir … -o nobrowse --vfs-cache-mode full
  --vfs-cache-max-age 30s  --buffer-size 0  --vfs-write-back 30s  --exclude ._* --exclude .DS_Store
  [--vfs-fast-fingerprint for a local remote only]
  [other --vfs-* / --dir-cache-time / --poll-interval / --drive-chunk-size / --rc / --log-* flags as in §4.2,
   with route a's fixed --vfs-cache-max-age 30s, --vfs-read-ahead 2M and --buffer-size 0]
```
- No `-o backend`, no `CGOFUSE_LIBFUSE_PATH`. The one `-o` is `nobrowse`, which rclone hands to `mount`: the volume stays out of Finder's sidebar and off the Desktop, where it would read "localhost" and refuse drops (§4.2, §11; docs/research/10-finder-presentation.md). The lifecycle is unchanged: rclone still mounts and unmounts, and the stale-mount clean-up finds the mount by its path.
- `--addr 127.0.0.1:0` keeps the NFS server on loopback with a random port (06 §4.1; 05 §2(a) [S2]).
- **What that does and does not protect (verified, review round 1).** The NFS export has **no authentication**. Loopback stops other machines, but it does not stop other local processes. A second `mount_nfs` of the same port by the same user, with no credentials, got full read access to the remote.
  - Other local user accounts can probably do the same. That is UNVERIFIED: it was not tested with a second account.
  - **Any** client's unmount of that export makes our rclone log `unmount detected` (info, `nfs/handler.go`) and exit 0, leaving our own mount point stale. §3.5's exit table turns this into `backoff(.spuriousUnmount)` with `clearStaleMount`, and F17 explains it to the user.
  - The random port is not a secret: `lsof` shows it. This is why route a needs explicit consent (§6.4), and why the consent text says so.
- `--vfs-cache-mode` is **mandatory**, because without it an nfsmount on macOS is read-only (05 §2(a) [S1]).
- **The mode is `full`, with a fixed 30 s age, a fixed 2 MiB read-ahead and buffer 0 (R4, §3.6; research 12).** It replaced `writes` on 2026-11-28: in `writes` mode every 32 KiB NFS read became a new cloud download, two first-byte delays each, which made previews time out on Google Drive; with `full` the owner confirmed previews and playback on real Google Drive on 2026-11-29 (§3.6). Now a jump costs one delay, and what is read (plus up to 2 MiB beyond each place read) stays on the Mac for up to about a minute after the last read, also with the file open but idle (35–51 s on the stand-in, 57.8 s in I7); a full play keeps the whole file for that time, above the size limit and, on a nearly full disk, below the keep-free amount. Writes are staged on disk until they are uploaded and age out, as before (09 G3, G4).
- **06 §4 verified this exact shape on this Mac**: it mounted with no sudo, no FUSE and no prompt; range reads, the sparse cache, writes and the drain-then-quit flow all worked.
- Known warts (06 §4.2, §6): one 46.6 s first write that did not reproduce; AppleDouble `._*` files reach the backend despite `--noappledouble` (hence the excludes, which only hide them, and the hold below, which I3a tests on this route); copies that carry xattrs end with `Operation not permitted` (exit 1) while the data does copy.
- **The excludes do not stop Finder sidecars uploading on this route (measured, build: S4-contracts.md); the hold below does.** With `--exclude ._* --exclude .DS_Store` in argv, rclone v1.76.0 nfsmount accepted writes of `._probe` and `.DS_Store`, and after write-back `rclone lsf -R` of the backend listed both (`ls -la` of the backing folder agreed). So on route a the two excludes only **hide** the sidecars from listings; they do not stop them uploading. The §4.2 fallback, FUSE-T's `-o noappledouble`, does not exist on this route.
  - *Decision (manager, superseded):* first a known limitation, disclosed by the consent sheet.
  - *Superseded (fix/sidecars, first cut):* removing them through the mount path while they waited. Review found that a removal racing an upload deletes the file on the storage; it was replaced before merging.
  - *Now (fix/sidecars):* FlashDrive **holds them back** in rclone's upload queue and removes nothing (`FinderHelperFiles`; one decision, `FinderHelperFiles.heldBack(on:)`, true on **every** route: a cache kept with held helper files (a Settings save that restarts the drive, *Quit anyway* or *Eject anyway* with a real file owed, a crash) is reloaded by the next mount whatever its route, each helper file on a normal delay again, so a FUSE route installed meanwhile must hold them too; second review N1). A hold is `vfs/queue-set-expiry` with an expiry 1e9 s from now on each queued helper file that is not uploading. rclone gives a held file a normal 30 s delay again when it is written again, renamed (or its folder is), or reloaded from the cache after a restart, so every reading holds any helper file whose expiry is below 1e8 s: each `ActivityMonitor` poll (1 s busy, 5 s idle; it reads the queue and holds first, before `core/stats`, `vfs/stats` and the second `vfs/queue` it counts with, and `operations/about` runs in its own task so a slow answer never delays the next poll), the eject flush and every eject drain reading, and every quit drain reading. The quit gate (`evaluate()`) only reads. A helper file is never told to upload. It stays readable and writable through the mount, Finder keeps using it, and it is discarded with the cache: after an eject (`CacheJanitor.reclaim`, whose metadata check skips helper-named items when the cache report says they were held back, `CacheReport.helperFilesHeldBack`), and at quit or the next start when nothing real is left to upload. Helper files are left out of the menu's list and counts, the health poll's pending count, the eject wait, the quit gate, *Clear cache* and the clean-up's pending check. Helper files already on the storage stay hidden and untouched: a new write of the same name is a new local file, held like any other (I3a). The consent sheet says so. FlashDrive is a menu-bar-only app, so macOS could put it in App Nap and defer that poll: while any drive has an rclone process (starting to stopping) the composition holds one `ProcessInfo` activity, `.userInitiatedAllowingIdleSystemSleep`, which keeps the app's timers running but lets the Mac sleep when idle, and ends it with the last drive (`PollKeepAwake`, logged once each way).
  - *Measured on a stand-in with the shipped route-a flags (fix/sidecars probes):* a held file did not upload in 106 s; a rewrite reset its expiry to 29.7 s and the next hold held it again; renaming a held file or its folder reset the expiry to 30 s, and the next hold held it again; SIGTERM with only held files took 0.18 s and uploaded nothing; after a restart the reloaded files were back at about 30 s and an unheld one uploaded 30.2 s after the start; 600 held files made `vfs/queue` 2.4 ms and the cache 6 MB; with `--vfs-cache-mode full --vfs-cache-max-age 30s` the age clean-up did not remove held (dirty) files. A restart on the same cache (standing for the next mount on another route; the reload is rclone's VFS layer, not the mount command) with the holder on from the first reading: the 5 reloaded helper files read 29.9 s at the first reading and about 1e9 s after it, none uploaded in 45 s, the storage's own copies stayed byte-for-byte, and only the real file uploaded. The second review's run of the same restart with no holder uploaded every helper file and replaced the stored copies.
  - *Limits.* The hold depends on a reading within each 30 s delay: a first queue reading stalled for more than about 25 s (each rc call may take up to 10 s), or a first poll more than about 25 s after a start, lets a helper file upload. App Nap is held off while a drive is mounted, but nothing runs while the Mac sleeps: a helper file written in the last seconds before the Mac sleeps may upload on wake if rclone's timer counts the sleep. Every file named `.DS_Store` or starting with `._` is held, also one the owner copies in on purpose (for example from an unpacked archive): it never uploads and is discarded with the cache. After *Eject anyway* or *Quit anyway* with real files still owed the whole cache is kept, so the helper files wait, held again, until a later eject or start gives the cache back. Tags and other Finder information on files copied in are not kept, which is this route's own limit, not the hold's: it refuses extended attributes outright (`xattr -w` gives EPERM, with or without the excludes and the hold), and a plain `cp` of a file that carries them exits 1 with "could not copy extended attributes" although the data lands intact. What Finder itself shows, and whether it keeps a folder's view settings across an eject, is M-22.
  - The FUSE-T routes are not measured yet. They hold helper files too (above); M-22 checks that none reaches the storage there (§11), and FUSE-T's `-o noappledouble` remains the fallback if one does.
- It is marked "experimental, slow" in the UI (05 §2(a) [S3]) and used only when `allowNFSFallback` is on and no FUSE runtime is usable.

---

## 5. OAuth and credentials

### 5.1 How the user's own client reaches rclone
1. The human creates their own Google Desktop-app OAuth client (04 §7.1) and, optionally, a Dropbox app (04 §7.2 with the §10 corrections). Never reuse anyone else's (CLEAN-ROOM rule 4). Using our own Drive client is mandatory anyway: rclone's shared client_id "will stop working during 2026" [R5].
2. The Add Storage form (§6.3) collects the client ID and secret, or the app key and secret. `AddRemoteFlow` validates their shape: a Google ID ends in `.apps.googleusercontent.com`; nothing may be blank.
3. `RemoteStore.add` passes them to `rclone config create` as `key=value` arguments (§4.4). rclone runs the browser consent and stores `client_id`, `client_secret` and `token`, all in clear inside the encrypted file (§4.4), (a JSON blob with the refresh token) in `<id>.conf` [R5][R6].
4. The values are not kept anywhere else. To change the client, the user removes the remote and adds it again.

Google redirect: Desktop clients accept loopback redirects on any port, so nothing needs registering (04 §1.1). rclone uses `http://127.0.0.1:53682/` [R5].

Dropbox redirect: rclone's Dropbox guide says to register **`http://localhost:53682/`** and to use both the App key (`client_id`) and the App secret (`client_secret`) [R6]. This **corrects 04 §7.2** for the rclone route: 04 assumed our own PKCE client with a `/dropbox` path and no secret.

### 5.2 Where tokens live

| Item | Location | Protection |
|---|---|---|
| OAuth refresh and access token, client ID, client secret | `appSupport/remotes/<id>.conf` (mode 0600) | **rclone config encryption**: NaCl secretbox (XSalsa20 + Poly1305), key = SHA-256 of the password; "no way to recover the configuration if you lose your password" [R2] |
| Config-encryption password (32 random bytes, base64) | **login Keychain**, generic password; service `com.example.flashdrive.rclone-config`, account `default` | Keychain ACL; never written to disk elsewhere |
| rc user and password per mount | memory and child env; plus `run/<id>.json` (0600) for orphan cleanup | loopback-only, regenerated every launch |
| Remote metadata (`remotes.json`, `settings.json`) | appSupport | no secrets |

Flow:
- **First run:** `ConfigPasswordProvider.passwordCreatingIfNeeded()` generates the password and writes the Keychain item.
- **Each new `<id>.conf`:** created with `rclone config encryption set --config <id>.conf --password-command <helper> --ask-password=false` **before** `config create` (§3.3, §4.4). `--password-command` "is also used when setting the config password for the first time" [R2]. **Verified in review round 1:**
  - On a not-yet-existing path this writes an empty encrypted file at mode 0600. `config create` into it keeps it encrypted. The file begins with the comment `# Encrypted rclone configuration File` and a blank line before the `RCLONE_ENCRYPT_V0:` marker (build: S5-contracts.md).
  - **When the helper fails, `encryption set` still exits 0**, prints its `password command failed` line on stdout, and leaves an **empty unencrypted** file (build: S5-contracts.md; backlog S5 first-pass entry). So success is judged by the absence of that line on stdout **and** stderr plus the marker line, never by the exit code (§3.3).
  - There is **no fallback**. `config create` into a fresh path writes plaintext, so a failed `encryption set` aborts the add with `.rcloneFailed`. S5's I2 re-checks this.
- **Every rclone call that opens `<id>.conf`** passes `--password-command "<FlashDrive executable> --rclone-config-password"` and `--ask-password=false`. Helper mode is handled in `Entry.swift` **before** any SwiftUI or AppKit startup: it reads the Keychain item, prints it to stdout, and exits 0.
  - **Failure path (verified):** if the item is missing, the helper exits 1 and rclone exits 1 with `CRITICAL: Failed to load config file "…": password command failed: exit status 1`. Without a password command it logs `unable to decrypt configuration and not allowed to ask for password`. Both lines go to the **log file** once `--log-file` is given, so ExitClassifier maps them to `.configPasswordUnavailable` (§3.5). rclone also echoes the helper's stderr as `ERROR : --password-command stderr: …`, so the helper writes only a fixed message to stderr and never key material.
  - rclone calls the helper once per process, with rclone's own minimal `PATH`. The path must be CSV-quoted when it contains a space (verified).
- The helper is the **same executable** as the app, so the Keychain ACL that trusts "FlashDrive" also trusts the helper. No second binary needs approval *(Design)*.

### 5.3 Keychain options and their limits

| Option | What | Verdict for v0.1 |
|---|---|---|
| **Data protection keychain** (`kSecUseDataProtectionKeychain`, access groups), as 04 §6 recommends | iOS-style keychain | **Not available.** On macOS its access groups come "from its code signing entitlements … These entitlements must be authorized by a provisioning profile" [R11]. Our app is ad-hoc signed with no entitlements (task constraint; 00 §2). Revisit if we ever sign with a team. |
| **File-based login keychain**, `kSecClassGenericPassword` (chosen) | ACL-based legacy keychain; the default on macOS when the flag is absent [R11] | Works without entitlements. **Limit:** the ACL trusts the creating app by code identity. For ad-hoc code that identity is tied to the exact binary, so **after every rebuild macOS will likely ask "FlashDrive wants to use … in your keychain"** (UNVERIFIED; manual check M-8). The user clicks *Always Allow*. A prompt in helper mode is shown by the system UI. Not synchronizable (no iCloud). |
| `RCLONE_CONFIG_PASS` env var instead of `--password-command` | Pass the password in the child env | Fallback only. Simpler, but the password then sits in each rclone process's environment for the whole mount. Kept as plan B if the helper approach misbehaves (e.g. Keychain prompts blocking rclone start). |
| Plain (unencrypted) rclone config | rclone only obscures secrets | Rejected: obscuring is reversible. |

Argv exposure: during `config create`, the client ID and secret appear in that short-lived process's argv, visible to same-user `ps`. Google treats a desktop client's secret as non-confidential (04 §1.1). The **tokens** never appear in argv or env; rclone writes them straight into the encrypted file. *(Design; accepted for v0.1.)*

### 5.4 Deferred: K2, tokens as Keychain items
rclone can define a remote entirely from environment variables (`RCLONE_CONFIG_<NAME>_TYPE=…`, `…_TOKEN=…`) with no config file [R2]. That would let each token live as its own Keychain item, injected at launch. It is deferred because:
1. rclone refreshes and **rewrites** tokens into the config. With env-only remotes, the rewrite has nowhere to go. That is UNVERIFIED but likely (logged errors, or tokens never persisted).
2. Tokens would then sit in the process environment.

This is a candidate for v0.2 once tested.

### 5.5 Other credential rules
- No secret ever goes into `remotes.json`, `settings.json`, logs or UI text (enforced by `Redactor` and tests).
- At INFO, rclone logs neither the rc password nor rc auth failures' passwords (06 §5, §6 item 10). Whether backend OAuth errors ever echo token fragments is **UNVERIFIED**, since 06 could not use credentialed remotes. S7 runs `Redactor` over every log line before display anyway.
- Every rc call, including `vfs/queue` and `vfs/stats`, requires our Basic-auth credentials, and gets 401 without them (verified, review round 1; §3.4). The remaining local exposure is route a's unauthenticated NFS export (§4.6), which is why that route is consent-only.
- Refresh-token hygiene (04 §6): do not re-run sign-in needlessly. Google invalidates the oldest tokens once 100 exist per client. Reconnect only on a classified auth error or a user request.
- Google "External / Testing" apps get 7-day tokens (04 §7.1 step 9). The UI shows "Sign-in needed" weekly in that mode. Personal mode (SETUP Part 3) or publishing the External app to In production avoids it (07 D12; SETUP Part 3 and §7.3).
- **One OAuth flow at a time, app-wide** (08 D2). `config create` and `config reconnect` all share rclone's fixed loopback port 53682 (§3.3, §10 H4). While one is in flight, every *Sign in* / *Sign in again* control shows its progress with *Cancel*. *Cancel* sends SIGTERM to that rclone child and returns to where the person started: Add storage goes back to its form with the name, ID and secret kept and no error line, and *Sign in again* closes. A cancel is never shown as a failure; only a sign-in that ends without a result while nobody cancelled it reads "Sign-in stopped before the storage was saved. Try again." (`AddRemoteFlow.follow`). *Cancel* cannot be pressed while the window says "Saving": rclone has finished, the storage is being saved and the list reloaded, and a cancel there would show the form for a storage that exists (`AddRemoteFlow.canCancel`, `SignInRun.cancel(in:)`). *Sign in* again straight after *Cancel* works (§3.3 single flight); if the cancelled rclone child is still not gone after `cancelledFlightWait`, it reads "Another sign-in is still open". A flow with no browser completion within `signInTimeout` (5 min) is cancelled and reported as "Sign-in timed out". A `bind: address already in use` from an auth child, or a second request, reads "Another sign-in is still open".

---

## 6. UI

Original design. A SwiftUI `MenuBarExtra` with `.window` style, needed for progress bars [Apple: MenuBarExtra]. **As built since fix/statusitem:** an AppKit `NSStatusItem` with our own panel hosting the same SwiftUI content, and the windows opened by an AppKit window host (§6.1, "The menu bar item as built"), because the `MenuBarExtra` item could not be opened inside a menu bar manager. No Dock icon (LSUIElement). Every string and state comes from `MenuPresenter` in Core, so it is unit-tested; the views only render.

**The main actor never touches a mounted volume** (08 D5). The views and `AppEnvironment` never call into the file system under a mount root: no `fileExists`, `contentsOfDirectory`, `statfs`/`stat`, and no `NSOpenPanel` pre-flight checks on mounted paths. Mount state comes only from the mount table (`mountEntry(at:)`). Each periodic probe runs at most once at a time: the health poller (S4), `ActivityMonitor` (S7) and the checklist's 3 s re-check (S9). If the previous run hasn't returned, the tick is skipped, not queued. A hung volume then costs one stuck task, not a growing pile.

### 6.1 Menu-bar icon (SF Symbols, chosen for neutrality)
| Aggregate state | Symbol | Meaning |
|---|---|---|
| No remotes mounted | `externaldrive` (outline) | idle |
| ≥1 mounted, nothing in flight | `externaldrive.fill` | ready |
| Uploads in flight or queued | `arrow.up.circle` | busy (badge shows count) |
| Any blocked / failed / authExpired / quota / cacheFull | `exclamationmark.triangle` | needs attention |

**The menu bar item as built (fix/statusitem).** Why it changed: in the owner's trial the `MenuBarExtra` item could not be used inside Bartender 7 on macOS 27.0, and worked with Bartender quit (§11). Running the copy in `/Applications` did not fix it. With Bartender 7.0.1 the item showed as a blank placeholder in the Bartender Bar; a click showed its real drive icon for a moment, then it vanished, and no panel opened. That fits two of the causes in research 11 §2.6: the window-style extra does not open from a click a manager replays, and `MenuBarExtra` gives the item no accessibility identifier. So the item is now candidate (d) of research 11 §4, an AppKit status item with our own panel:
- **The item** (`StatusItemController`) is an `NSStatusItem` the app owns. Its identity never changes: autosave name `FlashDrive.StatusItem`, accessibility identifier `com.example.flashdrive.status-item`, accessibility title "FlashDrive" (`StatusItemIdentity`). The state goes into the accessibility value and the tooltip ("FlashDrive: Uploading 3 files"), never the title. The button shows the symbol of the table above as a template image and the busy count as its title (`StatusItemAppearance`, the same mapping as `MenuBarLabel`), updated on every new state.
- **The panel** (`MenuPanelPresenter`, behind the `StatusItemPresenter` protocol so a popover or a menu can be swapped in) is a borderless, non-activating panel at pop-up-menu level on a menu material. It hosts `MenuRoot` (§6.2) unchanged and follows its height. It does not close when it loses key status, because a manager may take the focus while revealing the item.
- **Opening:** the button's ordinary target and action, and on macOS 27 also the status item's expanded interface session. The SDK on the build Mac (Xcode 26.5) does not declare that API, so the app reaches it through the Objective-C runtime by its documented names (`expandedInterfaceDelegate`, `statusItem:didBeginExpandedInterfaceSession:`, `statusItemDidEndExpandedInterfaceSession:animated:`, the session's `cancel`). The session delegate is **off by default** and the item is a plain target-and-action item (session review F1: the app links against the 26.5 SDK, for which target and action is the long-established path; the owner's failing item was one with a session delegate and no action; and the shapes reported to open from a replayed or accessibility click are the ones without a delegate). `defaults write com.example.flashdrive StatusItemUsesSession -bool true` turns it on at the next launch (`StatusItemSessionMode`), and the launch log says which mode is active (`status item ready: mode=…`). Even then it is installed only on macOS 27 and only if AppKit answers to those selectors. In session mode the panel shows when a session begins, and the session is cancelled when the panel closes (logged before the call).
- **Closing:** a second click on the item, Escape, a click outside (in another app, the menu bar or one of our windows), the session ending, and before any of our windows, alerts or file choosers shows. `MenuPanelLogic` (Core) decides: it ignores a click that arrives just after a session opened the panel (both paths fire for one click), a click that would reopen the panel just after a click outside closed it, and a click outside in the first 0.25 s. A session that ends within 1 s of the panel opening leaves it open (a manager may end it at once), and a session that begins within 0.3 s of a click closing the panel is ended and the panel stays shut. Each session end logs how long the session lasted.
- **Placement** (`MenuPanelPlacement`, Core): under the item, centred and kept 4 pt inside the visible frame of the item's screen, on any screen, but only while the pointer is over the item (within 20 pt to the side, in the menu bar band), because macOS 27 reported real-looking frames for items that were not there. If the item's frame is unusable (nil, zero size, the off-screen stub at the origin that macOS 27 reports, or on no screen) or the pointer is elsewhere, the panel opens under the pointer instead. A pointer in the top 40 pt of the usable area (where a manager's own bar hangs) puts the panel 32 pt below it, not 8 pt, so the bar stays visible. The self-test found the item's own window at `(0, 0, 35 × 0)` before any click, so the pointer is often what it goes by.
- **Windows** (`WindowHost`, research 11 §3.2 anchor 2): with no `MenuBarExtra` there is no scene on screen to hand over SwiftUI's `openWindow`, so the eight windows of §6.3 are AppKit windows hosting their SwiftUI views, one per ID, with the same titles and contents. Closing the quit, clear-cache, activity or sign-in-again window runs its *Cancel* explicitly from `windowWillClose` (`WindowCloseEffect`, `AppEnvironment.windowClosed`); the window host then drops the view, which should also run its `.onDisappear` (**UNVERIFIED** for a plain `NSWindow`, so it is only a second chance; each cancel is safe twice). Windows never join as tabs, and each reopens where it was last closed while that place is on a screen (`WindowPosition`; only the top-left is kept, because the windows size themselves to their content). The opener exists from launch (`AppEnvironment.makeShell`, called in `start`), and `WindowOpenScheduler` is unchanged, so the checklist should still open by itself. The app keeps one never-shown `Settings` scene, with its *Settings…* command taken away; whether SwiftUI still builds the main menu and its Edit commands from it alone is **UNVERIFIED** (M-15), so at launch `MainMenuFallback` logs the main menu's items and key equivalents once and adds any of ⌘W, ⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V, ⌘A that is missing (`MainMenuCheck`, §6.3).
- **Reopening** (`AppDelegate.applicationShouldHandleReopen`): a double click on the running app in the Finder, Spotlight or Launchpad shows the setup checklist while a step is open, otherwise the menu panel (`ReopenTarget`), and never SwiftUI's empty Settings window. A second copy hands over to the first before it exits (a distributed notification naming the holder's process, answered the same way; F19).
- **Checked by:** `StatusItemTests` (31 tests: identity, appearance, placement, the open and close rules, the self-test's home check) and `AppShellTests` (12 tests: the session switch, window close effects, window positions, the main-menu check, the reopen target), and the DEBUG launch mode `--self-test-shell` (`ShellSelfTest`, handled in `Entry.swift` before the single-instance lock). It runs only with `FLASHDRIVE_HOME` inside a temporary folder and never starts rclone or reads the Keychain. It makes the item under a separate autosave name, opens the panel through the button's `performClick`, checks it is on a screen and that the menu content drew, closes it by each in-process route, opens it as a reopen does, opens and closes every window (no tabs, the activity window's cancel runs on close, a window reopens where it was), installs the fallback main menu into its own plain `NSApplication`, logs the frames to `self-test-shell.log` in that home and exits by itself. No code can begin an expanded interface session or stand in for a menu bar manager, so whether the item works inside Bartender was left to the owner's check (02-acceptance, "If you use a menu bar manager such as Bartender"); it passed on 2026-11-28 (next point).
- **The owner's run inside Bartender (2026-11-28): passed.** The build was the one `scripts/install.sh` makes on the Command Line Tools fallback path (Debug, Swift 6.2, SDK 26.0, from main at the merge of fix/statusitem), installed in `/Applications`. The owner started it with the trial command (trial home, stand-in local storage, built-in mode) on macOS 27, started the same Bartender 7 as in the failed trial fourteen seconds later (process start times 04:30:13 and 04:30:27), clicked the item with Bartender running and reported that it now works; Bartender was still running a few minutes later. The app's log of that run (subsystem `com.example.flashdrive`, category `menubar`) agrees:
  - At launch: `status item ready: mode=plain target/action (default; StatusItemUsesSession not set) session delegate installed=false`.
  - In the first minute, five clicks each logged `event=itemClicked commands=show(...targetAction)`, then `panel opened path=target/action`.
  - The first click (04:30:23, four seconds before Bartender started) opened the panel at the item (`anchor=statusItem`); the item reported a real 34 × 33 frame in the menu bar, not the 35 × 0 stub the self-test saw.
  - The four clicks after Bartender started (04:30:42 to 04:30:55) all opened the panel: three at the pointer (`anchor=mouse`: the pointer was not on the item's reported frame when the click arrived) and one at the item. Our reading, not shown by the log: the pointer-anchored ones are the click Bartender replays from its own bar. Between the first click and the later ones the item's reported position changed, which fits Bartender taking over the layout (also our reading).
  - Every close was `panel closed: click outside`. A click on the item while the panel was open closed it and did not reopen it (`event=itemClicked commands=none` within about 40 ms of the close: the reopen guard).
  - The session switch was never turned on, so the plain click is what works under Bartender. The macOS 27 session path stays untested under a manager, and is not needed.
  - The main-menu check logged a full system-provided main menu (app menu; Edit with Undo, Redo, Cut, Copy, Paste and Select All; View; Window) that lacked only Close, and `MainMenuFallback` added Close. In the self-test's bare `NSApplication` there was no main menu and all seven were added.
  - **Still not verified by anyone:** the other steps of 02-acceptance "After installing the rebuilt menu bar item: checks only you can do" (closing a window cancels in real use, ⌘W, paste into a text field by hand, remembered window positions, reopening from the Finder, the second-copy hand-over); the session mode under a manager; any other menu bar manager; a build with the full Xcode, and what linking a newer SDK changes; and, as before, a real Google account, the Keychain and FUSE-T.

### 6.2 Panel contents (top to bottom)
1. **Attention banner**, shown only for global problems such as rclone missing, no FUSE runtime or extension disabled. It has one action button ("Open setup checklist").
2. **One row per remote**:
   - Name, provider and a state chip. Chip labels: *Mounted · Offline · Starting… · Retrying in 8 s · Ejecting (3 left) · Not mounted · Sign-in needed · Storage full · Rate-limited · Daily upload limit · Cache disk full · Error*. *Daily upload limit* (07 D11) is shown while health is `.rateLimited` and `RemoteActivity.lastError == .dailyUploadLimit`. Its detail line reads "Daily upload limit reached: uploads resume after Google's reset".
   - Secondary line: mount path and used/total from `about` (08 D6). For Google Drive, "used" is the account quota used, `used + other`, because Gmail and Photos count against the same quota and "Storage full" fires on the total. Dropbox uses `used` alone. Sizes use binary units (1 GB = 1024³), so the numbers match the provider's web page. The Finder volume is not scaled (07 D13 rejected).
   - Buttons depend on state: *Open in Finder · Refresh · Eject* / *Mount* / *Sign in again* / *Retry* / *Show log*. A mounted row's menu also has *Remount* (`UIAction.remount`, F18; 07 D10). The *Refresh* help text adds: "If a new file still doesn't show, choose Remount."
   - **Expandable upload list:** for each item, name, a progress bar from `core/stats.transferring`, and either "waiting 4 s" (queue `expiry`) or "retry 3, next in 20 s" (`tries`, `delay`). Per-item buttons: *Upload now* and *Postpone*.
3. **Cache line:** "Cache 1.2 GB of 2 GB" from `vfs/stats.diskCache.bytesUsed`, with *Clear cache…* (§7). Any fallback computed from disk (`directorySize`) sums allocated sizes, not file lengths, because the cache is sparse (08 D6).
4. **Footer:** *Add storage… · Settings… · Setup checklist · Quit FlashDrive*.

### 6.3 Windows and sheets
- **Activation and editing in an LSUIElement app** (08 D3). Opening any window or sheet from the panel first brings FlashDrive to the front (`NSApp.activate()`); otherwise it opens behind the active app. Every text field (Add storage, the Settings rclone path) must accept ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z. If SwiftUI's default commands don't deliver them in an LSUIElement app (**UNVERIFIED**; M-15), the app installs a never-shown menu that holds only those commands and File › Close (⌘W): `MainMenuFallback`, run once just after launch, logs what the main menu holds and adds what `MainMenuCheck` finds missing.
- **Sign-in progress** (08 D2). *Sign in again* opens the same progress sheet as Add storage's *Sign in* step. While any sign-in runs, the sheet carries *Cancel* (§5.5), and other sign-in controls show "Another sign-in is still open". *Cancel* in Add storage returns to the form with what was typed; *Cancel* in *Sign in again* closes the window. Both windows run their sign-in through a `SignInRun` (Core), which turns the stream into states with `AddRemoteFlow.follow`; `follow` reports a cancelled task as a cancel, not as "Sign-in stopped before the storage was saved". Each start is a run of its own, and only the current run changes the window: choosing *Sign in again* while one runs, or closing Add storage and signing in again, shows "Starting sign-in…" until the old child has gone, never a window with only *Close*. While "Saving", *Cancel* is shown disabled in both windows.
- **Add storage:**
  - Choose a provider.
  - Fill in the fields: display name, client ID, client secret (Drive) or app key and app secret (Dropbox). A "Where do I get these?" link opens a local copy of the §10 steps.
  - Press *Sign in*. Progress follows `AuthProgress`: "Opening your browser…", "Waiting for you to finish in the browser", "Saving", "Done → Mount now?".
  - From "Opening your browser…" until "Saving", the sheet (and *Sign in again*'s) shows *Open the browser again* next to *Cancel*. It opens the same address rclone printed, so a person whose browser did not open need not wait for the 5-minute "Sign-in timed out". *Cancel*, the timeout and any failure end the wait and remove the button.
- **Settings:** mount root; cache size, cache age and minimum free space (owner requirement R4: all three adjustable); read-ahead; runtime (Auto / FUSE-T / macFUSE); "Use FUSE-T's NFS mode" (`useFuseTNFSBackend`, route c1n); "Use without installing anything (experimental)" (`allowNFSFallback`; switching it on shows the same consent sheet as the checklist); "Don't let previews change modified dates" (`nomtime`); rclone path override; "Reveal logs".
- **Quit sheet:** shown when uploads are pending (§7, F8).
- **Eject while uploading:** an inline row state, not a modal.
- **Clear cache window** (`ClearCacheSheet`, F16; as built, build: clearconfirm). *Clear cache…* never clears by itself: the composition returns `UIEffect.askClearCache(ClearCacheQuestion)` and only the window's *Clear cache* calls `confirmClearCache(_:)`, which runs `CacheJanitor.clear` once. The text, from `ClearCachePresenter`:
  - Title: "Remove 1.2 GB of downloaded copies from this Mac?" The size is the remote's on-disk figure (`RemoteActivity.cacheBytesUsed`), the one the cache line sums. Before the monitor has measured it: "Remove the downloaded copies of <name> from this Mac?"
  - "FlashDrive will eject <name> and mount it again, so any file open from it, such as a playing video, will be interrupted. Your files stay in <name> and download again when opened."
  - Buttons: *Clear cache* · **Cancel** (default). Closing the window is *Cancel*; `ClearCacheAsking` answers each question at most once.
  - No question while uploads are pending (the janitor would refuse): the refusal notice comes at once. Nothing at all once the quit has started.
- **NFS consent sheet** (`NFSConsentSheet`), shown before `allowNFSFallback` is set. The text, in plain words:
  - "FlashDrive will use rclone's built-in NFS server instead of FUSE-T. Nothing gets installed."
  - "It is experimental and slower."
  - "While mounted, other programs on this Mac can open your files through it without a password."
  - "If another program unmounts it, FlashDrive will remount it."
  - "You can switch it off in Settings."
  - Buttons: **Use without installing** · **Cancel** (default).

### 6.4 First-run checklist (`FirstRunChecklistBuilder`)

The checklist opens automatically once per run, when the first state after the rclone search has a step not done, and is always reachable from the footer. *(As built, review1)* If that state arrives before the window opener exists (since fix/statusitem it is set at launch by `makeShell`), `WindowOpenScheduler` keeps the window owed and opens it as soon as the opener exists; before that fix, the checklist could be lost. Tested in code; not yet seen in the running app. It re-checks on open, on app activation, and every 3 s while visible.

| # | Step | Done when | Actions offered |
|---|---|---|---|
| 1 | Install rclone (official build) | `RcloneLocator` returns success | "Open rclone downloads" (https://rclone.org/downloads/ [R12]) · "Choose rclone…" (file picker → `rclonePathOverride`) · if quarantined: show the exact `xattr -d com.apple.quarantine <path>` command, with a *Copy* button and a *Run it for me* button that runs `/usr/bin/xattr` after confirmation · if a Homebrew build: explain and link the downloads page |
| 2 | Install FUSE-T | FUSE-T library present, **or** the route resolved by `MountCommandBuilding.route` is `.nfsmount` (shown as *Skipped: using built-in NFS (experimental)*) | "Open FUSE-T site" (05 §2(c) [S22]) · show the brew cask command for copying (05 §2(c)) · note "free for personal, non-commercial use" (05 [S23]) · "Use macFUSE instead" (sets the preference; step then checks macFUSE) · **only when no FUSE runtime is detected:** one-click **"Use without installing anything (experimental)"** → NFS consent sheet (§6.3) → `UIAction.useBuiltInNFS` → `allowNFSFallback = true` → `recheckBlocked()` |
| 3 | Turn on the file system extension | **MountProbe** returns `.ok`, **or** the route is `.fuseTNFS` / `.nfsmount`, which need no extension (shown as *Not needed for <route>*) | **only when FUSE-T is installed and the probe failed:** "Use FUSE-T's NFS mode instead" → `UIAction.useFuseTNFS` → `useFuseTNFSBackend = true` → `recheckBlocked()` · "Open System Settings" → General → Login Items & Extensions → File System Extensions (00 §4), plus the tip "switch to *By Category* if the toggle is greyed out" (05 §2(c) [S6]) and "running fuse-t.app shows instructions" · "Check again" (re-probe) · pluginkit state shown as a hint only |
| 4 | Add your storage | ≥1 remote in `RemoteStore.list()` | "Add Google Drive" / "Add Dropbox" · link to §10 steps |
| 5 | Mount it | ≥1 remote `mounted(.healthy)` | "Mount <name>" · on failure, show the classified error with "Show log" |

**Conditions on the consented route a** *(Design, review round 1)*:
1. It is offered only when **no** FUSE runtime is detected. When FUSE-T is present, the offer is c1n instead.
2. It is never selected without the consent sheet. Nothing turns it on automatically.
3. The row carries an *experimental* chip while on route a and an rclone of ours may be running (`phase.mayRunProcess`). A row with no process (unmounted, failed, blocked) is on no route, so it does not (review1).
4. It uses `--vfs-write-back 30s` (§4.6).
5. It relies on §3.5's stop/exit handling: `clearStaleMount`, `.spuriousUnmount` → backoff, and SIGKILL escalation.
6. **Release gate:** the option ships enabled only once I3a is green, including its second-client-unmount and SIGKILL-stale-clear cases (§8.2).
7. When a FUSE runtime later appears, the checklist suggests switching. It is not automatic, because it changes the route of a mounted remote.

The deep link `x-apple.systempreferences:com.apple.LoginItems-Settings.extension` is **UNVERIFIED**. The pane id comes from 00 §4. If it fails, we fall back to opening System Settings and showing the path as text.

### 6.5 Presentation as built (S6, merged)

Decisions the S6 builder made where §6 was silent, which a reader of the UI should rely on (build: S6-contracts.md). All wording lives in `Presentation/StatusText.swift`.
- **Icon and banner:** a global banner also makes the icon `attention`. `unmountStuck` and the rate-limit states use the `warning` tone, not `attention`. Banner precedence is rclone > runtime > extension > saved sign-ins (config password). When the environment is not known yet, the banner falls back to the `blocked` statuses. There is no extension banner on routes c1n and a.
- **Rows:** subtitle = `provider · state sentence · mount path · usage`; path and usage appear only while mounted. *Eject now* is offered only while draining for `.user`; a drain for `.settingsChanged`/`.reconnect` reads "Restarting (N left)". Action order: mounted → *Open in Finder, Refresh, Eject, Remount, Clear cache…*; `authExpired` puts *Sign in again* first, `quotaExceeded` puts *Manage storage* first, `cacheFull` puts *Clear cache…* first. The follow-up commit dropped the overflow menu: **every row action is a visible button**, wrapping over two lines on a mounted row, because `ImageRenderer` cannot draw `Menu` and visible actions are easier to find. A route-a chip ends in " · experimental" only while `phase.mayRunProcess` (review1): "Not mounted" never carries it.
- **Uploads:** rows come only from `RemoteActivity.queue`; progress is matched by name from `transferring` (its `percentage`, else bytes/size).
- **Sizes:** binary units, so 10⁹ bytes reads "954 MB"; number and unit are joined by a no-break space (U+00A0). The cache line is the sum of `cacheBytesUsed`; S9 may switch to "of <limit>" with `StatusText.cacheLine(used:limit:)`.
- **Footer** items (*Add storage…, Settings…, Setup checklist, Quit*) are a view-local `MenuFooterItem`, not `UIAction`s.
- **`.showLog`** carries `AppPaths.standard(home:).logFile(for:)`, because the frozen presenter signature has no `AppPaths`; S9 must map it itself if it ever uses non-standard paths. `MenuPresenter.model(...)` has an extra `now: Date` overload for the "Retrying in 8 s" countdown; the frozen signature delegates to it, and S9 must rebuild the model at least once a second while any row is backing off.
- **Checklist:** `todo` = the user acts now, or detection has not run yet ("Checking…"); `blocked` = waiting on an earlier step (3 on 1–2, 4 on 1, 5 on 1–4). Step 4 has no link to the §10 steps yet (S9 owns Add storage's link). Step 2, when no runtime is installed, offers in order: *Open FUSE-T site*, *Copy Homebrew command*, *Use macFUSE instead* (`.preferRuntime(.macFUSE)`, added in the S6 follow-up, §15), and *Use without installing anything (experimental)* (`.useBuiltInNFS`, consent sheet first). The macFUSE button is hidden when a runtime is installed, before detection has run, and on route a.
- **Links not yet checked:** `StatusText.googleDriveStorageURL` (`https://drive.google.com/settings/storage`) and `dropboxStorageURL` (`https://www.dropbox.com/account/plan`), used by *Manage storage*, are not cited in 04 or 05 (M-20). The rclone downloads and FUSE-T links are cited (§6.4 [R12]; 05 [S22]).
- **Snapshot mode, not the live app, has been checked.** `scripts/snapshots.sh` runs the app binary with `SnapshotRenderer.argument`, which renders every view and fixture state to PNG, light and dark, without starting the UI. The S6 builder inspected those PNGs by eye and fixed what they showed. Since S9 the running app shows real state, not `MenuFixtures`, but nobody has looked at the live panel and checklist yet (M-21). `--self-test-shell` (§6.1) opens the live panel and every window in a real process, but checks only frames and that the content drew.

---

## 7. Failure modes

Detection is always in Core and the surface is always the `MenuPresenter` output, so every row below is unit-testable with fakes.

**ErrorClassifier** maps text to classes. Inputs: JSON log lines (`msg`, `level`) and `core/stats.lastError`. Matching is case-insensitive substring; fixtures live in S7.
- `authExpired`: `invalid_grant`, `oauth2: cannot fetch token`, `token expired`, `invalid_access_token`, `expired_access_token` (only after a refresh failed).
- `dailyUploadLimit` (07 D11; checked before `rateLimited` and `quotaExceeded`): `uploadLimitExceeded`, `dailyLimitExceeded`. Google's 750 GB daily upload cap; today it would match no class. `ActivityMonitor` reports it as health `.rateLimited`, which needs no restart. The chip comes from `lastError` (§6.2). **Risk** (build: S7-contracts.md): rclone users commonly report the 750 GB cap as `Error 403: User rate limit exceeded., userRateLimitExceeded`, which classifies as `rateLimited`. Health is `.rateLimited` either way; only the chip would read "Rate-limited" instead of "Daily upload limit". M-11 checks the real wording.
- `rateLimited`: `rateLimitExceeded`, `userRateLimitExceeded`, `too_many_requests`, `429`.
- `quotaExceeded`: `storageQuotaExceeded`, `insufficient_space`, `quotaExceeded`.
- `network`: `no such host`, `network is unreachable`, `connection refused`, `i/o timeout`.

- `fuseMissing` (verified, 06 §5): `cgofuse: cannot find FUSE`. Never match on the line's `mount stopped before calling Init` prefix alone: that is also the transient FUSE-T start race (07 D1), which only ExitClassifier handles (`.fuseInitRace`, §3.5). ErrorClassifier leaves a race line as `other`.
- `portInUse` (verified, 06 §5): `bind: address already in use`.
- `mountPointMissing` (verified, 06 §5): `exit status 66`.
- `unknownRemote` (verified, 06 §5): `didn't find section in config file`.
- `configPasswordUnavailable` (verified, review round 1): `password command failed`, `unable to decrypt configuration`.
- `unmountDetected` (verified, review round 1; level **info**, so it is matched at every level): `unmount detected`.

**Exit vs running.** A process that has **exited** is classified by S4's `ExitClassifier` (§3.5), which reads the same log file. stderr is useless here: once `--log-file` is open, fatal messages go only to the file (verified for port-in-use, missing mount point and password failure). ExitClassifier keeps its own copy of the verified exit strings, because slices cannot import each other. ErrorClassifier (S7) classifies a **running** mount's log tail and `core/stats`.
- `core/stats.lastError` is absent until the first error, and then **sticky** for the process lifetime.
- So S7 classifies `lastError` only when `errors` has grown since the previous poll.

**S7 as built** (build: S7-contracts.md):
- **`ErrorClassifier`** matches case-insensitive substrings in this order: configPasswordUnavailable, unknownRemote, fuseMissing, portInUse, mountPointMissing, unmountDetected, authExpired, dailyUploadLimit, rateLimited, quotaExceeded, network. `429` counts only as a standalone number (a file named `IMG_4290.jpg` or a size of 429 does not trigger), and `downloadQuotaExceeded` is never `quotaExceeded`. `classify(logMessage:)` returns nil for benign text; `classify(lastError:)` turns unmatched non-blank text into `.other(text)`. The extra `classify(line:)` is level-aware: `unmount detected` counts at any level, the other classes at warning and above or on plain-text lines, and an unmatched error/critical line becomes `.other`. Every `.other` text is redacted and capped at 512 characters. `health(for:)`: authExpired → `.authExpired`, rateLimited and dailyUploadLimit → `.rateLimited`, quotaExceeded → `.quotaExceeded`, network → `.offline`, everything else → nil.
- **`ActivityMonitor` must be started.** `start()` (idempotent) and `stop()` exist because an actor cannot safely start work from its init; S9 calls `start()` after wiring and `stop()` at quit, and nothing polls until then. Each tick reads `mounts.statuses()` and never consumes `mounts.updates`, so S6/S9 keep that stream. Each poll reads `core/stats`, `vfs/stats` and `vfs/queue`, and `about(fs: "<id>:")` on the first poll and every 300 s after; a failed call keeps the previous values. The cadence is per remote and counted from the moment a poll **completes**. A remote that leaves `mounted` drops out of the snapshot. Its log is tailed from the end at the moment it was first seen mounted. `updates()` replays the latest snapshot to each new stream.
- **Health hold and priority** (decided by the builder): a health-bearing class is held until a success line (`upload succeeded`, `Copied (new)`, `Copied (replaced existing)`) appears, or for 300 s with no new matching error; `authExpired` is held until the mount restarts. `outOfSpace` gives `.cacheFull`. Priority, highest first: authExpired, quotaExceeded, cacheFull, rateLimited, offline, healthy. `report(_:health:)` is called only when the monitor's own classification changes, and may send `.healthy` to clear an earlier report. A newly seen mount's baseline is `.healthy`, so the monitor never overwrites a health S4 set itself (such as offline from `NWPathMonitor`). It reports nothing for exit-path classes such as `unmountDetected`; ExitClassifier owns those.
- `uploadNow`/`postpone`/`refresh` throw `ActivityMonitorError.notMounted(id)` when `mounts.rcClient(for:)` is nil; rc errors pass through unchanged.
- **`JSONLogTailer`** `init(file:fs:clock: = SystemClock(), pollInterval: = 500 ms, startOffset: Int64? = nil)`; nil starts at the file's size at init, so only later lines are reported. Every `lines()` call is its own polling stream. Truncation is size < offset; rotation is a change in the first 64 bytes or a vanished file, and rereads from 0; a partial last line waits for its newline. `parse(_:)` handles JSON (lowercased level, trimmed `msg`, RFC 3339 `time`), plain text `[YYYY/MM/DD HH:MM:SS ]LEVEL : msg`, and anything else as level ""; **messages are redacted**, so a "Show log" view can use it directly.

The Google error reasons come from 04 §1.10 and the Dropbox ones from 04 §2.9. The exact rclone wording for backend auth, rate-limit and quota errors is **UNVERIFIED** (06 §7: could not be provoked without credentialed remotes). S7 fixtures get replaced with real captured lines in manual check M-11, which lists exactly which ones were not observed live (§8.3).

Log lines follow 06 §5: `{"time","level","msg","source",…}`. **The parser must tolerate plain-text lines**: usage errors (exit 2) and early env-var lines are not JSON (06 §6 item 11).

| # | Failure | Detection | Surface | Recovery |
|---|---|---|---|---|
| F1 | **rclone missing**, quarantined, Homebrew or too old | `RcloneLocator` at launch, at each `preparing`, and on checklist refresh. A launch error `executableMissing` mid-session | Banner plus checklist step 1; remote rows `blocked(.rclone(...))` | Step 1 actions; auto-retry when the checklist re-checks |
| F2 | **FUSE runtime missing** | `FuseRuntimeDetector.detect()`; neither library present | Banner, checklist step 2; rows `blocked(.noFuseRuntime)` | Install; or the checklist's one-click, consented **"Use without installing anything (experimental)"** (§6.4) → route (a) with an "experimental" chip |
| F3 | **Extension disabled** | MountProbe fails with a classified line from its own JSON log (§3.2). **UNVERIFIED:** exact FUSE-T message; captured in M-3. pluginkit shows `-` | Banner, checklist step 3; rows `blocked(.extensionDisabled(kind))` | Open System Settings; "Check again" |
| F4 | **Token expired or revoked** | ErrorClassifier `authExpired` from the log tail or `lastError` → `report(.authExpired)`; or an exit that ExitClassifier labels `.authExpired` → `failed(.authExpired)` | Row chip "Sign-in needed", icon ⚠ | *Sign in again* → `RemoteStore.reconnect` (`--auto-confirm`, §4.4; one flow at a time with *Cancel* and a 5-min timeout, §5.5) → `restart(id, .reconnect)`. Pending uploads persist in the cache across the restart [R1] |
| F5 | **Mount point busy** | (a) non-empty folder → `blocked(.mountPointNotEmpty)`; (b) stale mount from a crash → MountPointGuard clears it with `umount`, then `diskutil unmount force`; failure → `blocked(.staleMountNotCleared(url))`; (c) **eject busy**: the process does not exit within 10 s of SIGTERM, or the mount is still present → `unmountStuck(r)`. rclone notes umount "can fail … when the mountpoint is busy" [R1] | (a) "Folder isn't empty" with *Reveal*; (b) "Couldn't clear an old mount" with *Retry*; (c) "Files on <name> are still open" with *Force eject* | Force = `forceUnmount` (`diskutil unmount force`) → `stopping`, then SIGKILL if the process is still alive after 5 s. Pending uploads are safe on disk |
| F6 | **Sleep / wake** | `NSWorkspace.willSleep` / `didWake` → `SystemEvent`. On wake: wait up to 30 s for `NWPathMonitor` to report a usable path, then health-check each mount: `core/pid` within 2 s **and** `mountEntry(at: mountPoint)` (mount-table lookup; never stats into a possibly hung volume) | Usually nothing; if a mount died, row "Reconnecting…" | rc dead → `rcUnhealthy` → `stopping` → backoff restart. rc alive but volume gone on 2 checks ≥ 10 s apart → `volumeVanished` → `stopping` → backoff restart (07 D2; the same check also runs every 5 s while mounted, not only on wake; gated by M-16, §3.5). Any relaunch waits out the 5 s settle after the exit (§3.5). Both fine → `vfs/refresh` of the root, so Finder sees overnight changes on its next re-read |
| F7 | **Network loss** | `NWPathMonitor` unsatisfied → `networkLost`; also the classifier's `network` class | Row chip "Offline: changes will upload when you're back online"; icon unchanged unless uploads are queued | No restart (the reducer cancels retries while offline). rclone keeps queued writes and retries them itself [R3]. Reads of uncached data fail in Finder; cached data keeps working. On `networkRestored`: `refreshRoot` |
| F8 | **Quit with pending uploads** | `AppDelegate.applicationShouldTerminate` returns `.terminateLater` → `QuitCoordinator.evaluate()` sums `vfs/queue` counts and sizes across all mounts. This gate is essential: **neither SIGTERM, SIGINT nor `core/quit` flushes the write-back queue, and rclone logs no warning** (06 §4.4, verified) | Zero pending → unmount all → quit. Otherwise a **Quit sheet**: "3 files (48 MB) haven't finished uploading." Buttons: **Upload, then quit** (default) · **Quit anyway** ("they'll upload next time FlashDrive mounts <name>") · **Cancel** | *Upload, then quit:* `setQueueExpiry(id, −1e9)` for every item ("as soon as possible" [R3]), poll every 1 s with live progress in the sheet. Quit when, for every mount, the queue is empty **and** `uploadsQueued == 0 && uploadsInProgress == 0`. This is the verified drain recipe (06 §4.4). A 10-minute cap then offers "Quit anyway". *Quit anyway:* SIGTERM all; files stay in `vfs-cache` and resume on the next mount with the same flags [R1] |
| F9 | Eject with pending uploads (Must 7) | `eject(id, waitForUploads: true, reason: .user)` | Row "Ejecting (3 left)…" with *Eject now* | `draining` → `unmounting` (reducer). *Eject now* (`UIAction.ejectNow`) = `waitForUploads: false`; the row then says "3 files will upload next time you mount <name>", from `unmounted(lastKnownPending)` |
| F10 | Ejected from Finder (outside our control) | From `starting`/`mounted`, the process exits with code 0 (or logs `unmount detected`) and `mountStillPresent == false` → `unmounted(lastKnownPending)` (§3.5 exit table) | Row "Not mounted", plus a pending-uploads note if the last queue count was >0 | Not auto-remounted *(Design: respect the user's eject)*. *Mount* resumes the uploads |
| F11 | rc port collision | Exit that ExitClassifier labels `.portInUse` from the **log file** (`Failed to start remote control: … address already in use`; stderr is empty) | none | `preparing` again with a fresh `RcEndpoint`; does not count as a failed attempt |
| F12 | Cache disk full | `vfs/stats.diskCache.outOfSpace == true` | Row chip "Cache disk full" | Offer *Clear cache…* (cached reads only) or lower the minimum free space |
| F13 | Quota exceeded / rate limited / daily upload limit | Classifier (`dailyUploadLimit` before `rateLimited`; 07 D11) | Chip "Storage full" / "Rate-limited, retrying" / "Daily upload limit" ("uploads resume after Google's reset") | Quota: user action (link to provider storage page). Rate limit and daily limit: rclone backs off and keeps the queued files itself; we just show it. We never pass `--drive-stop-on-upload-limit` (§4.2) |
| F14 | Config password missing from the Keychain (item deleted, or prompt denied) | The helper exits 1; rclone exits 1 and logs `password command failed: exit status 1` (verified) → ExitClassifier `.configPasswordUnavailable` | Rows `blocked(.configPasswordUnavailable)`, banner "FlashDrive can't unlock its saved sign-ins" | Retry (re-prompts). "Reset sign-ins" deletes all `<id>.conf`, after a warning, and the user re-adds remotes. The data loss is explained, per rclone's "no way to recover" [R2] |
| F15 | Orphan rclone after an app crash | At launch, `adoptOrCleanOrphans()` reads `run/*.json` and checks the pid is alive and its executable is the recorded rclone path | none | `core/quit` with the stored creds (or SIGTERM), wait for the unmount, then normal auto-mount |
| F16 | Clear cache requested | `CacheJanitor.clear(id)` | *Clear cache…* asks first, in a small window (§6.3): "Remove 1.2 GB of downloaded copies from this Mac?" (without a size yet: "Remove the downloaded copies of <name> from this Mac?"), then "FlashDrive will eject <name> and mount it again, so any file open from it, such as a playing video, will be interrupted. Your files stay in <name> and download again when opened." Buttons *Clear cache* · **Cancel** (default); closing the window is *Cancel*. The size is the remote's on-disk figure, the one the menu's cache line sums (`RemoteActivity.cacheBytesUsed`). While uploads are pending there is no question, only the refusal notice: "<name> still has 2 files to upload. Clear the cache once they're uploaded." Once the quit has started, neither the choice nor the answer does anything (build: clearconfirm) | Refuse while `uploadsQueued + uploadsInProgress > 0`. Otherwise read `vfsStats().diskCache.path` and `.pathMeta` while mounted, check both are inside `paths.cacheDir`, then eject(wait: true, reason: .clearCache) → delete exactly those two dirs → mount (§4.3) |
| F17 | **Spurious NFS unmount** (route a only): another local NFS client unmounted the export | From `mounted`, exit code 0 or `unmount detected` **with** `mountStillPresent == true` (verified, review round 1) | Row "Reconnecting…" plus a one-time note: "Another program disconnected <name>." | `clearStaleMount`, then `backoff(.spuriousUnmount)`. It counts towards the restart window, so a loop ends in `failed` |
| F18 | A file made elsewhere shows "No such file" in Finder although *Refresh* ran (07 D10). Cause UNVERIFIED: probably FUSE-T caching the negative lookup above rclone, so `vfs/refresh` cannot clear it (07 L9) | User report; not detectable | Tip in the *Refresh* help text: "If a new file still doesn't show, choose Remount." | Row menu *Remount* → `UIAction.remount(id)` → `restart(id, reason: .reconnect)`: no drain, relaunch after the 5 s settle (§3.5). Pending uploads stay in the cache and resume after the remount [R1] |
| F19 | Second launch of the app (08 D4) | `Entry.swift`: after helper mode and the snapshot renderer, an exclusive `flock` (`InstanceLock`, LOCK_NB, O_CLOEXEC) on the per-user file `$(getconf DARWIN_USER_CACHE_DIR)/com.example.flashdrive.instance.lock` is already held. It is taken before anything can start rclone, and held until exit. It is per user, not per home, so a Debug `FLASHDRIVE_HOME` trial and a normal copy also exclude each other (review1 follow-up; it replaced a bundle-ID check that two simultaneous launches could both pass) | No surface: the existing instance comes to the front and shows the checklist or the menu panel, as a reopen does | The new process first posts the hand-over notification `com.example.flashdrive.reopen` naming the holder's pid (fix/statusitem), then activates the holder by the pid in the lock file (retrying up to 2 s, then by bundle ID) and exits 0. If the lock file cannot be opened at all, it logs that and falls back to the bundle-ID check. Helper mode (`--rclone-config-password`) is handled **first** and never checks for other instances, because rclone calls it while the app runs. Two instances would each adopt or clean the other's mounts (F15) |
| F20 | **Finder sidecars upload** (route a measured; c1/c1n not yet, M-22): `.DS_Store` and `._*` written through the mount reach the provider although `--exclude` hides them (§4.6; build: S4-contracts.md) | Route a: seen in `vfs/queue` while they wait for write-back. I3a's sidecar tests | Every route: held back in rclone's upload queue, never uploaded, discarded with the cache once nothing else is waiting to upload; the consent sheet says so. Ones already on the provider are hidden and left alone. A file copied in on purpose with such a name is held too. Route a cannot keep tags and other Finder information on copied files (M-22) | Fixed by the hold on every route (§4.6); it needs a queue reading within each 30 s delay (App Nap is held off while a drive is mounted; limits in §4.6). FUSE-T routes: if M-22 still shows one, add FUSE-T's `-o noappledouble` (§4.2; SETUP §7.5) and re-run M-22 |

---

## 8. Test strategy

### 8.1 Unit tests (`swift test`, no network, no rclone, under 10 s)

They use Swift Testing (00 §3.2 confirmed it works). Fakes are provided in S0 so every slice can test against the contracts on day one:
- **`FakeProcessRunner`:** matches a scripted rule (executable plus argv prefix) to a `ProcessResult`, or to a `FakeRunningProcess` whose stdout and stderr lines, exit code and exit timing the test controls. It records every `ProcessSpec`, and tests assert on argv and env, for example "`RCLONE_RC_PASS` is in env, not in argv".
- **`FakeRcServer`:** a real HTTP/1.1 server on `127.0.0.1:0`, built with Network.framework (`NWListener`; no third-party dependency). It checks Basic auth and returns 401 on a mismatch, serves JSON fixtures per command path (`Fixtures/rc/*.json` copied from [R3]'s examples), takes scripted sequences (queue 3 → 1 → 0) and can inject latency and drop connections. It exercises the **real** `RcClient`, `URLSession` included.
- **`FakeRcClient`:** an in-memory `RcClienting` for MountManager, ActivityMonitor and QuitCoordinator tests.
- **`FakeFileSystem`, `FakeSecretStore`, `FakeClock`** (manually advanced, so backoff tests are instant), **`FakeRcloneLocator`, `FakeFuseRuntimeDetector`, `FakeMountProbe`**.

What is covered:
- Every `reduceMount` row in §3.5, table-driven.
- The argv golden tests for the four routes (c1, c1n, c2, a).
- Redaction.
- Error classification fixtures.
- Presenter output for every `MountPhase` × health.
- Checklist step states.
- Settings validation.
- The quit and eject decision logic.
- `unmountAll` returning only once its own force-unmount and stale-mount commands have finished (`MountTeardownTests`, §3.5).
- The sign-in window (§3.3, §5.5, §6.3; Δ47, Δ48): *Open the browser again* keeps the address rclone printed for the whole wait (`OpenBrowserAgainTests`, `AddRemoteFlowTests`); *Cancel* returns to the form, cannot cancel while saving, a restarted sign-in shows only the new run, and a sign-in after a cancel waits at most `cancelledFlightWait` for the old one (`SignInCancelTests`, against the real `RemoteStore` and `FakeProcessRunner`); the ticket guards of `Flight` (`SignInSlotTests`, suite "Single sign-in slot"). The App wiring of these windows has no test.

### 8.2 Integration tests (`scripts/integration.sh`, real rclone, **no cloud account**)

These are gated by environment variables so that CI and other workers never need rclone. They use rclone's local backend [R7][R2]. Every MountManager or CacheJanitor test (I3a, I3, S8) uses a **named `local` remote** (`NewRemote.local`, so `type = local`). An `alias` or `:local:` remote lands in a different `vfs/` subdirectory, verified in review round 1 (§4.3). Only I1 and MountProbe use `:local:`.
- The rclone binary comes from `FLASHDRIVE_RCLONE=<path>`. On this Mac a verified v1.76.0 already sits at `.tools/rclone/rclone-v1.76.0-osx-arm64/rclone`; it is git-ignored, and 06 §1 checks its hash and signature.
- **I3a needs no FUSE runtime**, because 06 §4 showed nfsmount works here. The full MountManager path can therefore run on every dev machine today, on route (a).

| ID | Needs | What it proves |
|---|---|---|
| I1 | rclone | `RcClient` against real rclone: run `rclone serve webdav :local:<tmp>/src --vfs-cache-mode full --vfs-write-back 30s --rc --rc-addr 127.0.0.1:<p>` with rc creds **via env** (verified in 06 §6 item 10; this test guards against regressions). 06 §3 already exercised the same rc methods via `rcd` plus an rc-started mount, so the `serve webdav` variant is optional. PUT a file over WebDAV, then: `vfs/queue` shows it; `setQueueExpiry(-1e9)` uploads it; `vfs/stats` counts change; wrong password → 401 → `.unauthorized`; **no** credentials on `vfs/stats`, `vfs/queue` and `core/stats` → 401; `core/pid` decodes `{"pid":Int}`; `refresh(dirs:["sub"], recursive:false)` → OK; SIGTERM → exit **0 or 143**, both a clean stop, plus `Signal received: terminated` in the log and no `panic:` (verified, review round 1, as was `serve webdav` exposing vfs/*; the exit code was corrected after 25 runs, build: I1-exit-code-finding.md). **As built** (build: S2-contracts.md, I1-exit-code-finding.md): `RcClientIntegrationTests`, gated by `FLASHDRIVE_RCLONE`, is one of the two integration tests on main and passes 25/25. The `refresh(dirs:["sub"])` call returns HTTP 200 with a `"gone"` result in v1.76.0, which the client throws as `.http(200, …)` (§3.4) |
| I2 | rclone | `RemoteStore` with `NewRemote.local`: `config encryption set` on the new path, then `config create` into it, via `--password-command` pointing to a test script that prints a fixed password. Then: the first content line, after the `# Encrypted rclone configuration File` comment and a blank line, starts with `RCLONE_ENCRYPT_V0:` (build: S5-contracts.md); the file is mode 0600; the file on disk does not contain the plain path string; `listremotes` lists the remote; `remove` deletes it; a helper that exits 1 → `.configPasswordUnavailable` from the log, **although `config encryption set` itself exits 0** (§3.3). **Plus the local-root trap:** with the working directory set to scratch, `rclone lsf <id>:` lists scratch while `rclone lsf <id>:<rootPath>` lists the chosen folder, which is why `RemoteRecord.rootPath` exists. Guards the §5.2 order (verified in review round 1). **As built** (build: S5-contracts.md): `RemoteStoreIntegrationTests`, gated by `FLASHDRIVE_RCLONE`, is the second integration test on main and passes |
| I3a | rclone only | Same scenario as I3 on **route (a), nfsmount**, with a **named `local`** remote. Mount → `mountEntry` appears → write → queue → eject(wait) with drain → file in the source dir → kill mid-queue, remount on the same cache dir → upload resumes (all individually observed in 06 §4.2–4.4). **Plus the route-a release gate (§6.4):** (1) a second `mount_nfs` of the export, then its unmount → our exit lands in `backingOff(.spuriousUnmount)` with the stale entry cleared, then remounted; (2) SIGKILL the child → `clearStaleMount` succeeds without sudo → remount; (3) CacheJanitor clears exactly `diskCache.path` + `pathMeta`; (4) the rc port is taken → `.portInUse` → relaunch, not counted (review round 1 observed each by hand). **Plus the sidecar test (07 D3):** write `._probe` and `.DS_Store` through the mount, wait past write-back, and assert that `rclone lsf` of the backend lists neither; also record what the writer saw (success or an error). If they still upload, the excludes only hide, and §4.2 falls back to FUSE-T's `-o noappledouble`. **As built** (build: S4-contracts.md): `MountNfsIntegrationTests.swift`; every case passed on the S4 branch with main merged in, and the sidecar case was then recorded as an expected failure: both files reached the backend, so on route a the excludes only hide (§4.6, F20). FUSE-T's fallback cannot apply on this route; M-22 checks the FUSE-T routes. **Since fix/sidecars (merged 2026-11-28):** the sidecar cases run with an `ActivityMonitor` and pass plainly, no longer as an expected failure. `heldHelperFilesNeverUploadWhenRewrittenOrRenamed`: held helper files stay held after a rewrite, a file rename and a folder rename, none uploads, one uploaded before the poll keeps its stored copy when rewritten, and the eject does not wait for them. `aQuitKeepsTheCacheARestartHoldsThemAgainAndAnEjectDiscardsThem`: *Quit anyway* with a real file owed keeps the cache, the restart holds both reloaded helper files (written in a subfolder) again while the real file uploads, and the eject then ends with nothing pending and the clean-up gives the cache back, helper files included. `preexistingHelperFilesSurviveAndACopyWithAttributesUploadsNoHelperFile`: helper files already in the backend stay unchanged after Finder-style writes of the same names and an eject that waited, and a `cp` of a file with an extended attribute lands intact with no `._` file |
| I3 | rclone + FUSE-T + extension on (`FLASHDRIVE_FUSE=1`) | `MountManager` end to end on a `local` remote: mount → volume appears → write a file through the mount → `vfs/queue` non-empty → eject(wait) → file is in the source dir → unmounted. Also records `f_fstypename` per route (proves `CGOFUSE_LIBFUSE_PATH`), confirms that `diskCache.path`/`pathMeta` (what CacheJanitor deletes) sit under `paths.cacheDir`, and kills rclone mid-queue, then remounts and checks the upload resumes [R1] |
| I4 | rclone + FUSE-T | `MountProbe` (exact §3.2 argv) returns `.ok`; with the extension off (manual toggle) it returns `.extensionDisabled`, and its `probe.log` error lines are saved as the F3 fixture. A c1n mount (`-o backend=nfs`) works with the extension off. **Not run yet:** no FUSE runtime is installed on the build Mac. Run it with `FLASHDRIVE_FUSE_EXTENSION=off` for the off case; it prints `probe.log`, so the placeholder markers of §3.2 can be replaced (build: S1-contracts.md) |
| I5 | login keychain (`FLASHDRIVE_KEYCHAIN=1`) | `KeychainSecretStore` write → read → delete, using a unique service name per run. **Not run yet** (build: S5-contracts.md) |
| I6 | rclone only (no cloud account) | **Owner requirements R2 and R3** (`docs/REQUIREMENTS.md`). Owned by **S4** (`MountNfsIntegrationTests.swift`). A **named `local`** remote is mounted by `MountManager` on **route (a), nfsmount**. (1) `mkdir` of a folder inside the mount → it exists in the backing folder at once, with no write-back wait. (2) A nested folder (`a/b/c`) → the same. (3) A file copied into the mount, and (4) a file copied into a folder created in step 1 → after the route's write-back delay (30 s, §4.6) plus a margin, and once `vfs/queue` is empty, each exists in the backing folder and is **byte-for-byte identical** to the source (compare the bytes or a SHA-256, not only the size) |
| I7 | rclone only (no cloud account) | **Owner requirement R4 on route a, since research 12** (`MountReadCacheIntegrationTests.swift`; it replaced `MountStreamingReadIntegrationTests`, which asserted 0 KiB in the cache during and after a read, true only for the withdrawn `writes` mode). Three tests. (I7) A named `local` remote is mounted by `MountManager` on nfsmount with the default 2 GiB limit; the running rclone's argv carries `--vfs-cache-mode full`, `--vfs-cache-max-age 30s`, `--vfs-read-ahead 2M` and `--buffer-size 0`. 8 MiB at the start and 8 MiB at 60 % of a 320 MiB file are read and compared byte for byte; with the file still open the cache folder's allocated size must be at least 3/4 of the 16 MiB read and at most the 16 MiB plus 2 MiB of read-ahead per place plus 1 MiB (21,504 KiB), and below a quarter of the file; after closing, with nothing pressed, it must be back to at most 256 KiB within 90 s. Then a new folder must be in the backing folder at once, and a 64 KiB `cp -X` copy must arrive byte-identical after the write-back. (I7b, `readingAWholeFileKeepsItAboveTheLimitThenTheLimitGivesItBack`) The whole 320 MiB file read with the limit at 64 MiB must keep at least 9/10 of it and be back near zero within 90 s; this proves the size limit, not the age, which I7 proves. (I7c) Through the whole composition: read 8 MiB of a 64 MiB file, *Eject*: the cache folders must be gone within 10 s of the unmount; mount again, read, quit: they must be gone when `finalize()` returns. **Measured (2026-11-28):** 16,388 KiB kept for 16,384 KiB read, 0 KiB 57.8 s after closing; with the 2 MiB read-ahead 20,484 KiB, 0 KiB 57.8 s after closing; 327,684 KiB for the whole file with the 64 MiB limit, given back 28.8 s after closing by the limit at the first poll after the grace (before the 30 s age could apply); eject: unmounted after 1.3 s, cache gone after 1.5 s; quit: gone when the 0.2 s quit returned |

### 8.3 Manual checks (need the human; follow and record them in `docs/design/02-acceptance.md`)

| ID | Check |
|---|---|
| M-1 | Mount Google Drive: the volume appears in Finder with the right name; file sizes are right; `du -sh` of `vfs-cache` stays ~0 until a file is opened (M1) |
| M-2 | The volume shows its display name, not "localhost", with `-o location=` on FSKit. Note what the sidebar shows |
| M-3 | Turn the FUSE-T extension off → the checklist goes red at step 3 → save the probe log → turn it on → green. **The `extensionDisabled` markers are placeholders** (`disabled`, `not enabled`, `enable the`, `login items`), never seen from a real FUSE-T (§3.2; build: S1-contracts.md). If the checklist does not go red, the probe log's real error line is the fix: put it in the F3 fixture and the marker list. Also check the FUSE-T pluginkit line's bundle ID against the hand-made fixtures |
| M-3b | With the extension still off: *Use FUSE-T's NFS mode instead* → repeat M-1 and M-6 on route c1n. Note any "Network Volumes" prompt (SETUP §2.5) |
| M-4 | Open a large video: playback starts before the whole file downloads; the cache grows by roughly what was read (M2). On route a, also open a folder of ten or more videos in icon view, with a Quick Look meanwhile, then in list view: icon view may still be slow there (research 12 §6.4; list view reads less); write down what you see. Previews and playback on route a on the owner's Google Drive: confirmed 2026-11-29; the rest of this check is still open |
| M-5 | Set the cache to 1 GiB, read 2 GiB of files: the cache settles near 1 GiB; *Clear cache…* asks first (Cancel changes nothing), then *Clear cache* empties it (M3) |
| M-6 | Copy 20 files in, then pull the network: the queue shows retries; reconnect: they upload; quit mid-upload with *Upload, then quit*; again with *Quit anyway*, then relaunch: the uploads resume (M5, M7) |
| M-7 | Quick Look a file, then check whether its remote modified time changed and whether it re-uploaded; repeat with "nomtime" on (05 gap) |
| M-8 | Rebuild the app: does a Keychain prompt appear? *Always Allow* → mounts start (§5.3) |
| M-9 | Revoke the app's access in Google account settings → "Sign-in needed" appears → *Sign in again* works (F4; confirms `config reconnect`). On the way: *Open the browser again* stays for the whole wait, choosing *Sign in again* while one runs shows "Starting sign-in…" until the old run has gone, and *Cancel* is disabled while saving (Δ47, Δ48) |
| M-10 | Fallback: install macFUSE 5.5, set runtime to macFUSE, repeat M-1, M-4 and M-6 (c2 smoke test, 05 §4) |
| M-11 | Copy real log lines for an expired token, a rate limit and a full quota (where reproducible) into the S7 fixtures. **Not observed live, so replace each** (build: S7-contracts.md; status per file in `Fixtures/logs/README.md`): `auth-expired.jsonl` (oauthutil `couldn't fetch token … maybe token expired?`, `invalid_grant`, Dropbox `expired_access_token`/`invalid_access_token`); `rate-limited.jsonl` (`rateLimitExceeded`, `userRateLimitExceeded`, `too_many_requests`, an HTTP 429 line); `daily-upload-limit.jsonl` (`uploadLimitExceeded`, `dailyLimitExceeded`: the reason codes are from 07 D11, the text in front is invented); `quota.jsonl` (`storageQuotaExceeded`, `insufficient_space`, `quotaExceeded`); `network.jsonl` (`no such host`, `network is unreachable`, `i/o timeout`, `connection refused`, each inside rclone's `vfs cache: failed to upload try #N` line). Already real: `benign.jsonl` (names and sizes illustrative), `unmount-detected.jsonl`, and the two verified substrings of `password-failed.jsonl`. Also capture a `core/stats` with `lastError` and `transferring` to replace the hand-built `Fixtures/rc/core-stats-transferring.json` (build: S2-contracts.md), and a Drive `operations/about` to confirm `other` (`Fixtures/rc/operations-about-drive.json`, build: S0.2-contracts.md). **Risk:** Google's 750 GB daily cap may arrive worded as a rate limit (`Error 403: User rate limit exceeded., userRateLimitExceeded`), which classifies as `rateLimited`, not `dailyUploadLimit`. Health is `.rateLimited` either way; only the chip text differs. Record which wording appears |
| M-12 | Edit a file on the web: on Drive it appears in Finder within about the 30 s poll interval (07 D6); on Dropbox within dir-cache-time + poll-interval (~6 min); on either, at once after *Refresh* (M6). Also create a file on the web, look it up in Finder **before** it exists, then after: if it still says "No such file" after *Refresh*, check that *Remount* fixes it (F18) |
| M-13 | Sleep the Mac for 10 min with a mount active → wake → the mount still works or recovers by itself (F6) |
| M-14 | Delete a file in Finder: note whether it goes to the Mac Trash or straight to Drive's trash (05 open question) |
| M-15 | Paste a client ID and secret into Add storage with ⌘V, and a path into the Settings rclone-path field. Launch from Finder and at login, then repeat. Also: every window opens in front of the active app (§6.3; 08 D3) |
| M-16 | **Gate for 07 D2.** Eject a c1 volume in Finder. Record whether rclone exits by itself, and its exit code. If it stays alive, S4 retargets the `volumeVanished` row to `stopping(.unmounted(.user))` (§3.5). Also note any `mount stopped before calling Init` line on a mount right after an unmount (07 D1) |
| M-17 | Open FlashDrive while it is already running: the running instance comes to the front, and no second menu-bar icon appears (F19; 08 D4) |
| M-18 | **R2.** On the mounted Google Drive, choose New Folder in Finder and name it. It appears at drive.google.com within a few seconds |
| M-19 | **R3.** Drag a file from the Desktop onto the drive in Finder. The menu shows it uploading, then done. It then appears at drive.google.com with the same size. Finder's copy ends when the file is staged in the cache, before the upload finishes (`docs/REQUIREMENTS.md` R3) |
| M-20 | **Storage-management links.** On a Drive row and a Dropbox row in `quotaExceeded`, choose *Manage storage*. Check that `https://drive.google.com/settings/storage` and `https://www.dropbox.com/account/plan` (`StatusText.googleDriveStorageURL`, `.dropboxStorageURL`) open the right signed-in page. Neither URL is cited in 04 or 05 (§6.5; build: S6-contracts.md) |
| M-21 | **Look at the live UI.** Once S9 feeds real state, open the menu panel and the setup checklist in the running app, and compare them with the S6 snapshot renders (`scripts/snapshots.sh`). So far only the snapshot PNGs have been checked by eye (§6.5; build: S6-contracts.md) |
| M-22 | **Finder sidecars on FUSE-T.** On route c1 (then c1n, if M-3b ran), make a folder on the mounted Drive, change its Finder view so Finder writes `.DS_Store`, and copy in a file with Finder metadata (a colour tag), so a `._*` file may be written. Wait past write-back, then check the folder at drive.google.com. Record which sidecars appear. FlashDrive holds them back and never uploads them on every route (§4.6, F20); if one uploads here, add `-o noappledouble` (SETUP §7.5) and repeat. On route a, also record what Finder shows when copying the tagged file, and whether it keeps the folder's view settings after an eject and a remount |
| M-23 | **Gate for `writes` mode on the FUSE routes (R4, §3.6).** Route a streamed reads with no disk cache (`writes`) from 2026-11-27, because its reads arrive read-only, until research 12 showed that this made every 32 KiB read a new cloud download; it is now `full` too (§4.6). The FUSE routes stay `full` until this is known for them. On route c1 (then c1n, if M-3b ran), with rclone at `--log-level DEBUG`, open files the way the owner does: Quick Look an image and a video in Finder, open them in Preview and QuickTime Player (or another video player), and play the video. Record from the log the `OpenFile: flags=…` of each open (`O_RDONLY` or `O_RDWR`), as 09 G7 did for route a. Then play a video larger than the cache limit from start to end once in `full` and once in `writes` mode, and record the cache folder's `du -sk` during and after each play, with the Finder copy and new-folder steps of M-18 and M-19 repeated in `writes` mode. Only if every read-only use arrives as `O_RDONLY` and `writes` keeps the play at near 0 may `cacheMode(for:)` switch that route to `writes` |
| M-24 | **The disk image downloaded.** Make it with `scripts/package-dmg.sh`, bring it to a Mac as a download (quarantined), open it, drag the app to Applications and open it. Record macOS's exact words at the first open and the *Open Anyway* steps in Privacy & Security; nobody has watched them (`docs/RELEASING.md`) |
| M-25 | **The first start of the Release build** on the owner's existing settings and Keychain item (same app identifier): quit the installed copy first, then start the Release build from the disk image and use it as usual. The Release build has never run as an app; only `--render-snapshots` has |
| M-26 | **The sign-in window in Add storage**, in the Part 1 trial so the storage stays in the trial folder: *Open the browser again* stays for the whole wait, *Cancel* returns to the form with what was typed and no failure line, an immediate second *Sign in* shows "Starting sign-in…" and not "Another sign-in is still open", and *Cancel* is disabled while saving (Δ47, Δ48) |

---

## 9. Milestone plan: thin vertical slices

Rules:
- **S0 runs first, alone.** It freezes `Interfaces/*.swift` exactly as in §3, plus the fakes. After S0, a worker who needs an interface change appends a line to `requests.md` and does not edit the interface file; the manager routes the change.
- Each wave has **three slices with disjoint files**, one per worker (A, B, C). A slice may import any `Interfaces/` type and any S0 fake, never another slice's concrete type. Concrete types are wired together only in `App/Sources/AppEnvironment.swift`, which S9 owns.
- Every slice must leave `scripts/test.sh` green, and `scripts/build.sh` green when it touches App/. Each slice ships its own tests.
- Paths below are relative to `FlashDriveCore/Sources/FlashDriveCore/` (src), `FlashDriveCore/Tests/FlashDriveCoreTests/` (test), `FlashDriveCore/Tests/FlashDriveIntegrationTests/` (itest) or the repo root.

### S0 — Skeleton and frozen contracts (one worker, before the waves)
- **Files:**
  - root: `project.yml`, `.swiftlint.yml`, `scripts/{bootstrap,build,test,integration,lint,style,check-prereqs}.sh`
  - `App/Sources/Entry.swift`: `@main`; if `--rclone-config-password` is passed, call `PasswordHelper.run`, a stub returning 1 until S5; otherwise start the app.
  - `App/Sources/FlashDriveApp.swift`: MenuBarExtra showing "FlashDrive" + Quit.
  - `App/Resources/Assets.xcassets`
  - `FlashDriveCore/Package.swift`
  - src: `Interfaces/{Types,Processes,FileSystem,Environment,Remotes,Credentials,RC,Mount,Settings,Telemetry,Lifecycle,Presentation}.swift`, holding **every** protocol and type in §3 and in S5–S9 below, verbatim
  - src: `Support/{SystemProcessRunner,LocalFileSystem,SystemClock,AppPaths,Redactor}.swift`
  - test: `Fakes/{FakeProcessRunner,FakeRunningProcess,FakeFileSystem,FakeSecretStore,FakeClock,FakeRcClient,FakeRcloneLocator,FakeFuseRuntimeDetector,FakeMountProbe,FakeRemoteStore,FakeMountManager,FakeActivityMonitor}.swift`
  - test: `SmokeTests.swift`, `RedactorTests.swift`, `SystemProcessRunnerTests.swift` (runs `/bin/echo`, `/bin/sh -c 'exit 3'` and a sleep with a timeout; `/bin/cat` with no stdin data exits at once, which proves stdin is `/dev/null`; a spec's `qualityOfService` reaches `Process`), `AppPathsTests.swift`, `ByteCountTests.swift`, `SemanticVersionTests.swift`
  - itest: `IntegrationGate.swift` (helpers that skip unless the env flags are set)
- **Interfaces exposed:** all of §3.0–3.6 and the declarations listed under S5–S9.
- **Tests / verify:** `scripts/test.sh` passes. `scripts/build.sh` passes. Then `codesign -dv build/…/FlashDrive.app` prints `Signature=adhoc`; `plutil -extract LSUIElement raw …/Info.plist` prints `true`; `codesign -d --entitlements - …` prints nothing.

### Wave 1

**S1 — Environment detection (A)**
- **Files:** src `Environment/{RcloneLocator,RcloneVersionParser,FuseRuntimeDetector,PluginKitParser,MountProbe}.swift`; test `{RcloneLocatorTests,RcloneVersionParserTests,FuseRuntimeDetectorTests,PluginKitParserTests,MountProbeTests}.swift`, `Fixtures/rclone-version/{official,brew,old}.txt`, `Fixtures/pluginkit/*.txt`; itest `MountProbeIntegrationTests.swift` (I4).
- **Exposes:** `struct RcloneLocator: RcloneLocating` with `init(runner: any ProcessRunning, fs: any FileSystemProbing, home: URL)`; `struct FuseRuntimeDetector: FuseRuntimeDetecting` with `init(runner:fs:)`; `struct MountProbe: MountProbing` with `init(runner:fs:clock:)`.
- **Tests:** every `RcloneProblem` case; search order; the go/tags rule; the pluginkit `+`/`-`/missing cases; the probe's exact §3.2 argv (asserted on the recorded `ProcessSpec`: `--config <appSupport>/probe.conf`, `--cache-dir <scratch>/cache`, `-o backend=fskit`, the JSON log flags, no `--rc`); probe ok / timeout / disabled / failed classified from scripted `probe.log` lines, with stderr empty; the 60 s timeout; a race line (`mount stopped before calling Init` without `cannot find FUSE`) → one re-run after 5 s, while the full `cannot find FUSE` line never re-runs.
- **Musts:** M9 (detection).

**S2 — RcClient (B)**
- **Files:** src `RC/{RcClient,RcClientFactory,LoopbackPortAllocator,RcRequest}.swift`; test `Fakes/FakeRcServer.swift`, `{RcClientTests,LoopbackPortAllocatorTests,RcEndpointTests}.swift`, `Fixtures/rc/{core-pid,core-stats,core-stats-idle,core-stats-transferring,vfs-stats,vfs-queue,vfs-queue-empty,vfs-refresh,operations-about,operations-about-drive,error-401}.json` (`operations-about-drive` carries `other`, 08 D6); itest `RcServeIntegrationTests.swift` (I1).
- **Exposes:** `struct RcClient: RcClienting` with `init(endpoint: RcEndpoint, session: URLSession = .shared)`; `struct RcClientFactory: RcClientMaking`; `struct LoopbackPortAllocator: PortAllocating`.
- **Tests:**
  - Each command's request path, body and auth header.
  - Decoding each fixture. The review-round-1 pins (§3.4):
    - `core-pid` is `{"pid":Int}`;
    - `core-stats-idle` has no `lastError` or `transferring`, and an integer `speed`;
    - `vfs-queue-empty` is `{"queue":[]}`;
    - `vfs-stats` carries `diskCache.path` and `pathMeta`.
    - `operations-about-drive` decodes `other`; `operations-about` (no `other`) decodes it as `nil`.
  - `refresh` encodes `dir`, `dir2`, … and `"recursive":"true"` as a string, and uses the 120 s timeout when recursive.
  - 401 → `.unauthorized`; connection refused → `.unreachable`; timeout.
  - Random endpoint strength and charset.
- **Musts:** M6 (refresh), M7 and M8 (data).

**S3 — Settings and the command builder (C)**
- **Files:** src `Settings/SettingsStore.swift`, `Mount/MountCommandBuilder.swift`, `Support/PasswordCommandQuoting.swift`; test `{SettingsStoreTests,SettingsValidationTests,MountCommandBuilderTests,PasswordCommandQuotingTests}.swift`, `Fixtures/argv/{c1,c1n,c2,a,c1-drive}.golden.txt` (`c1-drive` = c1 for a Google Drive remote, with the Drive-only flags).
- **Exposes:** `actor SettingsStore: SettingsStoring` with `init(file: URL, fs: any FileSystemProbing)`; `struct MountCommandBuilder: MountCommandBuilding`, which includes the pure `route(for:settings:)` rule (§3.5); `enum PasswordCommandQuoting { static func quote(_ executable: URL, _ args: [String]) -> String }`, following rclone's CSV rule [R2].
- **Tests:**
  - Golden argv and env for the four routes. c1n = c1 with `-o backend=nfs` and `--vfs-write-back 30s`; a = §4.6.
  - `route(for:settings:)`, one case per branch of the §3.5 rule: `nfsmount` only with `allowNFSFallback` and no runtime; `fuseTNFS` only with FUSE-T and `useFuseTNFSBackend`.
  - `--ask-password=false` is present on every route.
  - Every route carries `--vfs-cache-mode full`, `--vfs-cache-poll-interval 30s`, `--exclude ._*` and `--exclude .DS_Store` (07 D3–D5). *Since research 12 (§3.6), route a carries `--vfs-cache-mode full` with a fixed `--vfs-cache-max-age 30s`, `--vfs-read-ahead 2M` and `--buffer-size 0`; `cacheModeDependsOnTheRoute`, `readAheadFollowsTheSettingOnlyOnTheFuseRoutes` and `builtInModeReadValuesIgnoreTheAgeAndBufferSettings` pin them per route.*
  - A Drive remote gets `--dir-cache-time 1000h --poll-interval 30s --drive-chunk-size 64M`. A Dropbox or local remote gets the settings values and no `--drive-*` flag. No route ever carries `--drive-stop-on-upload-limit` (07 D6, D7, D11).
  - The mount `ProcessSpec.qualityOfService` is `.userInitiated` (07 D17).
  - The rc password is in env and never in argv.
  - `CGOFUSE_LIBFUSE_PATH` matches the route.
  - `nomtime` toggles.
  - A path with spaces is quoted.
  - Settings round-trip; a corrupt file falls back to the default and keeps a `.bak`.
  - Every validation issue fires.
- **Musts:** M1, M2, M3 (bounds), M5, M6 (flags).

### Wave 2

**S4 — MountManager (A)**
- **Files:** src `Mount/{MountReducer,MountManager,MountSupervisor,MountPointGuard,RunRecord,ExitClassifier}.swift`; test `{MountReducerTests,MountManagerTests,MountPointGuardTests,RunRecordTests,ExitClassifierTests}.swift`, `Fixtures/exit-logs/{port-in-use,password-failed,no-password,fuse-missing,fuse-init-race,mountpoint-missing,unknown-remote,unmount-detected,sigterm-clean}.jsonl` (copied from the review-round-1 captures and 06 §5; `fuse-init-race` is synthesised from 06's fuse-missing line with `cannot find FUSE` removed, until I3 or M-16 captures a real one); itest `MountLocalIntegrationTests.swift` (I3), `MountNfsIntegrationTests.swift` (I3a).
- **Exposes:** `func reduceMount(...)` (§3.5); `actor MountManager: MountManaging` with `init(remotes: any RemoteStoring, locator: any RcloneLocating, detector: any FuseRuntimeDetecting, builder: any MountCommandBuilding, runner: any ProcessRunning, rc: any RcClientMaking, ports: any PortAllocating, settings: any SettingsStoring, fs: any FileSystemProbing, clock: any Clock, paths: AppPaths, helperExecutable: URL, policy: RestartPolicy = .init())`; `struct MountPointGuard` with `func check(_ url: URL) async -> Result<Void, Prerequisite>` and `func clearStale(_ url: URL) async -> Bool`; `struct ExitClassifier` with `init(fs: any FileSystemProbing)` and `func report(code: Int32, logFile: URL, fromOffset: Int64, stderr: [String], mountStillPresent: Bool, lastKnownPending: Int) -> ExitReport`.
- **Tests:**
  - Every transition row and every exit-table row (§3.5), table-driven.
  - Every `MountPhase` has an exit, and no phase except `failed`/`unmounted`/`blocked` waits without a timer or a process exit. This is a generated test over all phases × events.
  - The `stopping` escalation: SIGTERM, then after 5 s SIGKILL + forceUnmount, always ending in an exit.
  - `unmountStuck` refuses `mountRequested`.
  - The drain: re-applied expiry, `queueDrained` only when queue and both counters are 0.
  - Backoff timing with FakeClock.
  - The max-attempts window.
  - Port-collision relaunch, not counted.
  - The startup watch needs both volume and rc. It is 60 s on c1/c1n/c2 and 20 s on a.
  - **Settle (07 D1):** after any exit or stale-mount clear, `checkPrerequisites` reports no earlier than 5 s later, counted from the exit and not from SIGTERM. Covers retry, *Retry now*, `.reconnect` and `.settingsChanged`.
  - **`fuseInitRace`:** backoff with a fixed 5 s delay; the first 3 per window are left out of `history`, and the 4th onward count until `failed(.fuseInitRace)`. The `fuse-missing` fixture still lands in `blocked(.noFuseRuntime)`.
  - **I6 (R2, R3; §8.2):** on route a with a named `local` remote, folders (nested too) appear in the backing folder at once. Copied files, including one inside a new folder, are byte-for-byte identical there after the write-back delay.
  - **`volumeVanished` debounce (07 D2):** one missed `mountEntry` does nothing; 2 misses ≥ 10 s apart with rc alive → `stopping(.backoff(.volumeVanished))`. A health poll still in flight skips the next tick (08 D5).
  - `ExitClassifier`: each fixture → its `ExitCause`; `logSummary` is redacted, ≤ 2 KB, and taken only from lines after the offset.
  - Orphan adoption from run records.
  - The guard: non-empty, file, stale mount.
- **Musts:** M1, M7 (eject); F5, F6, F7, F10, F11, F14 (exit side), F15, F17.

**S5 — Remotes and credentials (B)**
- **Files:** src `Remotes/{RemoteStore,RemoteIndex,RcloneConfigCommands,AuthOutputParser,RemoteIDSlugger}.swift`, `Credentials/{KeychainSecretStore,ConfigPasswordProvider,PasswordHelper}.swift`; test `{RemoteStoreTests,RemoteIndexTests,AuthOutputParserTests,RemoteIDSluggerTests,ConfigPasswordProviderTests,PasswordHelperTests,SecretLeakTests}.swift`, `Fixtures/config-create/{drive-auth-url,port-busy,success}.txt` (`success.txt` = the remote section rclone prints on stdout, with fake `client_secret` and `token`); itest `RemoteStoreLocalIntegrationTests.swift` (I2), `KeychainIntegrationTests.swift` (I5).
- **Exposes:**
  ```swift
  public protocol SecretStoring: Sendable {
      func read(service: String, account: String) throws -> Data?
      func write(_ data: Data, service: String, account: String) throws   // add-or-update
      func delete(service: String, account: String) throws
  }
  public struct KeychainSecretStore: SecretStoring { public init() }          // login keychain, generic password
  public struct ConfigPasswordProvider: Sendable {
      public init(store: any SecretStoring, service: String = "com.example.flashdrive.rclone-config", account: String = "default")
      public func passwordCreatingIfNeeded() throws -> String
      public func password() throws -> String?
      public func reset() throws
  }
  public enum PasswordHelper { public static func run(arguments: [String], store: any SecretStoring,
                                                       stdout: (String) -> Void) -> Int32 }   // 0 ok, 1 unavailable
  public actor RemoteStore: RemoteStoring {
      public init(runner: any ProcessRunning, locator: any RcloneLocating, paths: AppPaths,
                  fs: any FileSystemProbing, helperExecutable: URL, clock: any Clock, signInTimeout: Duration = .seconds(300))
  }
  ```
- **Tests:**
  - Drive and Dropbox argv.
  - The add order: `config encryption set` runs before `config create` on the same path. If `encryption set` fails, nothing else runs and the result is `.rcloneFailed`.
  - `reconnect` argv includes `--ask-password=false` and `--auto-confirm` (07 D15, 08 D1).
  - **Single flight (08 D2):** a second `add` or `reconnect` while one runs finishes with `.oauthPortBusy` and launches nothing. Cancelling the consuming task sends SIGTERM to the child, and for `add` deletes the half-written file. A flight started while a cancelled one is still stopping waits for it, then runs, and no second child is launched before the first has exited; a flight that never stops is waited for at most `cancelledFlightWait`, then `.oauthPortBusy`; a waiting flight that is cancelled launches nothing and leaves the slot free (Δ48; `SignInCancelTests`). The ticket guards of `Flight` have unit tests (`SignInSlotTests`).
  - Auth URL parsed into `.openBrowser`. `AuthOutputParser` drops every other stdout line, including the `success.txt` section.
  - Timeout → SIGTERM + half-written file deleted.
  - Port busy.
  - Slug uniqueness and immutability.
  - The helper prints the password and exits 0, or exits 1 when missing. Its stderr is a fixed message.
  - `spaceUsage` is never called for a mounted remote. Its doc comment states the rule; S9 owns the call sites, and S7 uses `about(fs:)` instead.
  - **SecretLeakTests:** every recorded `ProcessSpec.redactedDescription`, error, log line and `AuthProgress` value, checked against fixture secrets. That includes the `success.txt` stdout section.
- **Musts:** M4, M10; F4 (reconnect), F14.

**S6 — Presentation and the app shell (C)**
- **Files:** src `Presentation/{MenuPresenter,FirstRunChecklistBuilder,StatusText}.swift`; test `{MenuPresenterTests,FirstRunChecklistBuilderTests}.swift`; App `App/Sources/Views/{MenuContentView,RemoteRowView,ChecklistView,BannerView}.swift`, with `FlashDriveApp.swift` (taken over from S0) showing a fake-backed `MenuModel` until S9.
- **Exposes:**
  ```swift
  public struct MenuModel: Equatable, Sendable {
      public var icon: MenuIcon; public var banner: Banner?; public var rows: [RemoteRow]
      public var cacheLine: String?; public var showChecklist: Bool
  }
  public enum MenuIcon: String, Sendable { case idle, ready, busy, attention }
  public struct Banner: Equatable, Sendable { public var text: String; public var action: UIAction }
  public struct RemoteRow: Equatable, Identifiable, Sendable {
      public var id: RemoteID; public var title: String; public var subtitle: String; public var chip: String
      public var chipTone: Tone; public var actions: [UIAction]; public var uploads: [UploadRow]
  }
  public struct UploadRow: Equatable, Identifiable, Sendable {
      public var id: Int; public var name: String; public var progress: Double?; public var detail: String
  }
  public enum Tone: Sendable { case neutral, good, busy, warning, error }
  public enum UIAction: Equatable, Sendable {
      case mount(RemoteID), eject(RemoteID), forceEject(RemoteID), openInFinder(URL), refresh(RemoteID),
           signInAgain(RemoteID), retry(RemoteID), showLog(URL), uploadNow(RemoteID, Int), postpone(RemoteID, Int),
           clearCache(RemoteID), openChecklist, openURL(URL), openSystemSettingsExtensions, copyText(String),
           runQuarantineFix(URL), chooseRclone, addRemote(ProviderKind), probeAgain,
           ejectNow(RemoteID),                   // "Eject now" while draining → eject(wait: false)
           useBuiltInNFS,                        // consent sheet, then allowNFSFallback = true (route a)
           useFuseTNFS,                          // useFuseTNFSBackend = true (route c1n)
           remount(RemoteID)                     // F18: restart(id, reason: .reconnect) (07 D10)
  }
  public enum MenuPresenter {
      public static func model(statuses: [RemoteID: MountStatus], remotes: [RemoteRecord],
                               activity: [RemoteID: RemoteActivity], environment: EnvironmentSnapshot) -> MenuModel
  }
  public struct EnvironmentSnapshot: Equatable, Sendable {
      public var rclone: Result<RcloneInstall, RcloneProblem>?; public var fuse: FuseRuntimeReport?; public var probe: ProbeResult?
      public var route: MountRoute?         // MountCommandBuilding.route(for:settings:); nil = no usable route
  }
  public struct FirstRunChecklist: Equatable, Sendable { public var steps: [ChecklistStep]; public var isComplete: Bool }
  public struct ChecklistStep: Equatable, Identifiable, Sendable {
      public enum ID: Int, Sendable { case rclone = 1, fuse, extensionOn, addRemote, mounted }
      public enum State: Sendable { case done, todo, blocked }
      public var id: ID; public var title: String; public var state: State; public var detail: String; public var actions: [UIAction]
  }
  public enum FirstRunChecklistBuilder {
      public static func build(env: EnvironmentSnapshot, remotes: [RemoteRecord], statuses: [RemoteID: MountStatus]) -> FirstRunChecklist
  }
  ```
- **Tests:**
  - Each `MountPhase` and health → chip, tone and actions. This includes `draining` ("Ejecting (3 left)" + *Eject now*), `unmountStuck` ("Files still open" + *Force eject*), `stopping` ("Stopping…"), and the *experimental* chip on route a.
  - `mounted` rows offer `.remount(id)`. `.rateLimited` with `lastError == .dailyUploadLimit` → "Daily upload limit" (07 D10, D11). `failed(.fuseInitRace)` has its own text.
  - `StatusText` usage line (08 D6): a Drive fixture with `other > 0` shows `used + other`; Dropbox shows `used`; units are binary.
  - Checklist: "Use without installing anything (experimental)" appears only when no runtime is detected; "Use FUSE-T's NFS mode instead" appears only when FUSE-T is present and the probe failed. Steps 2/3 show *Skipped* / *Not needed* with the route's detail when `route` is `.nfsmount` / `.fuseTNFS`.
  - The icon aggregation rules (§6.1).
  - Each checklist step in each state.
  - Banner precedence (rclone > runtime > extension).
  - A no-secrets-in-strings test.
  - App: `scripts/build.sh` green, plus a manual look via previews.
- **Musts:** M8 (UI), M9 (guide).

### Wave 3

**S7 — Activity and error classification (A)**
- **Files:** src `Telemetry/{ActivityMonitor,JSONLogTailer,ErrorClassifier}.swift`; test `{ActivityMonitorTests,JSONLogTailerTests,ErrorClassifierTests}.swift`, `Fixtures/logs/{auth-expired,rate-limited,daily-upload-limit,quota,network,password-failed,unmount-detected,benign}.jsonl`.
- **Exposes:**
  ```swift
  public struct RemoteActivity: Equatable, Sendable {
      public var queue: [QueueItem]; public var transferring: [CoreStats.Transfer]
      public var uploadsInProgress: Int; public var uploadsQueued: Int
      public var cacheBytesUsed: Int64?; public var cacheOutOfSpace: Bool; public var erroredFiles: Int
      public var lastError: ClassifiedError?; public var space: SpaceUsage?
  }
  public enum ClassifiedError: Equatable, Sendable { case authExpired, rateLimited, quotaExceeded, network,
                                                       fuseMissing, portInUse, mountPointMissing, unknownRemote,
                                                       configPasswordUnavailable, unmountDetected, dailyUploadLimit, other(String) }
  public enum ErrorClassifier {
      public static func classify(logMessage: String) -> ClassifiedError?
      public static func classify(lastError: String) -> ClassifiedError?
  }
  public struct RcloneLogLine: Equatable, Sendable { public var level: String; public var message: String; public var time: Date? }
  public struct JSONLogTailer: Sendable { public init(file: URL, fs: any FileSystemProbing); public func lines() -> AsyncStream<RcloneLogLine> }
  public protocol ActivityMonitoring: Sendable {
      func updates() -> AsyncStream<[RemoteID: RemoteActivity]>
      func uploadNow(_ id: RemoteID, item: Int) async throws          // expiry −1e9 [R3]
      func postpone(_ id: RemoteID, item: Int) async throws           // expiry +1e9 [R3]
      func refresh(_ id: RemoteID, recursive: Bool) async throws
  }
  public actor ActivityMonitor: ActivityMonitoring {
      public init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing, clock: any Clock,
                  interval: Duration = .seconds(1), idleInterval: Duration = .seconds(5))
  }
  ```
  The monitor polls only `mounted` remotes: every 1 s while anything is queued, otherwise every 5 s. It calls `mounts.report(id, health:)` when the classification changes.
  - `core/stats.lastError` is sticky, so it is classified only when `errors` grew since the last poll.
  - `space` comes from `rc.about(fs: "<id>:")` on the mount's own rc, every 5 min, never from the CLI `rclone about` (§3.3).
- **Tests:** classifier fixtures, including benign lines that must not trigger; `uploadLimitExceeded`/`dailyLimitExceeded` → `.dailyUploadLimit`, reported as health `.rateLimited`, never as `rateLimited` or `quotaExceeded` (07 D11); a `mount stopped before calling Init` line without `cannot find FUSE` is not `fuseMissing`; a poll still in flight skips the next tick (08 D5); a sticky `lastError` with unchanged `errors` reports nothing new; `space` uses `about(fs:)`; poll cadence with FakeClock; health reporting is de-duplicated; tailer handles rotation and truncation.
- **Musts:** M5 (visibility), M8 (progress and errors); F4, F12, F13.

**S8 — Lifecycle: quit, clear cache, system events (B)**
- **Files:** src `Lifecycle/{QuitCoordinator,CacheJanitor}.swift`; test `{QuitCoordinatorTests,CacheJanitorTests}.swift`; App `App/Sources/System/SystemEventObserver.swift`, `App/Sources/AppDelegate.swift`.
- **Exposes:**
  ```swift
  public enum SystemEvent: Equatable, Sendable { case willSleep, didWake, networkLost, networkRestored }
  public enum QuitDecision: Equatable, Sendable { case quitNow, confirm(pendingFiles: Int, pendingBytes: Int64) }
  public protocol QuitCoordinating: Sendable {
      func evaluate() async -> QuitDecision
      func uploadThenQuit(timeout: Duration) -> AsyncStream<Int>     // remaining count; finishes at 0 or timeout
      func finalize() async                                           // unmountAll(.quit)
  }
  public actor QuitCoordinator: QuitCoordinating { public init(mounts: any MountManaging, clock: any Clock) }
  public enum CacheJanitorError: Error, Equatable { case pendingUploads(Int), notMountedYet, unexpectedCachePath(String) }
  public protocol CacheJanitoring: Sendable {
      func usage(_ id: RemoteID) async -> Int64
      func clear(_ id: RemoteID) async throws                         // read diskCache.path/pathMeta → eject(wait, .clearCache) → delete those → mount
  }
  public actor CacheJanitor: CacheJanitoring { public init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing) }
  ```
  App side: `final class SystemEventObserver` publishes `AsyncStream<SystemEvent>` from `NSWorkspace.willSleepNotification` / `didWakeNotification` and `NWPathMonitor`. `AppDelegate.applicationShouldTerminate` returns `.terminateLater` and calls `QuitCoordinator`.
- **Tests:**
  - quitNow when nothing is pending; confirm with the right totals across several mounts.
  - uploadThenQuit sets the expiry for every item and finishes at 0, or on timeout.
  - The janitor refuses with pending uploads. It deletes exactly `diskCache.path` and `pathMeta` as reported by FakeRcClient, and never touches another remote's. It throws `.unexpectedCachePath` when either path is outside `paths.cacheDir`.
  - I3a/I3 extension (named `local` remote): the reported paths exist under `paths.cacheDir` and are gone after `clear`.
  - `usage` uses `diskCache.bytesUsed` while mounted, and otherwise `directorySize` (allocated bytes) of the reported paths (08 D6).
- **Musts:** M3 (clear), M7 (quit); F6, F8, F9, F16.

**S9 — Composition and flows (C)**
- **Files:** src `Presentation/AddRemoteFlow.swift`; test `AddRemoteFlowTests.swift`; App `App/Sources/AppEnvironment.swift`, `App/Sources/Views/{AddRemoteView,SettingsView,QuitSheet,ActivityView,NFSConsentSheet}.swift`; edits `FlashDriveApp.swift` and `Entry.swift`, which C now owns, to wire the real `PasswordHelper`.
- **Exposes:**
  ```swift
  public struct AddRemoteForm: Equatable, Sendable {
      public var provider: ProviderKind; public var displayName: String
      public var clientID: String; public var clientSecret: String
  }
  public enum AddRemoteFlowState: Equatable, Sendable {
      case editing(issues: [String]), signingIn(AuthProgress, browserURL: URL? = nil), done(RemoteRecord), failed(String)   // browserURL: Δ47
  }
  public enum AddRemoteFlow {
      public static func validate(_ form: AddRemoteForm) -> [String]           // Drive id suffix, non-empty, name length
      public static func newRemote(from form: AddRemoteForm) -> NewRemote?
      public static func reduce(_ s: AddRemoteFlowState, progress: AuthProgress) -> AddRemoteFlowState
      public static func message(for error: RemoteStoreError) -> String
      public static func canCancel(_ s: AddRemoteFlowState) -> Bool              // false while saving
  }
  @MainActor public final class SignInRun {                                     // one window's sign-in; only the current run applies
      public func start(_ open: () -> AsyncThrowingStream<AuthProgress, any Error>, apply: …) -> Task<Void, Never>
      public func cancel(in state: AddRemoteFlowState) -> Bool                    // not while saving
  }
  ```
  App side: `@MainActor final class AppEnvironment: ObservableObject` builds the real objects from S1–S8. It subscribes to `MountManager.updates`, `ActivityMonitor.updates()` and `SettingsStore.changes`, recomputes `MenuModel` and `FirstRunChecklist`, and executes each `UIAction`.
  - `useBuiltInNFS` presents `NFSConsentSheet`, and only on confirm saves `allowNFSFallback = true`. `useFuseTNFS` saves `useFuseTNFSBackend = true`. Both are followed by `mounts.recheckBlocked()`, as is any checklist re-check whose `EnvironmentSnapshot` changed.
  - `ejectNow` → `eject(id, waitForUploads: false, reason: .user)`.
  - `remount` → `restart(id, reason: .reconnect)` (F18; 07 D10).
  - It calls `RemoteStore.spaceUsage` only for unmounted remotes.
  - Every window or sheet opens after `NSApp.activate()`. *Sign in again* uses the sign-in progress sheet with *Cancel*, which cancels the stream's task (§6.3; 08 D2, D3).
  - `Entry.swift`: helper mode first, then the single-instance check (F19; 08 D4), then the optional hidden Edit menu (08 D3).
- **Tests:** form validation; flow transitions; error messages, including `message(for: .oauthPortBusy)` = "Another sign-in is still open" and `message(for: .browserTimedOut)` = "Sign-in timed out" (08 D2); *Open the browser again* for the whole wait (`OpenBrowserAgainTests`, Δ47); *Cancel*, saving and a restarted sign-in (`SignInCancelTests`, Δ48). App: `scripts/build.sh` green; then human checks M-1, M-6, M-9, M-12, M-15, M-17 and M-26.
- **Musts:** M4 (UI), M6 (Refresh), M7 (eject and quit UI), M8.

### S10 — Acceptance (the human, with any worker)
Run §8.2 I1–I6 and §8.3 M-1 … M-22. Record the results in `docs/design/02-acceptance.md`. Fix UNVERIFIED items by updating fixtures and this doc.

### 9.1 Coverage check: Must → slices

| Must | Slices | Status |
|---|---|---|
| M1 | S3, S4, S10 (M-1, M-2) | v0.1 |
| M2 | S3, S10 (M-4) | v0.1 |
| M3 | S3 (bounds), S8 (clear), S10 (M-5) | v0.1 |
| M4 | S5, S9, S10 (M-1, M-9) | v0.1, partial (PKCE UNVERIFIED; §1.1) |
| M5 | S3, S7, S10 (M-6) | v0.1, partial (no mid-file resume after restart; rclone limit) |
| M6 | S3, S2, S9, S10 (M-12) | v0.1, partial (no instant Finder refresh; FUSE-T FSKit has no notifications) |
| M7 | S4, S8, S9, S10 (M-6) | v0.1 |
| M8 | S6, S7, S9 | v0.1 ("cancel" delivered as Postpone; true cancel deferred, no rclone API) |
| M9 | S1, S6, S10 (M-3) | v0.1 |
| M10 | S5, S10 (M-8) | v0.1, partial (encrypted config with a Keychain-only key; per-token items deferred, §5.4) |

Owner requirements (`docs/REQUIREMENTS.md`, mapped in §1.1):

| Req | Slices | Tests |
|---|---|---|
| R1 (drive in Finder) | S3 (mount flags, `--volname`), S4 (mount lifecycle), S9 (Mount action), S10 | M-1, M-2 |
| R2 (new folder → Google Drive at once) | S3 (flags), S4 (mount; owns I6), S10 | I6, M-18 |
| R3 (dragged file → uploaded) | S3 (write-back flags), S4 (mount; owns I6), S7 (upload progress in the menu), S6/S9 (menu rows), S10 | I6, M-6, M-19 |

### 9.2 File ownership summary

| Wave | Worker A | Worker B | Worker C |
|---|---|---|---|
| 0 | S0 (all files above) | — | — |
| 1 | `Environment/*` | `RC/*`, `Fakes/FakeRcServer.swift` | `Settings/*`, `Mount/MountCommandBuilder.swift`, `Support/PasswordCommandQuoting.swift` |
| 2 | `Mount/*` except the builder | `Remotes/*`, `Credentials/*` | `Presentation/{MenuPresenter,FirstRunChecklistBuilder,StatusText}.swift`, `App/Sources/Views/{MenuContentView,RemoteRowView,ChecklistView,BannerView}.swift`, `FlashDriveApp.swift` |
| 3 | `Telemetry/*` | `Lifecycle/*`, `App/Sources/System/*`, `App/Sources/AppDelegate.swift` | `Presentation/AddRemoteFlow.swift`, `App/Sources/AppEnvironment.swift`, remaining `App/Sources/Views/*`, `Entry.swift` |

Each slice's tests live in files named after its own types, so no two workers ever edit the same test file. `Fixtures/` subfolders are per slice.

---

## 10. What the human must do by hand, in order

Agents will not create accounts or install software (task rule; CLEAN-ROOM rule 4). Each step lists what to give back to the build.

1. **H1 — Install the official rclone.**
   - Download the macOS arm64 zip from https://rclone.org/downloads/ [R12]. Do not use Homebrew's rclone: it has no `mount` [R10].
   - Unzip it and move `rclone` to `/usr/local/bin/` (or `~/bin/`).
   - Run `xattr -d com.apple.quarantine /usr/local/bin/rclone` [R12].
   - Run `rclone version`, and paste the output into `FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/rclone-version/official.txt` (confirms the go/tags rule).
2. **H2 — Install FUSE-T and turn on its extension.**
   - Install the pkg from the FUSE-T site, or `brew install macos-fuse-t/homebrew-cask/fuse-t` (05 §2(c)). FUSE-T is free for personal, non-commercial use (05 [S23]).
   - Open `fuse-t.app` once for its instructions.
   - Then go to **System Settings → General → Login Items & Extensions → File System Extensions** and switch FUSE-T on. If the toggle is greyed out, switch the pane to **By Category** (05 §2(c) [S6], 00 §4).
   - Allow any "Network Volumes" or file-access prompts (05 §2(c) [S22]).
   - If the extension cannot be switched on, FlashDrive can use FUSE-T's NFS mode instead. It offers this at checklist step 3, and it is the same fallback as SETUP §2.5.
   - If you install nothing, the checklist offers "Use without installing anything (experimental)" (§6.4).
3. **H3 — Create your Google OAuth client**, following 04 §7.1 (Personal mode, **Desktop app**, enable the Google Drive API).
   - Keep the Client ID and Client secret ready; you will type them into FlashDrive's Add storage form, and they are never committed to git.
   - No redirect URI needs registering for a Desktop client.
   - If you have to use External/Testing instead: add yourself as a test user, add the `…/auth/drive` scope, and expect to sign in again every 7 days (04 §7.1 step 9; [R5]). To stop the weekly sign-in, publish the app to In production (SETUP Part 3; 07 D12).
4. **H4 — (Optional) Create your Dropbox app**, following 04 §7.2, **with two changes for the rclone route** [R6]:
   - Register the redirect URI **`http://localhost:53682/`**.
   - Copy the **App key and App secret**, since rclone uses both.
5. **H5 — Build and launch.**
   - Run `scripts/bootstrap.sh && scripts/build.sh`.
   - Copy `FlashDrive.app` to `~/Applications` and open it. A locally built ad-hoc app is not quarantined, so it opens without Gatekeeper prompts (00 Verdict).
6. **H6 — First-run checklist.**
   - **First, if you ran the SETUP.md smoke test (SETUP Part 6), delete that test remote before you sign in here.** FlashDrive does not use it: it creates its own encrypted remote, and you sign in again inside the app.
     - The test remote's refresh token sits unencrypted in `~/.config/rclone/rclone.conf`.
     - Its cache is in `~/Library/Caches/rclone`.
     - Run `rclone config disconnect <name>:` (SETUP Step 8.2, step 1 only), then `rclone config delete <name>` and the cache removal from SETUP Step 8.3.
     - Skip the rest of Part 8: you still need rclone, FUSE-T and your OAuth client.
     - **Do not revoke access in your Google or Dropbox account after FlashDrive has signed in.** FlashDrive uses the same OAuth client, so it would be signed out too.
   - Steps 1–3 should already be green, or shown as skipped for the route you chose. Then: *Add storage → Google Drive*, paste the H3 values, *Sign in*, finish consent in the browser, *Mount*.
7. **H7 — Keychain.** If macOS asks whether FlashDrive may use "com.example.flashdrive.rclone-config", click **Always Allow**. Expect this again after each rebuild (§5.3; M-8).
8. **H8 — Run the manual checks** M-1 … M-22 (§8.3), following and recording them in `docs/design/02-acceptance.md`.
9. **H9 — (Optional) Fallback check.** Install macFUSE 5.5 (a full release, macOS 12+; 05 §2(c)), enable its file system extension the same way, set *Settings → Runtime → macFUSE*, and repeat M-10.

---

## 11. Open risks (UNVERIFIED items, and the check that settles each)

| Risk | Settled by |
|---|---|
| The ad-hoc app's rclone child mounts through FUSE-T FSKit on macOS 27 (05 open question 1) | I4, M-1 |
| rclone v1.76.0 honours `CGOFUSE_LIBFUSE_PATH` (field-evidenced by a working app, 07 D16) | I3 (`f_fstypename` per route), as confirmation |
| The FUSE-T start race: its exact log line, and whether it is per mount point or global (07 D1) | I3, M-16 (capture the line; replace the synthesised `fuse-init-race` fixture) |
| A Finder eject on FSKit makes rclone exit by itself (gates the `volumeVanished` row, 07 D2) | M-16 |
| ~~`--exclude ._*` / `.DS_Store` block uploads, not just listings (07 D3)~~ on route a | **Resolved, false (measured):** on route a they only hide the sidecars; I3a's sidecar test showed both files in the backend after write-back (§4.6, F20; build: S4-contracts.md). Since fix/sidecars FlashDrive holds them back and never uploads them, on every route, and I3a's sidecar tests pass. The FUSE-T routes are the open risk below |
| FUSE-T caches negative lookups that `vfs/refresh` cannot clear (07 D10) | M-12 (second part) |
| SwiftUI's Edit commands work in an LSUIElement app (08 D3) | M-15 |
| Drive `about` carries `other` (08 D6). Still open: the S0.2 fixture `Fixtures/rc/operations-about-drive.json` is built by hand (build: S0.2-contracts.md) | M-1 (check the panel figure against Google's storage page), M-11 (capture a real `operations/about`) |
| ~~rc credentials are accepted via `RCLONE_RC_USER`/`RCLONE_RC_PASS`~~ | **Resolved:** verified (06 §6 item 10) |
| ~~`config encryption set` works on a new file through `--password-command`~~ | **Resolved:** verified in review round 1 (0600, encrypted, `config create` keeps it encrypted); I2 guards it and passes on main. Caveat found in S5: it exits 0 even when the helper fails, so success is judged by both streams and the marker line (§3.3; build: S5-contracts.md) |
| ~~`serve webdav` exposes vfs/* rc commands~~ | **Resolved:** verified in review round 1; I1 guards it and passes 25/25 on main (build: I1-exit-code-finding.md) |
| ~~The exit code of `serve webdav` after SIGTERM~~ (review round 1 recorded 0) | **Resolved, corrected:** measured over 25 runs, it is 0 or 143 at random (15 × 0, 10 × 143), a race in rclone's signal path. Both mean a clean stop after our own SIGTERM (§3.4; build: I1-exit-code-finding.md) |
| ~~A named `local` remote's bare `<id>:` is the folder the user chose~~ | **Resolved, false:** it is rclone's working directory. Fixed by `RemoteRecord.rootPath` and the source `<id>:<rootPath>`; I2 proves both with `rclone lsf` (§3.3; build: S5-contracts.md) |
| ~~The encrypted config file starts with `RCLONE_ENCRYPT_V0:`~~ | **Resolved, false:** a comment line and a blank line come first; the check skips them (§3.3; build: S5-contracts.md) |
| ~~How `vfs/refresh` reports a directory it could not refresh~~ | **Resolved:** HTTP 200 with `{"result":{"<dir>":"<error>"}}`, seen live in I1; `RcClient` throws `.http(200, …)` (§3.4; build: S2-contracts.md) |
| ~~A 401 is sent once~~ | **Resolved:** CFNetwork re-sent the request on a 401 with `Www-Authenticate`; `RcClient` cancels the Basic challenge, and a test pins exactly one request (§3.4; build: S2-contracts.md) |
| Another local user account can mount route a's NFS export (same-user access verified) | design treats it as true (§4.6); not tested |
| FUSE-T's NFS backend (c1n) works for rclone, and what TCC asks | I4 (c1n case), M-3b |
| Two rclone processes on one `<id>.conf` racing on a token refresh | avoided by design: no CLI `about` while mounted (§3.3) |
| `-o location=` names the volume on the FSKit backend | M-2 |
| ~~**New (owner's trial):** on route a, Finder's sidebar listed the drive as "localhost" (the NFS server host of `localhost:/`; `--volname` is ignored), and a drop onto that listing was refused with an administrator prompt, while a file dragged into the drive's folder uploaded~~ | **Resolved (findername):** route a mounts with `-o nobrowse`, so it has no sidebar or Desktop entry, and the consent window and Part 1 of 02-acceptance say to open it with *Open in Finder*. I3a asserts the flag, `volumeIsBrowsable == false`, and that folders and files still work; the stale-mount clean-up still clears it (docs/research/10-finder-presentation.md). A named sidebar entry stays FUSE-T only and unverified (M-2) |
| ~~**New (owner's trial):** the menu bar item (SwiftUI `MenuBarExtra`, `.window` style) can't be used inside Bartender 7 on macOS 27.0, and works with Bartender quit. Public reports give three possible causes (research 11 §2.6): macOS 27 withdraws items of apps outside `/Applications` while a manager hides items; on 27.0–27.2 the window style opens only from a real mouse click; `MenuBarExtra` sets no accessibility identifier. Running from `/Applications` did not fix it: with Bartender 7.0.1 the item was a blank placeholder in the Bartender Bar, and a click showed its icon for a moment, then nothing opened~~ | **Resolved (statusitem); confirmed by the owner inside Bartender 7 on 2026-11-28:** an AppKit status item with a constant identity and our own panel, opened by target and action and by the macOS 27 expanded interface session, placed under the pointer when the item's frame is unusable or the pointer is not on it (§6.1). Since the review fixes the session delegate is off by default (a plain target-and-action item; the `StatusItemUsesSession` defaults key turns it on). Core tests pass. While Xcode was missing, the review fixes were built and self-tested with the Command Line Tools only (`scripts/build-clt.sh`, Swift 6.2, SDK 26.0: no errors or warnings, every `--self-test-shell` check passed, all 80 snapshots byte-identical to the last Xcode build); the build with the full Xcode is still to be repeated. The owner's run of that Command Line Tools build from `/Applications` worked inside Bartender, and the app's log shows every click opening the panel by plain target and action, with the session delegate not installed (§6.1). Still open: the session mode under a manager, any other menu bar manager, and a build with the full Xcode |
| ~~The exact go/tags of the official build~~ | **Resolved:** `go/tags: cmount` (06 §1) |
| Exact rclone backend error strings (auth, rate limit, quota, daily cap, network) and the FUSE-T "extension disabled" message. The S7 fixtures for these classes were not observed live, and the `extensionDisabled` markers are placeholders (§3.2, §8.3; build: S1-contracts.md, S7-contracts.md) | M-3, M-11, I4 with the extension off |
| Write-back uploading a half-written file under FUSE (seen under nfsmount, 06 §6 item 7) | M-6 |
| A browser-quarantined rclone spawned from a GUI app (06 §7) | H1 variant: the checklist's quarantine path |
| A Keychain re-prompt after every rebuild | M-8 |
| `rclone config reconnect` argv (the command and `--auto-confirm` exist in v1.76.0, verified; the OAuth flow and its questions are not) | M-9 |
| `~/Library/Caches` purge risk (why the cache sits in App Support) | design choice; no test needed |
| The Settings deep-link URL scheme. S6 built the action but nobody has opened the link yet | M-3 (open it from the checklist) |
| **New:** after our SIGTERM, `mount` and `nfsmount` may also exit 0 or 143 at random. 06 only saw 143, but the race is in rclone's shared signal path (build: I1-exit-code-finding.md) | S4 treats both as clean (§3.5); I3a, I6 and M-16 record the code |
| **New:** Google's 750 GB daily cap may arrive worded as a rate limit (`userRateLimitExceeded`), so the chip would say "Rate-limited" instead of "Daily upload limit". Health is the same (build: S7-contracts.md) | M-11 |
| **New:** the *Manage storage* URLs for Drive and Dropbox are not cited in 04 or 05 (build: S6-contracts.md) | M-20 |
| **New:** `core/stats` with `lastError` and `transferring` was never observed live; `Fixtures/rc/core-stats-transferring.json` is hand-built (build: S2-contracts.md) | M-6, M-11 (capture one during an upload) |
| **New:** `PasswordCommandQuoting` has not been run against rclone with a helper path containing a space (build: S3-contracts.md) | I3a or M-1 from an app bundle in a folder whose name contains a space |
| **New:** `KeychainSecretStore` has only been tested against fakes (build: S5-contracts.md) | I5, M-8 |
| ~~**New:** whether `LocalFileSystem.directorySize` sums **allocated** sizes, as Δ22 requires~~ | **Resolved by reading, not by a sparse-file test:** it uses `totalFileAllocatedSizeKey`, falling back to `fileAllocatedSizeKey` (build: S8-contracts.md). The R4b cache figure relies on it; I7 measures the same key on a real mount |
| **New:** the live menu panel and checklist have not been looked at; only the snapshot PNGs have (build: S6-contracts.md). Since S9 the app shows real state | M-21 |
| **New:** the FUSE-T pluginkit bundle ID; the FUSE-T fixtures are hand-made (build: S1-contracts.md) | M-3, I4 |
| **New:** on the FUSE-T routes (c1 and c1n), whether Finder's `.DS_Store` and `._*` files reach the storage despite the two excludes and the hold, which runs on every route (§4.6, F20; build: S4-contracts.md). On route a, what Finder shows when the mount refuses a copied file's tags, and whether it keeps a folder's view settings after an eject discards its `.DS_Store`. If they do upload on FUSE-T, whether FUSE-T's `-o noappledouble` stops them | M-22 on c1, then c1n; I3 could carry the I3a sidecar case once FUSE-T is installed |
| ~~Two launches at the same moment (a login item and a double-click) both pass the single-instance check, so two apps adopt and mount the same remotes (F15, F19)~~ | **Resolved (review1 follow-up):** the bundle-ID check is replaced by a per-user `flock` taken before any rclone work (§7 F19). Unit tests: of 16 simultaneous attempts exactly one wins, and another process sees the lock; three Debug copies started at once left one running (build: review1-followup-notes.md) |
| ~~The first-run checklist never opens when the first state arrives before a scene has handed over `openWindow`~~ | **Resolved in code (review1 follow-up):** `WindowOpenScheduler` keeps owed windows and opens them when the opener arrives (§6.4). Never seen in the running app: Part 1 of 02-acceptance (Step 1.4) and M-21 |
| ~~Cancelling an `rclone about` (before a mount, or at quit) leaves its child running, so two rclones touch one config (§3.3)~~ | **Resolved (review1 follow-up):** the mount path cancels and awaits the usage query first; a test with a real child proves the runner kills it on cancel |
| ~~A drained eject can end in `unmounted(lastKnownPending: n > 0)`, so the janitor refuses a remote that has nothing left to upload~~ | **Resolved:** `MountSupervisor.drained(token:)` sets the count to 0 when the drain proved an empty queue; `DrainedEjectTests` pins the opposite cases that must keep it (no wait, *Eject now*, forced, died mid-drain) (build: drainfix-notes.md) |
| **New:** the R4 reclaim reads rclone's per-item metadata under `pathMeta` and trusts `"Dirty": false`; its layout was checked against v1.76.0's files only. Anything unreadable counts as pending, so a change fails safe (the cache is kept, never deleted early) (build: R4b-contracts.md) | the end-to-end test (S9b) on each rclone upgrade |
| ~~**New:** on route a in `writes` mode nothing read is kept, so every jump or replay on a real cloud drive is a new download~~ | **Resolved (research 12, measured on a delayed stand-in):** in `writes` mode every 32 KiB NFS read was a new download, two first-byte delays each, so the mode was withdrawn for `full` with a 30 s age. **Confirmed on real Google Drive by the owner (2026-11-29):** previews and playback of PDF and video files work (§3.6). **Still open:** Drive's real first-byte delay, how long a preview takes, a folder of videos in icon view against list view, and the disk used during a play and the cache figure falling back on Drive (R4 / M-4 on the built-in mode) |
| **New:** whether FUSE-T opens files read+write, which decides if the FUSE routes may stream too; until then they stay `full`, where a full play can exceed the size limit (09 A) | M-23, then M-4 |
| ~~F16's confirmation step ("Remove 4.2 GB of downloaded copies from this Mac?") is not built: *Clear cache…* runs as soon as it is chosen, ejecting and remounting the drive without asking~~ | **Resolved (clearconfirm):** *Clear cache…* now asks in a small window that names the drive, says it is ejected and mounted again and that open files are interrupted, and gives the on-disk size; *Cancel* is the default (§6.3, F16). `ClearCacheConfirmationTests` pins it: choosing clears nothing, confirming clears once, cancelling or closing clears nothing, pending uploads get the refusal without a question, and nothing happens after the quit has started. Seen only in the snapshot PNGs, not yet in the running app (M-5) |

---

## 12. Sources

rclone pages were fetched in this session (2026-11-27). Apple API names marked "(Apple docs)" are standard framework references and were not re-fetched.

- [R1] rclone mount: https://rclone.org/commands/rclone_mount/ (VFS cache modes, max-size, max-age, min-free-space, read-ahead, buffer-size, write-back, dir-cache-time, poll-interval, volname, noappledouble, allow-non-empty, `-o`, SIGINT/SIGTERM unmount, "uploaded next time rclone is run with the same flags", umount can fail when busy)
- [R2] rclone usage and global flags: https://rclone.org/docs/ (`--config`, `--password-command` with CSV quoting, `--ask-password`, `RCLONE_CONFIG_PASS`, config encryption with NaCl secretbox, `--cache-dir`, `--log-file*`, `--use-json-log`, env-var options, `RCLONE_CONFIG_<NAME>_*` remotes, `:backend:` on-the-fly remotes)
- [R3] rclone remote control: https://rclone.org/rc/ (`--rc-addr/user/pass`, `--rc-no-auth` semantics, core/pid, core/quit, core/stats, core/version, vfs/queue, vfs/queue-set-expiry, vfs/refresh, vfs/stats, mount/unmount, operations/about, operations/publiclink, config/create)
- [R4] rclone config create: https://rclone.org/commands/rclone_config_create/ (default answers, `--non-interactive` State/Option protocol, `config_is_local`, password fields auto-obscured)
- [R5] rclone Google Drive: https://rclone.org/drive/ (own client_id required, shared one retired during 2026, Desktop app steps, scope, `http://127.0.0.1:53682/` local webserver, `--drive-use-trash`)
- [R6] rclone Dropbox: https://rclone.org/dropbox/ (own app: redirect `http://localhost:53682/`, App key = client_id, App secret = client_secret, local webserver)
- [R7] rclone local filesystem: https://rclone.org/local/
- [R8] rclone remote setup / authorize: https://rclone.org/remote_setup/
- [R9] cgofuse library lookup: https://github.com/winfsp/cgofuse/blob/master/fuse/host_cgo.go (`CGOFUSE_LIBFUSE_PATH`, then `/usr/local/lib/libfuse.2.dylib`, `libosxfuse.2.dylib`, `libfuse-t.dylib`)
- [R10] rclone Homebrew mount stub: https://github.com/rclone/rclone/blob/master/cmd/cmount/mount_brew.go (`brew && darwin` build tag; mount returns "not supported on MacOS when rclone is installed via Homebrew")
- [R11] Apple TN3137, On Mac keychain APIs and implementations: https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains (data protection keychain access groups need entitlements authorised by a provisioning profile; file-based keychain uses ACLs)
- [R12] rclone downloads: https://rclone.org/downloads/ (official binaries; quarantine removal per 05 [S36])
- (Apple docs) `MenuBarExtra` (SwiftUI), `LSUIElement`, `NSApplicationDelegate.applicationShouldTerminate(_:)` / `.terminateLater`, `NSWorkspace.willSleepNotification` / `didWakeNotification`, `NWPathMonitor`, `Process`, `NWListener`, `URLResourceValues.isExcludedFromBackup`.
- Internal: 06-rclone-probe.md (§1–§7: verified binary tags, rc envelope, signals and pending writes, log signals, pitfalls), 05-mount-options.md (§0, §1, §2(a), §2(c), §4 and its [S#] list), 04-cloud-apis.md (§1.1, §1.7, §1.10, §2.4, §2.9, §6, §7), 03-fskit-platform.md (§11, §15), 00-environment.md (Verdict, §1–§5), 01-product.md §12, CLEAN-ROOM.md.

---

## 13. Interface delta (review round 1)

Source: `.team/flashdrive-fleet/reviews/01-architecture-review.md` (worker-3, 2026-11-27). The review checked findings 1–15 against the rclone v1.76.0 binary on this Mac (local backend, 127.0.0.1, no sudo). S0 was being built from the **pre-review** text, so (b) lists every change to `Interfaces/*.swift` relative to that text.

### 13(a) Findings and where they were resolved

| # | Finding (short) | Resolved in | Interface change? |
|---|---|---|---|
| 1 | No path for "exit 0 while mounted"; nfsmount's spurious `unmount detected` leaves a stale mount | §3.5 exit table (code 0 / `unmountDetected` × `mountStillPresent`), `clearStaleMount` effect, `MountError.spuriousUnmount`; §7 F10, F17; §8.2 I3a | **Yes**: Mount.swift (Δ5, Δ7, Δ8, Δ11) |
| 2 | Old process may still run when a new one launches; `unmountBusy` dead end; Force ignored | §3.5 `stopping(next:)` + `StopNext`, `unmountStuck`, `startStopWatch`/`stopWatchFired`, SIGKILL escalation, invariant; §7 F5 | **Yes**: Mount.swift (Δ5, Δ6, Δ7, Δ10, Δ11) |
| 3 | Startup failures classified from stderr, which is empty with `--log-file` | §3.5 `ExitClassifier` + `ExitReport.logSummary`; §3.2 `ProbeResult` from `probe.log`; §7 "Exit vs running"; S1, S4 tests/fixtures | **Yes**: Mount.swift (Δ8, Δ9, Δ10). S1 (Environment.swift) comments only |
| 4 | Drain, unmount timeout, restart and reasons had no trigger or no exit | §3.5: `draining(remaining:reason:)`, `ejectRequested(wait:reason:)`, `restartRequested`, `drainProgress`, `startDrainPolling`, `startUnmountWatch`/`unmountTimedOut`, `environmentChanged`, `recheckBlocked()`, reason routing, drain cap; eject from `starting`/`backingOff`/`blocked` | **Yes**: Mount.swift (Δ7, Δ10, Δ11, Δ12) |
| 5 | Deterministic failures retried five times | §3.5 exit table (`configPasswordUnavailable`/`fuseMissing` → blocked; `unknownRemote`/`usageError`/`authExpired` → failed; `mountPointMissing` → counted re-prepare; signal = crash); §7 classifier; S7 `ClassifiedError` | **Yes**: Mount.swift (Δ5, Δ8), Telemetry.swift (Δ15) |
| 6 | Port-collision relaunch impossible in a pure reducer | §3.5 exit table: `.portInUse` → `preparing` + `checkPrerequisites`, not counted; §7 F11 | **Yes**: Mount.swift (Δ5 removes `MountError.portInUse`; Δ8) |
| 7 | Plaintext fallback order; `config create` stdout and helper stderr leak paths | §3.3 add order and secret stdout; §4.4 `encryption set` first, `--ask-password=false` on reconnect; §5.2 verified failure path, no fallback; S5 tests; §8.2 I2 | No (behaviour; S5 tests and fixtures) |
| 8 | Route a security under-stated | §4.6 honest wording; §5.5; §6.3 consent text; §7 `unmount detected` class, F17 | **Yes**: Telemetry.swift (Δ15) |
| 9 | Cache path depends on remote type; tests used `alias`/`:local:` | §4.3 CacheJanitor reads `diskCache.path`/`pathMeta`; §7 F16; §8.2 named `local` remote; S8 | **Yes**: RC.swift (Δ13), Lifecycle.swift (Δ18, Δ19) |
| 10 | CLI `about` while mounted races on the token | §3.3 `spaceUsage` only while unmounted; §3.4 `about(fs:)` while mounted; S7 `space` from rc; S9 call sites | No (doc comments in Remotes.swift / RC.swift only) |
| 11 | Wrong caveat: "vfs/queue and vfs/stats need no rc auth" | §3.4 line removed, 401 verified; §5.5 replaced; S2/I1 tests | No |
| 12 | Wrong claim: secrets are obscured in the config | §4.4 replaced (`IsPassword=false, Sensitive=true`); §5.1 | No |
| 13 | MountProbe argv omitted `--config`/`--cache-dir` | §3.2 full argv; S1 tests | No (S1 behaviour and tests only) |
| 14 | RcClient details to pin | §3.4 pins (`{"pid":Int}`, `{"queue":[]}`, sticky optional `lastError`/`transferring`, int `speed`, `dir`/`dir2`, `"recursive":"true"`, 120 s); S2 fixtures; S7 sticky rule | **Yes**: RC.swift (Δ13). The rest are doc comments |
| 15 | SETUP mismatches: (a) smoke-test remote unused by the app; (b) FUSE-T NFS fallback missing | (a) §10 H6 + SETUP Part 6 intro and end of 6.5; (b) route c1n: header, §0, §3.5 route rule, §3.6, §4.2, §6.3, §6.4 step 3, §8.2 I4, §8.3 M-3b, S3 golden, SETUP §2.5 | **Yes** (b): Mount.swift (Δ1, Δ2), Settings.swift (Δ14), Presentation.swift (Δ16, Δ17) |
| — | Design answer: consented "Use without installing anything (experimental)" | §6.3 consent sheet, §6.4 step 2 + conditions, §7 F2, S6/S9 | **Yes**: Presentation.swift (Δ16, Δ17) |

### 13(b) Ordered changes to `Interfaces/*.swift`

Apply them top to bottom. "Before" is the pre-review §3 / §9 text, which is what S0 copies. "After" is the current §3 / §9 text. ⚠ marks a wave-1 slice.

**Wave-1 impact summary.**
- ⚠ **S1:** none. `Environment.swift` changes only in comments. S1's behaviour and tests change (finding 3: classify from `probe.log`; finding 13: exact argv).
- ⚠ **S2:** Δ13 (`DiskCache.pathMeta`), plus new fixtures and tests (§9 S2).
- ⚠ **S3:** Δ1 (`MountRoute.fuseTNFS`), Δ2 (`MountCommandBuilding.route`) and Δ14 (`useFuseTNFSBackend`), plus golden `c1n`.

**Interfaces/Mount.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 1 | `enum MountRoute` | `case fuseTFSKit, macFUSEFSKit, nfsmount` | `case fuseTFSKit, fuseTNFS, macFUSEFSKit, nfsmount`. Raw values stay the case names; append-only is safe for `Codable` | ⚠S3, S4, S6, S9 |
| 2 | `protocol MountCommandBuilding` | `plan(...)` only | add `func route(for report: FuseRuntimeReport, settings: FlashDriveSettings) -> MountRoute?` (rule in §3.5) | ⚠S3 (implements), S4, S9 |
| 3 | `enum Prerequisite` | `…, mountPointIsFile(URL), configPasswordUnavailable` | append `, staleMountNotCleared(URL)` | S4, S6 |
| 4 | `enum UnmountReason` | unchanged | unchanged | — |
| 5 | `enum MountError` | `case mountTimeout, rcUnreachable, portInUse, authExpired, staleMountNotCleared(URL), unmountBusy(URL), exited(code: Int32, summary: String)` | `case mountTimeout, rcUnreachable, volumeVanished, authExpired, spuriousUnmount, unknownRemote(summary: String), usageError(summary: String), exited(code: Int32, summary: String)`. **Removed:** `portInUse` (now `ExitCause`), `staleMountNotCleared` (now `Prerequisite`, Δ3), `unmountBusy` (now phase `unmountStuck`, Δ7) | S4, S6 |
| 6 | new `enum StopNext: Equatable, Sendable` | — | `case backoff(last: MountError), unmounted(UnmountReason), remount(UnmountReason), failed(MountError), blocked(Prerequisite)` | S4, S6 (via Δ7) |
| 7 | `enum MountPhase` | `draining(remaining: Int)`; no `unmountStuck`, no `stopping` | `draining(remaining: Int, reason: UnmountReason)`; add `unmountStuck(UnmountReason)` and `stopping(next: StopNext)`. Others unchanged | S4, S6, S8, S9 |
| 8 | new `enum ExitCause: Equatable, Sendable` | — | `case portInUse, configPasswordUnavailable, fuseMissing, mountPointMissing, unknownRemote, authExpired, usageError, unmountDetected, signalled(Int32), other` | S4 |
| 9 | new `struct ExitReport: Equatable, Sendable` | — | `var code: Int32; var cause: ExitCause; var logSummary: String; var mountStillPresent: Bool; var lastKnownPending: Int` (all `public`) | S4 |
| 10 | `enum MountEvent` | `mountRequested, prerequisitesOK(MountPlan), prerequisiteFailed(Prerequisite), launched(pid: Int32), volumeAppeared, startTimedOut, rcHealthy, rcUnhealthy, processExited(code: Int32, stderrSummary: String), healthReported(MountHealth), ejectRequested(wait: Bool), queueDrained, queueCount(Int), forceRequested, retryTimerFired, wake, networkLost, networkRestored, userRetry` | `mountRequested, environmentChanged, prerequisitesOK(MountPlan), prerequisiteFailed(Prerequisite), launched(pid: Int32), startupConfirmed, startTimedOut, processExited(ExitReport), rcUnhealthy, volumeVanished, healthReported(MountHealth), ejectRequested(wait: Bool, reason: UnmountReason), restartRequested(reason: UnmountReason, wait: Bool), drainProgress(remaining: Int), queueDrained, forceRequested, unmountTimedOut, stopWatchFired, retryTimerFired, wake, networkLost, networkRestored`. **Removed:** `volumeAppeared` (→ `startupConfirmed`), `rcHealthy` (folded into `startupConfirmed`), `queueCount` (→ `drainProgress`), `userRetry` (it had no producer; Retry = `mount()` → `mountRequested`) | S4 |
| 11 | `enum MountEffect` | `checkPrerequisites, launch(MountPlan), startStartupWatch(timeout:), startHealthPolling(every:), stopHealthPolling, flushQueueNow, signal(ProcessSignal), forceUnmount(URL), scheduleRetry(at:), cancelRetry, writeRunRecord, deleteRunRecord, refreshRoot` | `checkPrerequisites, launch(MountPlan), writeRunRecord, deleteRunRecord, startStartupWatch(timeout: Duration), startHealthPolling(every: Duration), stopHealthPolling, flushQueueNow, startDrainPolling(every: Duration), stopDrainPolling, signal(ProcessSignal), startStopWatch(timeout: Duration), startUnmountWatch(timeout: Duration), forceUnmount, clearStaleMount, scheduleRetry(at: Date), cancelRetry, refreshRoot`. **`forceUnmount` loses its `URL`**, because the pure reducer has no mount point; the supervisor supplies its own | S4 |
| 12 | `protocol MountManaging` | `func eject(_ id: RemoteID, waitForUploads: Bool) async` | `func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async`; add `func recheckBlocked() async`. Others unchanged (`forceEject` comment only) | S4 (implements), S8, S9; **S0 `FakeMountManager`** |
| — | `reduceMount`, `RestartPolicy`, `MountPlan`, `MountStatus`, `MountHealth` | unchanged | unchanged | — |

**Interfaces/RC.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 13 | `VfsStats.DiskCache` | `… outOfSpace: Bool; path: String; uploadsInProgress: Int; uploadsQueued: Int` | append `public var pathMeta: String` | ⚠**S2** (decode + fixture), S8; S0 `FakeRcClient` sample values |
| — | `CoreStats`, `RcClienting` | — | comments only (pins in §3.4); **no signature change**. `lastError` and `transferring` were already optional | S2 behaviour/tests |

**Interfaces/Settings.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 14 | `struct FlashDriveSettings` | `allowNFSFallback: Bool = false` then `useNoMtime` | insert `public var useFuseTNFSBackend: Bool = false` after `allowNFSFallback`. Decode a missing key as `false` (`decodeIfPresent`), so an existing `settings.json` is not treated as corrupt | ⚠**S3**, S6, S9 |

**Interfaces/Telemetry.swift** (declared under S7)

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 15 | `enum ClassifiedError` | `authExpired, rateLimited, quotaExceeded, network, fuseMissing, portInUse, mountPointMissing, unknownRemote, other(String)` | insert `configPasswordUnavailable, unmountDetected` before `other(String)` | S7, S6 (text) |

**Interfaces/Presentation.swift** (declared under S6)

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 16 | `enum UIAction` | `… runQuarantineFix(URL), chooseRclone, addRemote(ProviderKind), probeAgain` | append `, ejectNow(RemoteID), useBuiltInNFS, useFuseTNFS` | S6, S9 |
| 17 | `struct EnvironmentSnapshot` | `rclone; fuse; probe` | append `public var route: MountRoute?` | S6, S9 |

**Interfaces/Lifecycle.swift** (declared under S8)

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 18 | `enum CacheJanitorError` | `case pendingUploads(Int), notMountedYet` | append `, unexpectedCachePath(String)` | S8, S9 |
| 19 | `CacheJanitoring.clear` | comment `eject → delete vfs/<id>, vfsMeta/<id> → remount` | comment `read diskCache.path/pathMeta → eject(wait, .clearCache) → delete those → mount`; no signature change | S8 |

**No change:** `Types`, `Processes`, `FileSystem`, `Environment` (comments only), `Remotes` (the `spaceUsage` comment only), `Credentials`.

**Concrete (non-interface) additions,** for the slice owners. These are not frozen by S0:
- S4 gains `Mount/ExitClassifier.swift` (`struct ExitClassifier`) and `MountPointGuard.clearStale(_:)`.
- S3's `MountCommandBuilder` implements Δ2.
- S9 gains `Views/NFSConsentSheet.swift`, which falls under its existing "remaining `App/Sources/Views/*`" ownership. §9.2 is unchanged.

---

## 14. Interface delta (reference round)

Sources: two study notes of an MIT-licensed open-source project of the same kind, one on its engine side (deltas 07 D1–D22, lessons 07 L…) and one on its menu-bar app side (deltas 08 D1–D16). The ids are labels from those notes; the notes are not part of this repository. We adopt **mechanisms and lessons only**: no code, names or screens. The UI stays our own (CLEAN-ROOM.md). The later and rejected deltas are listed in §1.2. (b) is relative to the **After** state of §13(b), and its Δ numbers continue from there.

**Reconciliations.** Where sources disagreed, verified facts in 06 won over field evidence in 07/08, and field evidence won over our earlier unmeasured defaults.
- **Vanished volume (07 D2 vs §13).** §13 already has `MountEvent.volumeVanished`, `MountError.volumeVanished` and a `stopping(.backoff(.volumeVanished))` row. 07 D2's `MountError.volumeLost` would duplicate it, and its direct "SIGTERM, then backingOff" would skip §13's `stopping` wait-for-exit. So D2 adds only the 2-miss ≥ 10 s debounce, the every-poll check and the M-16 gate. No new case.
- **Startup watch (07 D1 vs §13's 20 s).** 06 §4.3 measured only nfsmount (79–102 ms), so route a keeps 20 s. The FUSE routes, which 06 could not time, take the field-evidenced 60 s. MountProbe goes to 60 s to match.
- **Settle vs `stopping` (07 D1).** The 5 s settle counts from the real exit (`processExited`, or a finished stale-mount clear), never from SIGTERM. A slow stop in `stopping`/`unmountStuck` therefore does not eat the settle. It is applied by the supervisor inside `checkPrerequisites`, so the reducer's tables and §13's invariant are unchanged.
- **`fuseInitRace` vs `fuseMissing`.** 06 §5 verified that the no-FUSE line begins with `mount stopped before calling Init`. So `fuseMissing` keys on `cannot find FUSE`, and the race needs both conditions. A distinct `MountError.fuseInitRace` lets the supervisor leave the first 3 out of `history` (07 D1 had used `.exited`).
- **Failure-row numbers.** F17 was taken in round 1 (spurious NFS unmount). 07 D10 becomes **F18** and 08 D4 becomes **F19**.
- **07 D15 = 08 D1** (`--auto-confirm`): one change. 08 D1 also adds stdin `/dev/null`.
- **08 D2 timeout.** We keep 5 min (S5's `signInTimeout` default), not 08's 10 min, because nothing measured favours either. A second flight reuses `.oauthPortBusy`, so `RemoteStoreError` is unchanged.
- **07 D6** is keyed on `ProviderKind`, not on a live `fsinfo` call, because the builder is pure and runs before rclone.

### 14(a) Adopted deltas and where they were applied

| Delta | Applied in | Interface change? |
|---|---|---|
| 07 D1 | §3.2 (probe 60 s + one race re-run); §3.5 `RestartPolicy`, definitions (startupTimeout, settle, history exception), startup row, exit-table row, ExitClassifier strings; §7 classifier note; §8.3 M-16; §11; S1, S4 tests and fixture | **Yes**: Mount.swift (Δ23, Δ24, Δ25) |
| 07 D2 | §3.5 `volumeVanished` row (debounce + M-16 gate) and health poller; §7 F6; §8.3 M-16; §11; S4 tests | No: §13's existing cases are reused |
| 07 D3 | §4.2 command line and table, §4.5, §4.6; §8.2 I3a sidecar test; §11; S3 tests; SETUP §6.2, §7.5 | No |
| 07 D4 | §4.2 `--vfs-cache-mode full` row; §3.6 note; §4.5; S3 test | No |
| 07 D5 | §4.2 command line and table; S3 test | No |
| 07 D6 (Drive) | §3.6 comments and note; §4.2 command line and table; §8.3 M-12; S3 tests; SETUP §7.4. Dropbox part → §1.2 | Comments only: Settings.swift (Δ29) |
| 07 D7 | §4.2 command line and table, §4.6; S3 golden `c1-drive` | No |
| 07 D9 | SETUP §6.2 command and table | No |
| 07 D10 | §6.2 row menu and Refresh tip; §7 F18; §8.3 M-12; §11; S6, S9 | **Yes**: Presentation.swift (Δ31) |
| 07 D11 | §4.2 leave-out list; §6.2 chip; §7 classifier and F13; S3, S6, S7 tests and fixture | **Yes**: Telemetry.swift (Δ30) |
| 07 D12 | §5.5; §10 H3; SETUP Part 3, §7.3 | No |
| 07 D15 + 08 D1 | §4.4 reconnect line and note; §3.0 `SystemProcessRunner` contract, `ProcessRunning` comments; §3.3 `reconnect` comment; §7 F4; §11; S0, S5 tests | Comments only: Processes.swift (Δ21), Remotes.swift (Δ27) |
| 07 D16 | §4.1 `CGOFUSE_LIBFUSE_PATH` note; §11 | No |
| 07 D17 | §3.0 `ProcessSpec` and runner contract; §4.2 table; S0, S3 tests | **Yes**: Processes.swift (Δ20) |
| 08 D2 | §3.3 single flight and cancel; §5.5; §6.3 sign-in sheet; §7 F4; S5, S9 tests | Comments only: Remotes.swift (Δ27) |
| 08 D3 | §6.3 activation and Edit commands; §8.3 M-15; §11; S9 | No (App code in S9) |
| 08 D4 | §2 `Entry.swift` line; §7 F19; §8.3 M-17; S9 | No (App code in S9) |
| 08 D5 | §6 intro; §3.5 health poller; S4, S7 tests | No |
| 08 D6 | §3.0 `directorySize` comment; §3.3 `SpaceUsage`; §3.4 `about` comment; §6.2 items 2 and 3; §11; S2, S6, S8 tests and fixture | **Yes**: Remotes.swift (Δ26); comments FileSystem.swift (Δ22), RC.swift (Δ28) |

### 14(b) Ordered changes to `Interfaces/*.swift`

Apply them top to bottom, on top of §13(b)'s After state. ⚠ marks a wave-1 slice.

**Wave-1 impact summary.**
- **S0 (already built):** owns `Interfaces/` and `Support/SystemProcessRunner.swift`. It takes every Δ below. Δ20 and Δ21 also change `SystemProcessRunner` behaviour and `SystemProcessRunnerTests`. The manager routes this, as §9's rules require.
- ⚠ **S1:** no interface change. Behaviour: MountProbe timeout 60 s and one re-run on the race line (§3.2).
- ⚠ **S2:** Δ26 (`SpaceUsage.other` decoded from `operations/about`), plus the `operations-about-drive` fixture. Δ28 is a comment.
- ⚠ **S3:** Δ20 (the mount spec sets `.userInitiated`) and Δ29 (comments). Behaviour: every golden argv changes (excludes, cache poll, Drive-only flags; 07 D3–D7), plus the new `c1-drive` golden.

**Interfaces/Processes.swift**

| Δ | Declaration | Before (§13 After) | After | Slices |
|---|---|---|---|---|
| 20 | `struct ProcessSpec` | `executable, arguments, environment, currentDirectory`; `init(executable:arguments:environment:currentDirectory: = nil)` | append `public var qualityOfService: QualityOfService` (Foundation; an imported enum, so `Equatable` and `Sendable`); `init` gains a trailing `qualityOfService: QualityOfService = .default`, so existing call sites compile unchanged | S0 (`SystemProcessRunner` applies it), ⚠S3 (mount spec `.userInitiated`), S1, S4, S5 (default); S0 `FakeProcessRunner` records it |
| 21 | `protocol ProcessRunning` | comments: "Short-lived command…", "Long-lived child…" | comments add: `run` with `stdin == nil` → `/dev/null`; `launch` → stdin always `/dev/null`. No signature change | S0 (`SystemProcessRunner` + test) |

**Interfaces/FileSystem.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 22 | `FileSystemProbing.directorySize` | no comment | comment: sum of **allocated** sizes, not lengths (sparse cache). No signature change | S0 (`LocalFileSystem`), S8 |

**Interfaces/Mount.swift**

| Δ | Declaration | Before (§13 After) | After | Slices |
|---|---|---|---|---|
| 23 | `struct RestartPolicy` | `baseDelay, maxDelay, maxAttemptsInWindow, window` | append `settleAfterUnmount: Duration = .seconds(5)`, `fuseStartupTimeout: Duration = .seconds(60)`, `nfsStartupTimeout: Duration = .seconds(20)`, `uncountedInitRaces: Int = 3` (all `public var`, with defaults, so `RestartPolicy()` is unchanged) | S4 |
| 24 | `enum ExitCause` | `…, unmountDetected, signalled(Int32), other` | append `, fuseInitRace` | S4 |
| 25 | `enum MountError` | `…, usageError(summary: String), exited(code: Int32, summary: String)` | append `, fuseInitRace` | S4, S6 (text for `failed(.fuseInitRace)`) |
| — | `MountEvent`, `MountEffect`, `MountPhase`, `StopNext`, `ExitReport`, `MountManaging`, `reduceMount` | — | unchanged. `volumeVanished` keeps its case; only its producer's rule changes (§3.5) | S4 behaviour |

**Interfaces/Remotes.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 26 | `struct SpaceUsage` | `total, used, free, trashed: Int64?` | append `other` to the same `Int64?` list. Optional, so JSON without the key decodes as `nil` | ⚠S2 (decode + fixture), S5 (CLI `about`), S6 (`StatusText`), S7 |
| 27 | `RemoteStoring.add` / `reconnect` | `reconnect` comment "re-run OAuth" | comments: single flight app-wide, cancel the consuming task → SIGTERM, `reconnect` passes `--auto-confirm`. No signature change; `RemoteStoreError` unchanged (a second flight reuses `.oauthPortBusy`) | S5, S9 |

**Interfaces/RC.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 28 | `RcClienting.about(fs:)` | comment `→ {free,total,used} (verified)` | comment adds "Drive adds `other`, UNVERIFIED here". No signature change | ⚠S2 |

**Interfaces/Settings.swift**

| Δ | Declaration | Before | After | Slices |
|---|---|---|---|---|
| 29 | `FlashDriveSettings.dirCacheTime` / `pollInterval` | comments "rclone default" | comments add: providers without change polling only (Drive uses builder constants `1000h` / `30s`). No field or default change | ⚠S3 |

**Interfaces/Telemetry.swift** (declared under S7)

| Δ | Declaration | Before (§13 After) | After | Slices |
|---|---|---|---|---|
| 30 | `enum ClassifiedError` | `…, configPasswordUnavailable, unmountDetected, other(String)` | insert `dailyUploadLimit` before `other(String)` | S7, S6 (chip) |

**Interfaces/Presentation.swift** (declared under S6)

| Δ | Declaration | Before (§13 After) | After | Slices |
|---|---|---|---|---|
| 31 | `enum UIAction` | `…, ejectNow(RemoteID), useBuiltInNFS, useFuseTNFS` | append `, remount(RemoteID)` | S6, S9 |

**No change:** `Types`, `Environment`, `Credentials`, `Lifecycle`.

**Concrete (non-interface) additions,** for the slice owners. These are not frozen by S0:
- S4: the `fuse-init-race.jsonl` fixture; the settle wait and the race count in `MountSupervisor`.
- S3: the `c1-drive.golden.txt` fixture; provider-keyed flags in `MountCommandBuilder`.
- S2: the `operations-about-drive.json` fixture. S7: the `daily-upload-limit.jsonl` fixture.
- S9: the single-instance check and the optional hidden Edit menu in `Entry.swift`; `NSApp.activate()` before windows; the sign-in sheet with *Cancel*.
- No new files fall outside an existing owner's folder, so §9.2 is unchanged.

---

## 15. Interface delta (build round)

Sources: the build-round review files (`(build: <file>)`, see the citation note at the top). This section lists every interface change made while building S0–S7 that §13 and §14 do not already contain. It records them; it designs nothing new. (b) is relative to the **After** state of §14(b), and its Δ numbers continue from there. §9's slice plan and the §9.2 ownership table are unchanged.

**Status values.** **Merged** = applied and on main. **Branch** = applied on a slice branch that is not merged. **Proposed** = requested and approved, not applied.

**Status at the time of writing.**
- On main: S0 (with S0.1 and S0.2), S1, S2, S3, S5, S6 (with its follow-up) and S7.
- In progress on branches: S4, S8, S9a.
- Not started: S9b, S10.

**Status now** (final documentation refresh): S0–S9 are all merged into main, followed by the tidy-ui and tidy-fs follow-ups, the R4 rounds (small defaults, streaming on route a, giving the cache back), the wiring review (review1, fifteen findings, all fixed), the Settings help text and the drain fix. S10, the owner's acceptance, has not started. 15(d) lists what changed after (a)–(c) were written.

### 15(a) Findings that drove the changes

| Finding | Where it is recorded | Interface change? |
|---|---|---|
| A named `local` remote's bare `<id>:` is rclone's working directory (S5) | §3.3, §3.5, §4.2, §8.2 I2, §11 | **Yes**: Types.swift (Δ32) |
| Settings, remotes index, run files and the log tailer need file IO a fake can serve (S0) | §3.0 | **Yes**: FileSystem.swift (Δ36) |
| `serve webdav` exits 0 or 143 at random after SIGTERM (I1) | §3.4, §3.5 exit row, §8.2 I1, §11 | No: a rule for S4, and I1 accepts both |
| `config encryption set` exits 0 when the helper fails, and the file starts with a comment (S5) | §3.3, §4.4, §8.2 I2, §11 | No |
| A mount-point or builder failure has no close `Prerequisite` case (S4) | §3.5 builder note | **Proposed**: Mount.swift (Δ41, Δ42) |
| Checklist step 2 needs *Use macFUSE instead* (S6) | §6.5 | **Yes**: Presentation.swift (Δ43) |

### 15(b) Changes to `Interfaces/*.swift`

**Interfaces/Types.swift**

| Δ | Declaration | Before (§14 After) | After | Slices | Status |
|---|---|---|---|---|---|
| 32 | `struct RemoteRecord` | `id, displayName, provider, autoMount, createdAt` | append `public var rootPath: String?`; `init` gains a trailing `rootPath: String? = nil`. In `remotes.json` the key is omitted when nil, and an old file without it loads as nil. Set for `.local` only (the standardized absolute folder); Drive and Dropbox keep nil | S5 (sets it), S3 (`source(for:)`), S4 (must pass the record as `RemoteStore` returns it), S9 | **Merged** (S5; build: S5-contracts.md) |
| 33 | `extension Duration` | none | add `static func minutes(_:)` and `hours(_:)`, which Swift lacks and the §3.6 defaults need | S0, S3 | **Merged** (S0; build: S0-contracts.md) |
| 34 | `protocol Clock` | its file was not fixed | declared in `Types.swift`. It shadows `Swift.Clock` inside the module, so stdlib clocks are named explicitly (`ContinuousClock`). Placement only | all | **Merged** (S0; build: S0-contracts.md) |
| 35 | every public struct in `Interfaces/` | memberwise inits not specified | each has a public memberwise init, so other modules and tests can build values | all | **Merged** (S0; build: S0-contracts.md) |

**Interfaces/FileSystem.swift**

| Δ | Declaration | Before (§14 After) | After | Slices | Status |
|---|---|---|---|---|---|
| 36 | `protocol FileSystemProbing` | `exists, isDirectory, isExecutable, contentsOfDirectory, mountEntry, extendedAttribute, createDirectory, removeItem, directorySize, setExcludedFromBackup` | append `readFile(_:offset:maxLength:) throws -> Data` (nil maxLength = to the end), `writeFile(_:to:posixPermissions:) throws` (atomic; mode applied if set), `moveItem(at:to:) throws` (replaces the destination), `fileSize(_:) -> Int64?`; plus `extension FileSystemProbing { func readFile(_:) throws -> Data }` | S0 (`LocalFileSystem`, `FakeFileSystem`), S3 (settings, `.bak`, write probe), S5 (`remotes.json`, conf marker), S7 (tailer), S4, S8 | **Merged** (S0; build: S0-contracts.md) |

**Interfaces/Credentials.swift**

| Δ | Declaration | Before (§14 After) | After | Slices | Status |
|---|---|---|---|---|---|
| 37 | `enum PasswordHelperFlag` | the flag string lived only in §5.2 prose | `public static let argument = "--rclone-config-password"` | S0, S3 (`--password-command`), S5, S9 (`Entry.swift`) | **Merged** (S0; build: S0-contracts.md) |

**Interfaces/RC.swift**

| Δ | Declaration | Before (§14 After) | After | Slices | Status |
|---|---|---|---|---|---|
| 38 | `RcEndpoint.random(portAllocator:)` | declared | implemented in `RC.swift` itself (random user and password, the allocated port) | S0, S4 | **Merged** (S0; build: S0-contracts.md) |
| 39 | `VfsStats.DiskCache.init` | §13 Δ13 appended `pathMeta` but did not fix the init order | `pathMeta` is the **last** init argument, after `uploadsQueued:` | S0.1, S2, S8 | **Merged** (S0.1; build: S0.1-contracts.md) |

**Interfaces/Mount.swift**

| Δ | Declaration | Before (§14 After) | After | Slices | Status |
|---|---|---|---|---|---|
| 40 | `RestartPolicy.init` | §14 Δ23 listed the four new stored properties only | the four are also trailing defaulted init parameters: `init(baseDelay:maxDelay:maxAttemptsInWindow:window:settleAfterUnmount:fuseStartupTimeout:nfsStartupTimeout:uncountedInitRaces:)`, so S4 tests can build a tuned policy; `RestartPolicy()` is unchanged | S0.2, S4 | **Merged** (S0.2; build: S0.2-contracts.md) |
| 41 | `enum Prerequisite` | `Equatable, Sendable` | add `Error` conformance, because §9's `Result<Void, Prerequisite>` needs it. S4 declares `extension Prerequisite: Error {}` in `Mount/MountPointGuard.swift` for now; that moves into `Interfaces/Mount.swift` and S4's copy is dropped | S4, S9b | **Merged** (S9b): the conformance is now in `Interfaces/Mount.swift` and S4's local extension is gone. Was Branch/Proposed when written (S4's request in the fleet's archived `requests.md`) |
| 42 | `enum Prerequisite` | no mount-point case | consider appending `mountPointUnavailable(URL, detail: String)`, so a mount point that is a file, or a `MountCommandBuilder.plan` throw, need not map to `.rclone(.unrunnable)` | S4, S6 (`StatusText` switch), S9b | **Merged** (S9b): raised by `MountPointGuard` and by a display name the builder refuses; the row reads "Can't use the mount folder" with *Retry*, and `detail` goes to the log only (build: S9b-contracts.md). Was Proposed when written |

**Interfaces/Presentation.swift**

| Δ | Declaration | Before (§14 After) | After | Slices | Status |
|---|---|---|---|---|---|
| 43 | `enum UIAction` | `…, useBuiltInNFS, useFuseTNFS, remount(RemoteID)` | append `, preferRuntime(FuseRuntimeKind)`: sets `settings.preferredRuntime`, then re-checks blocked remotes. Offered only by checklist step 2 when no runtime is installed | S6 (button and label), S9 (handler) | **Merged** (S6 follow-up; build: S6-contracts.md) |

### 15(c) Public API outside `Interfaces/` beyond the §9 "Exposes" lines

These live in the slices' own folders, so they are not frozen. They are listed because other slices and S9 will call them.

| Type | Addition | Why | Slice | Status |
|---|---|---|---|---|
| `FuseRuntimeDetector` | `init(runner:fs:home: = <user home>)` | testable `~` paths | S1 | **Merged** (build: S1-contracts.md) |
| `MountProbe` | `init(runner:fs:clock:home: = <user home>, pollInterval: = 100 ms)`; `static func arguments(scratch:)`; statics `timeout` 60 s, `raceRetryDelay` 5 s, `stopGrace` 5 s, `unmountGrace` 2 s | testable paths and polling; the argv is pinned by a test | S1 | **Merged** (build: S1-contracts.md) |
| `RcloneLocator` | `static minimumVersion` 1.76.0, `versionTimeout` 5 s; internal `childEnvironment(home:)` | the §4.1 base environment, reused by S4 | S1 | **Merged** (build: S1-contracts.md) |
| `RcClient`, `RcClientFactory` | trailing `timeouts: RcTimeouts = .standard`; new `struct RcTimeouts(health:standard:recursiveRefresh:)` with `.standard` = 2 s, 10 s, 120 s | tests run with short timeouts | S2 | **Merged** (build: S2-contracts.md) |
| `LoopbackPortAllocator` | `struct AllocationError: Error` | a failed bind is reported, not trapped | S2 | **Merged** (build: S2-contracts.md) |
| `MountCommandBuilder` | `init(home:temporaryDirectory:)`; `enum MountCommandBuilderError { runtimeMismatch(route:runtime:), invalidDisplayName(String) }`; `static func source(for: RemoteRecord) -> String` | pure builder; the local-root source rule of Δ32 | S3 | **Merged** (build: S3-contracts.md, S5-contracts.md) |
| `FlashDriveSettings` | `validated(paths: AppPaths, fs: any FileSystemProbing)` | the full check (mount root inside the cache, mount root not writable) needs paths and IO; the frozen `validated()` keeps the two field rules | S3 | **Merged** (build: S3-contracts.md) |
| `PasswordCommandQuoting` | `static func quote(_ executable: URL, _ args: [String]) -> String` | rclone splits `--password-command` as one CSV-style string | S3 | **Merged** (build: S3-contracts.md) |
| `SettingsStore` | `nonisolated var backupFile: URL` | where the `.bak` goes | S3 | **Merged** (build: S3-contracts.md) |
| `RemoteStore` | `static terminateGrace` 5 s; `nonisolated var isSignInInFlight` | single-flight sign-in (§3.3) | S5 | **Merged** (build: S5-contracts.md) |
| `KeychainSecretStore` | `struct KeychainError(status: OSStatus): Error` | carries the Security status | S5 | **Merged** (build: S5-contracts.md) |
| `ErrorClassifier` | `classify(line:)`, `isSuccess(_:)`, `health(for:)`, `maxOtherLength` = 512 | level-aware log matching and the health mapping (§7) | S7 | **Merged** (build: S7-contracts.md) |
| `ActivityMonitor` | `start()`, `stop()`; statics `spaceInterval` 300 s, `errorHold` 300 s; `enum ActivityMonitorError { notMounted(RemoteID) }` | an actor cannot safely start work from its init; actions on an unmounted remote | S7 | **Merged** (build: S7-contracts.md) |
| `JSONLogTailer` | `init(file:fs:clock: = SystemClock(), pollInterval: = 500 ms, startOffset: Int64? = nil)`; `static func parse(_:)` | testable timing; start at the end; reuse by a "Show log" view | S7 | **Merged** (build: S7-contracts.md) |
| `MenuPresenter` | `model(statuses:remotes:activity:environment:now: Date)` overload; the frozen signature calls it with `Date()` | deterministic "Retrying in N s" text | S6 | **Merged** (build: S6-contracts.md) |
| `StatusText` | `googleDriveStorageURL`, `dropboxStorageURL`, `cacheLine(used:limit:)`, `label(for:)` | one home for every string | S6 | **Merged** (build: S6-contracts.md); the two URLs are UNVERIFIED (M-20) |
| App: `SnapshotRenderer` | `SnapshotRenderer.argument`, run by `scripts/snapshots.sh`; one guarded branch in `Entry.swift` | render every view state to PNG without starting the UI | S6 | **Merged** (build: S6-contracts.md) |

**Impact on slices not yet merged** (as written; all of these slices have since merged, and each point was met).
- **S4:** must pass `RemoteRecord`s as `RemoteStore` returns them (Δ32); treat exit 0 and 143 after our SIGTERM as clean (§3.4); drop its local `Prerequisite: Error` extension when Δ41 lands.
- **S8:** confirm that `LocalFileSystem.directorySize` sums allocated sizes (§14 Δ22; §11).
- **S9:** call `ActivityMonitor.start()` and `stop()`; handle `.preferRuntime`; map `.showLog` for non-standard paths; take `SettingsStore.changes` once.

### 15(d) Changes after this section was written (S4 merge to the final review)

Sources: the later review files on the fleet bus (`(build: <file>)`). Δ numbers continue from 15(b); Δ41 and Δ42 above are now **Merged**. Status values as above. Everything listed is on main.

**Interfaces/*.swift**

| Δ | Declaration | Before (15(b) After) | After | Slices | Status |
|---|---|---|---|---|---|
| 44 | `FlashDriveSettings` defaults (`Interfaces/Settings.swift`) | `cacheMaxSize = .gib(10)`, `cacheMaxAge = .hours(720)` | `cacheMaxSize = .gib(2)`, `cacheMaxAge = .minutes(15)`; `cacheMinFreeSpace` stays `.gib(5)`. No type or signature change; the 1 GiB `cacheTooSmall` floor is unchanged (owner requirement R4, §3.6) | R4 | **Merged** (build: R4-defaults-notes.md) |
| 45 | `protocol FileSystemProbing` (`Interfaces/FileSystem.swift`) | Δ36's list | append `func resolvingSymlinks(_ url: URL) -> URL`: the realpath of the longest existing prefix, rest appended, so `/tmp/x` matches the kernel's `/private/tmp/x`. No default implementation; read-only; pass a mount point's parent if the volume might hang. `LocalFileSystem.mountEntry(at:)` and the `mountRootInsideCache` check use it | tidy-fs, S4, S8 | **Merged** (build: tidy-fs-contracts.md) |
| 46 | `struct UploadRow` (`Interfaces/Presentation.swift`) | `id, name, progress, detail` | append `public var isUploading: Bool`, a trailing init parameter defaulting to `false`. `MenuPresenter.uploadActions` keys on it (uploading: *Postpone*; waiting: *Upload now*, *Postpone*) instead of on the detail text | tidy-ui, S9a | **Merged** (build: tidy-ui-contracts.md) |
| 47 | `enum AddRemoteFlowState` (`Interfaces/Presentation.swift`) | `signingIn(AuthProgress)` | `signingIn(AuthProgress, browserURL: URL? = nil)`. `AddRemoteFlow.reduce` sets it from `.openBrowser(url)`, keeps it through `.waitingForBrowser` and drops it on `.starting`, `.saving` and when the state leaves `.signingIn`; `AddRemoteFlow.openBrowserAgainURL(_:)` reads it. `AuthProgress` and `RemoteStoring` are unchanged | fix/signin-reopen | **Built** (fix/signin-reopen): *Open the browser again* was shown only in `.openBrowser`, which `.waitingForBrowser` replaces at once (§3.3, §6.3) |
| 48 | `RemoteStoring.add` / `reconnect` comment (`Interfaces/Remotes.swift`) | a second flight finishes at once with `.oauthPortBusy` | the same, except that a flight started while a cancelled one is still stopping its child waits for it to end, then runs; it waits at most `RemoteStore.cancelledFlightWait` (`terminateGrace` + 2 s), then finishes with `.oauthPortBusy`, and a cancel of the waiting flight ends it at once. Comment only; no signature change | fix/signin-reopen | **Built** (fix/signin-reopen): *Sign in* right after *Cancel* read "Another sign-in is still open" (§3.3, §5.5) |

**Public API and behaviour outside `Interfaces/`**

| Type | Addition or change | Why | Slice | Status |
|---|---|---|---|---|
| `MountCommandBuilder` | internal `static func cacheMode(for: MountRoute) -> String`: `"writes"` on `.nfsmount`, `"full"` on c1, c1n and c2. `--vfs-read-ahead` is emitted only in full mode | R4: route a streams reads with nothing on disk; the FUSE routes wait for M-23 (§3.6, §4.6) | R4c | **Merged** (build: R4c-notes.md) |
| `MountCommandBuilder` | internal `nfsmountCacheMode` (`"full"`), `nfsmountCacheMaxAge` (30 s), `nfsmountBufferSize` (0) and `localFastFingerprint`; `cacheMode(for:)` now gives `"full"` on every route, and `--vfs-read-ahead` is emitted on the FUSE routes only. Replaces the row above | research 12: `writes` made every 32 KiB NFS read a new cloud download (§3.6, §4.6) | readperf | **Merged** (fix/readperf) |
| `MountCommandBuilder` | internal `nfsmountReadAhead` (2 MiB): route a now emits `--vfs-read-ahead 2M`, fixed, not the `readAhead` setting; the FUSE routes still take the setting | research 12 §6.4: several files read at once restarted their downloads every 544 KiB (§3.6) | readmany | **Built** (fix/readmany) |
| `AddRemoteFlow` | `typealias Change`, `static func follow(_ stream:isolation:apply:) async`: the loop that turns an `add` or `reconnect` stream into flow states, moved out of `AppEnvironment` so it is tested. A cancelled consuming task (*Cancel*) ends as `reduce(_, error: CancellationError())`, never as `streamEnded`'s failure. `RemoteStore`'s slot is now a ticketed `Flight` (Δ48) | *Cancel* while waiting showed "Sign-in stopped before the storage was saved. Try again." instead of the form (§5.5, §6.3) | fix/signin-reopen | **Built** (fix/signin-reopen) |
| `SignInRun` (`Presentation/SignInRun.swift`), `AddRemoteFlow.canCancel(_:)`, `RemoteStore.cancelledFlightWait` | `@MainActor final class SignInRun`: `start(_ open:apply:)` cancels the run before, opens the new stream only once that run's task has ended (so `RemoteStore` already counts the old flight as stopping and the new one waits instead of reading "Another sign-in is still open") and drops every change of a run that is no longer the current one; `cancel(in:)` does nothing while saving. `canCancel` is false in `.signingIn(.saving, _)`, and both windows disable *Cancel* there. `cancelledFlightWait` (7 s) bounds a flight's wait for a cancelled one (Δ48). `Flight` is internal so its ticket guards are tested | review of fix/signin-reopen: a restart while one ran showed a window with only *Close* (S1); *Cancel* while saving showed the form for a saved storage (S2); the wait had no bound (N1) | fix/signin-reopen | **Built** (fix/signin-reopen) |
| `CacheJanitor` | `reclaim(_:) async throws -> Int64`, `reclaimAll() async -> [RemoteID: ReclaimOutcome]`, `reclaimOutcome(_:) async -> ReclaimOutcome` (waits up to 600 s for the unmount, never throws); `struct NotUnmounted`; `enum ReclaimOutcome { reclaimed(bytes:), pendingUploads(Int), notUnmounted, unexpectedCachePath(String), failed(String) }` with `logLine(remote:_:)`. The frozen `CacheJanitoring` is unchanged, so the composition downcasts | R4: give the cache back without *Clear cache* (§4.3) | R4b, R4 wiring | **Merged** (build: R4b-contracts.md, R4-reclaim-wiring-notes.md) |
| `CacheReportStore`, `AppPaths.cacheReportsDir` (internal) | `appSupport/cache-reports/<id>.json` (0600): the two folders and the pending count the mount last reported | the run record is deleted when rclone exits, so it cannot tell reclaim where the cache was | R4b | **Merged** (build: R4b-contracts.md) |
| `ActivityMonitor` | behaviour: `cacheBytesUsed` is the allocated size on disk of the two reported folders, walked off the actor at most once per poll; rc's `bytesUsed` only while they cannot be read. Each poll persists the cache report | a figure that matches the disk, and the input reclaim needs | R4b | **Merged** (build: R4b-contracts.md) |
| `MountSupervisor` | behaviour: a drain that proves an empty queue ends in `unmounted(lastKnownPending: 0)`. A run record that cannot be written now kills that rclone and fails the launch with `runRecordNotWritten` | reclaim refused fully uploaded remotes; orphan cleanup needs the record | R4 wiring, drainfix, review1 | **Merged** (build: drainfix-notes.md, review1-followup-notes.md) |
| `MountManager`, `MountSupervisor` | behaviour: `unmountAll` returns only once no force-unmount or stale-mount command it started is still running (`MountSupervisor.waitForUnmountCommands()`); up to 15 s more in the worst case. The frozen `MountManaging` signature is unchanged | a quit could return while FlashDrive's own forced unmount still held the mount (§3.5) | rig-teardown | **Merged** (fix/rig-teardown; build: w54-rig-teardown-notes.md) |
| `FlashDriveComposition` | `init(services:log:)`; reclaims after a drained eject, at startup (after orphan cleanup) and at quit (after `finalize`); `finalize()` waits for startup and launches nothing afterwards; mount actions wait for startup and stop a running `rclone about` first (`stopSpaceQuery`); `handle(_:)` ignores events after the quit has started; `confirmBuiltInNFS()` and `setRcloneOverride(_:)` return `UIEffect?`, a notice when the save failed. `addRemote` moved to `Composition/AddStorage.swift` | review1 findings 1–7 and follow-ups 2, 3, 5; R4 | review1, R4 wiring | **Merged** (build: review1-findings.md, review1-followup-notes.md, R4-reclaim-wiring-notes.md) |
| `CompositionServices` | `live` wraps `RemoteStore` in `ListCachingRemoteStore` (lists again only when `remotes.json` or the set of `remotes/*.conf` changes); trailing `log:` parameter. `MountManager.init` gains `log:` too | `statuses()` ran `rclone listremotes` every second | review1 | **Merged** (build: review1-findings.md) |
| `InstanceLock` (`Support/InstanceLock.swift`) | `acquire(at:) -> .acquired(lock) \| .heldByAnother(pid:) \| .unavailable(String)`; `defaultFile(bundleID:)`, the per-user lock file. `Entry.swift` takes it before `FlashDriveApp.main()` | a real single-instance guarantee (§7 F19) | review1 follow-up | **Merged** (build: review1-followup-notes.md) |
| `WindowOpenScheduler` (`Presentation/`) | `request(_:)`, `openerArrived()`, `stateArrived(showChecklist:rcloneFound:checklist:)`: windows asked for before an opener exists are owed, not lost; the checklist is offered once per run | the checklist could fail to open by itself (§6.4) | review1 follow-up | **Merged**; not yet seen in the running app |
| `SettingsDraftValidator` (`Settings/`), `DiagnosticLogging` / `SystemDiagnosticLog` (`Support/DiagnosticLog.swift`) | an actor that validates each Settings draft once, off the main actor; Core's os.Logger wrapper | no write-probe file on every publish or render; swallowed errors are now logged | review1 follow-up | **Merged** |
| `MenuPresenter` | the " · experimental" suffix only while `phase.mayRunProcess` | an unmounted, failed or blocked row is on no route (§6.4, §6.5) | review1 | **Merged** |
| `UIEffect` (Composition, not `Interfaces/`), `FlashDriveComposition`, `ClearCachePresenter` (`Presentation/`) | new case `askClearCache(ClearCacheQuestion)`; `confirmClearCache(_:) async -> UIEffect?`; `.clearCache(id)` now returns the question, or the refusal notice while uploads are pending, or nil once the quit has started. `ClearCacheQuestion { remoteID, remoteName, bytes: Int64?, title, message }`, `ClearCachePresenter.question(id:name:bytes:)`, `windowTitle`/`confirmLabel`/`cancelLabel`, and `ClearCacheAsking` (`ask`, `confirm() -> RemoteID?` once, `cancel() -> Bool`). App: `ClearCacheSheet`, window id `clear-cache` | F16's planned question was missing: clearing ejects and remounts, interrupting open files (§6.3, §11) | clearconfirm | Built on slice/clearconfirm |
| `SettingsPresenter` | `cacheHelpLines(_:) -> [String]` (three lines, the first two depending on `allowNFSFallback`) and `cacheGivenBackLine`. Removed: `cacheHelp`, `builtInModeCacheNote`, `cacheLimitNote`, `cachePlaybackNote`. Earlier (tidy-ui): `cacheMaxAgeLabel`, `cacheMaxAgeChoices(current:)`, `ageLabel(_:)`, `cacheMaxAgeRange`, `cacheMaxAgeMessage(_:)`, `messages(_:settings:)` | one coherent, mode-aware cache explanation; the old four lines contradicted each other ("stays under" against "grow past") | helptext, tidy-ui | **Merged** (build: helptext-notes.md, tidy-ui-contracts.md) |
| `AddRemoteFlow`, App: `LaunchConfiguration` | `devLocalStorageArgument`, `localFolderLabel` and the `.local` provider, and `homeVariable` (`FLASHDRIVE_HOME`) with `isolationNotice`, are compiled only `#if DEBUG` | the developer option and the trial-folder variable must not exist in Release | review1 follow-up | **Merged**; checked with `strings` on both builds |
| `LocalFileSystem` | `mountEntry(at:)` finds the kernel's `/private/...` entry for `/tmp`, `/var/folders` and trailing-slash spellings, never a sibling with a shared prefix, and never stats the mount point | the integration rig's realpath wrapper is no longer needed | tidy-fs | **Merged** (build: tidy-fs-contracts.md) |
| `StatusItemIdentity`, `StatusItemAppearance`, `MenuPanelPlacement` with `ScreenPoint`/`ScreenSize`/`ScreenRect`/`MenuPanelScreen`/`MenuPanelAnchor`, `MenuPanelLogic` with `MenuPanelEvent`/`MenuPanelCommand`/`MenuPanelOpenPath`/`MenuPanelCloseReason`, `SelfTestHome` (`Presentation/StatusItemPresenter.swift`); `StatusItemSessionMode`, `AppWindowID`, `WindowCloseEffect`, `WindowPosition`, `MainMenuEntry`/`MainMenuRequirement`/`MainMenuCheck`, `ReopenTarget` (`Presentation/AppShell.swift`, review fixes) | the menu bar item's constant identity; symbol, badge, accessibility value and help per state; the panel's origin from the item frame, the screens, the panel size and the pointer (pointer fallback for an unusable frame); the open and close rules for clicks, the macOS 27 session, Escape, clicks outside and our windows; the self-test's temporary-folder check. App: `StatusItemController`, `StatusItemPresenter`, `MenuPanelPresenter`, `WindowHost`, `MainMenuFallback`, `ShellSelfTest` (DEBUG), `AppDelegate.applicationShouldHandleReopen`, `Entry.handOver`; `MenuBarExtra`, the `Window` scenes and `WindowOpenerCapture` are gone, and `AppEnvironment.openWindow`/`dismissWindow` became `windowOpener`/`windowCloser` closures | the `MenuBarExtra` item could not be opened inside Bartender 7 on macOS 27, even from `/Applications` (§6.1, §11; research 11 §2.6, §4 candidate d) | statusitem | **Built on fix/statusitem** (8e41fa2); the review fixes on top are built and self-tested with the Command Line Tools only (`scripts/build-clt.sh`; a full-Xcode build is still to be repeated); the owner confirmed the item works inside Bartender 7 on 2026-11-28 (§6.1) |
