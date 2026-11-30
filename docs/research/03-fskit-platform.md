# 03 — FSKit platform research

Status: research, written 2026-11-27, in our own words. There is no app code yet.

Scope: Apple's FSKit (user-space file system modules) as the possible base for FlashDrive, a macOS app that
mounts cloud storage (Google Drive, Dropbox, SFTP) as a Finder volume.

Inputs: we already knew that the app we are studying ships an FSKit `fsmodule` extension, not a File Provider
extension. Nothing else here comes from that app. All other material comes from three places:

- the local Xcode SDK and Apple's own files on this Mac;
- public Apple documentation and the Developer Forums;
- permissively licensed open-source repositories.

## How to read the sources

Every claim has a source in brackets. These abbreviations are used throughout:

| Tag | Meaning |
|---|---|
| `SDK/…` | `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/FSKit.framework/Versions/A/…`. The SDK version is 26.5 per `MacOSX.sdk/SDKSettings.plist`, from Xcode 26.5 (17F42). `:N` is a line number. |
| `SWIFTIF` | `SDK/Modules/FSKit.swiftmodule/arm64e-apple-macos.swiftinterface` |
| `TEMPLATE` | `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Xcode/Templates/Project Templates/macOS/Application Extension/File System Extension.xctemplate/` |
| `PORTALCACHE` | `/Applications/Xcode.app/Contents/SharedFrameworks/DVTPortal.framework/Versions/A/Resources/DVTPortalCachedPortalCapabilities.json` |
| `APPLE-FTP` / `APPLE-EXFAT` / `APPLE-MSDOS` | Apple's own FSKit modules on this Mac, at `/System/Library/ExtensionKit/Extensions/com.apple.fskit.{ftp,exfat,msdos}.appex`. Read with `plutil` (Info.plist) and `codesign -d --entitlements -`. |
| `man X(8)` | Local man page in `/usr/share/man/man8/`. The same pages ship in the SDK under `usr/share/man/man8/`. |
| URL | A public web source. **[DTS]** marks a reply from Apple Developer Technical Support or Apple staff on the Developer Forums. |

Anything we could not confirm is marked **UNVERIFIED**.

The test machine runs macOS 27.0 (build 26A428) with Xcode 26.5 and Swift 6.3.2 [`sw_vers`, `xcodebuild -version`,
`swift --version`]. That matters: **the installed SDK is 26.5, so the macOS 27 FSKit APIs are not available
to us yet.** See §10.

---

## 1. TL;DR for the FlashDrive design

1. **FSKit works today for a network-backed, read/write volume**, but Apple says it is not "there" yet for network
   file systems.
   - DTS, Oct 2026: "FSKit isn't currently at a place where it can properly support a network file system. It's
     certainly closer this year than it was last year" [**DTS** https://developer.apple.com/forums/thread/842736].
   - Apple ships its own network FSKit module (`com.apple.fskit.ftp`) on macOS 27 [`APPLE-FTP`], so the shape we
     want is proven.
2. **Use `FSUnaryFileSystem` + `FSGenericURLResource`**, with our own URL schemes such as `gdrive://`, `dropbox://`
   and `sftp://`.
   - Set `FSSupportsGenericURLResources = true` and list the schemes in `FSSupportedSchemes`. Apple's FTP module does
     exactly this [`APPLE-FTP` Info.plist; `SDK/Headers/FSResource.h` (FSGenericURLResource doc comment)].
   - These resources require macOS 26.0 or later [`SDK/Headers/FSResource.h`: `FSKIT_API_AVAILABILITY_V2`;
     `SDK/Headers/FSKitDefines.h`: V2 = macOS 26.0].
3. **Mount by running `/sbin/mount -F -t <shortname> <scheme>://<account> <mountpoint>`** from a
   non-sandboxed host app.
   - macOS 26 has no public mount API [https://github.com/indragiek/GHFS/blob/main/FSKIT.md;
     https://developer.apple.com/forums/thread/799283].
   - macOS 27 adds `FSClient.mountSingleVolume`, which needs a separate `com.apple.developer.fskit.mount`
     entitlement and the macOS 27 SDK
     [https://developer.apple.com/documentation/fskit/fsclient/mountsinglevolume(resource:bundleid:options:completionhandler:)].
4. **Signing: a paid Apple Developer Program membership is required.** A free Personal Team cannot provision
   `com.apple.developer.fskit.fsmodule`.
   - Xcode's capability cache lists only paid team types for "FSKit Module" [`PORTALCACHE`].
   - Apple's capability matrix and DTS say the same
     [https://developer.apple.com/help/account/reference/supported-capabilities-macos; **DTS**
     https://developer.apple.com/forums/thread/817501].
   - This Mac currently has **no** code-signing identities and no provisioning profiles
     [`security find-identity -v -p codesigning` → "0 valid identities found"].
5. **The user has to turn the module on once**, under System Settings → General → Login Items & Extensions →
   (By Category) File System Extensions
   [https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system].
6. **What we build ourselves:** FSKit gives us a VFS, not a sync engine. On-demand download, a local cache,
   offline behaviour and change detection are all ours to write.
   - The headers contain no API to push "remote item changed" notifications in macOS 26.5 (§7).
   - macOS 27 adds `DataCacheHandler`, a cache-coherency (leasing) API, but it is not in our SDK yet
     [https://developer.apple.com/documentation/fskit/fsvolume/datacachehandler; §10].

---

## 2. The extension point and its Info.plist keys

### 2.1 What an FSKit module is

- It is an **ExtensionKit** app extension, `EXAppExtensionAttributes` → `EXExtensionPointIdentifier =
  com.apple.fskit.fsmodule`. It does **not** use `NSExtension` [`TEMPLATE/TemplateInfo.plist`; `APPLE-FTP`,
  `APPLE-EXFAT`, `APPLE-MSDOS` Info.plists].
- It must be embedded in a host app. ExtensionKit extensions live in `<App>.app/Contents/Extensions/`, not `PlugIns/`
  [https://github.com/ebreen/cloudmount/blob/main/.planning/debug/fskit-extension-toggle-bug.md;
  https://github.com/madsmtm/objc2/blob/main/examples/fskit/README.md].
- The Xcode target must be the ExtensionKit product type (`com.apple.product-type.extensionkit-extension`). If it is
  an old-style app-extension target, Xcode rewrites the plist as `NSExtension` and the FSKit keys are lost
  [https://github.com/ebreen/cloudmount/blob/main/.planning/debug/fskit-extension-toggle-bug.md]. The Xcode template
  inherits from `com.apple.dt.unit.extensionkit-extension.macOS` [`TEMPLATE/TemplateInfo.plist`].
- Xcode 26.5 ships a **File System Extension** template. It is identifier `com.apple.dt.unit.extension.FSKit.macOS`
  with `MACOSX_DEPLOYMENT_TARGET = 15.4` and `ENABLE_APP_SANDBOX = YES` [`TEMPLATE/TemplateInfo.plist`].
  - It generates an `@main struct … : UnaryFileSystemExtension`, an `FSUnaryFileSystem &
    FSUnaryFileSystemOperations` subclass, and an entitlements file
    [`TEMPLATE/FileSystemExtension.swift`, `TEMPLATE/FileSystem.swift`,
    `TEMPLATE/___PACKAGENAMEASIDENTIFIER___.entitlements`].
- At runtime, three system processes are involved:
  - `fskitd` is the FSKit mount manager. It "translates requests from the kernel LIFS file system to the user space
    file system servers backing volumes" [`man fskitd(8)`].
  - `fskit_agent` is the per-user agent that "reports FSModule availability and enablement to fskitd per user" and
    launches modules [`man fskit_agent(8)`].
  - The module runs as its own process. The objc2 example reports one process per volume
    [https://github.com/madsmtm/objc2/blob/main/examples/fskit/README.md]. That detail is **UNVERIFIED** in Apple
    docs.

### 2.2 `EXAppExtensionAttributes` keys

Apple has no complete reference page for these keys. The list below combines three sources: the Xcode template's
generated plist [`TEMPLATE/TemplateInfo.plist`, the `Info.plist:EXAppExtensionAttributes` node], Apple's own modules
on this Mac [`APPLE-*`], and how Apple's open-source `mount` (diskdev_cmds) and `diskarbitrationd` code reads them
[https://github.com/apple-oss-distributions/diskdev_cmds/blob/main/disklib/fskit_support.m;
https://github.com/apple-oss-distributions/DiskArbitration/blob/main/diskarbitrationd/DASupport.m].

| Key | Type | What it does | FlashDrive value |
|---|---|---|---|
| `EXExtensionPointIdentifier` | String | Must be `com.apple.fskit.fsmodule` [`TEMPLATE`] | `com.apple.fskit.fsmodule` |
| `EXExtensionPrincipalClass` | String | Principal class name. Apple's FTP and exFAT modules use it [`APPLE-FTP`, `APPLE-EXFAT`]. Swift modules can use `@main … UnaryFileSystemExtension` in its place [`TEMPLATE/FileSystemExtension.swift`] | omit (Swift `@main`) |
| `FSShortName` | String | The `mount -t` type name [https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system]. Must match `FSStatFSResult.fileSystemTypeName` [`SDK/Headers/FSVolume.h:362-366`]. At most `MFSTYPENAMELEN` = 16 bytes including the NUL, so **≤ 15 characters** [`SDK/Headers/FSVolume.h:365`; `MacOSX.sdk/usr/include/sys/mount.h:94`]. Must be unique across registered modules, or nothing gets spawned [https://github.com/madsmtm/objc2/blob/main/examples/fskit/README.md] | e.g. `flashdrive` |
| `FSSupportsBlockResources` | Bool | mount(8) treats the argument as a BSD disk name and builds an `FSBlockDeviceResource`. DiskArbitration only considers modules with this set [fskit_support.m; DASupport.m] | `false` |
| `FSSupportsPathURLs` | Bool | mount(8) builds an `FSPathURLResource` from a path [fskit_support.m] | `false` |
| `FSRequiresSecurityScopedPathURLResources` | Bool | Path branch only: the extension receives a security-scoped URL [fskit_support.m; `SDK/Headers/FSResource.h` (FSPathURLResource comment)] | `false` |
| `FSSupportsGenericURLResources` | Bool | mount(8) builds an `FSGenericURLResource` from the URL string (diskdev_cmds-751 / macOS 26+) [fskit_support.m]. Apple's FTP module sets this to `true` [`APPLE-FTP`] | **`true`** |
| `FSSupportedSchemes` | [String] | Case-insensitive URL schemes our generic-URL implementation accepts [`SDK/Headers/FSResource.h` (FSGenericURLResource comment)]. Apple FTP: `["ftp"]` [`APPLE-FTP`] | e.g. `["fdgdrive","fddropbox","fdsftp"]` (our own names) |
| `FSSupportsServerURLs` | Bool | Builds a private `FSServerURLResource` [fskit_support.m]. **Not public API (UNVERIFIED for third parties)** | `false` |
| `FSActivateOptionSyntax` | Dict `{shortOptions: getopt string}` | Parses `mount` options. **If it is missing, mount fails with "does not support operation mount"** [fskit_support.m per https://developer.apple.com/forums/thread/808246 and the agent's reading of the source]. Template default `g:m:o:u:`; Apple FTP uses `o:` [`TEMPLATE`, `APPLE-FTP`] | `{shortOptions: "o:"}` |
| `FSCheckOptionSyntax` / `FSFormatOptionSyntax` | Dict | fsck / newfs option syntax. Only meaningful for block or path resources [`man fsck_fskit(8)`, `man newfs_fskit(8)`]. Template defaults `nqy` / `v` [`TEMPLATE`] | keep the template defaults |
| `FSPersonalities` | Dict | Legacy `.fs`-bundle style personality → `{FSName, FSfileObjectsAreCaseSensitive, …}` [`TEMPLATE`; `APPLE-EXFAT`]. `FSStatFSResult.fileSystemSubType` should match a personality's `FSSubType` if present [`SDK/Headers/FSVolume.h:358-361`]. Apple FTP leaves it empty [`APPLE-FTP`] | `{}` or a single personality |
| `FSMediaTypes` | Dict | Partition-type matching for DiskArbitration probing (block devices only) [`APPLE-EXFAT`, `APPLE-MSDOS`; DASupport.m] | `{}` |
| `FSVolumeAlwaysIgnoreOwnership` | Bool | Present in Apple's exFAT module [`APPLE-EXFAT`]. Meaning is **UNVERIFIED**; it presumably maps to `noowners`. FSKit mounts show `noowners` in practice [https://developer.apple.com/forums/thread/816899; https://github.com/debox-network/FSKitBridge] | not needed |

**Precedence trap:** mount(8) checks the `FSSupports*` flags in this order and uses the first one that is true:
Block → PathURLs → GenericURLResources → ServerURLs [fskit_support.m; confirmed in practice at
https://github.com/antimatter-studios/diskjockey/issues/165]. **Set exactly one flag to true.**

Generic-URL resources skip probing. mount(8) calls `probeResource` only for block or path resources, then goes
straight to `loadResource` [fskit_support.m, per the research agent's reading. **UNVERIFIED** by us at runtime].

---

## 3. `FSUnaryFileSystem` vs `FSFileSystem`

- **Only `FSUnaryFileSystem` is usable.**
  - `FSFileSystem` is declared `FSKIT_API_UNAVAILABLE_V1` [`SDK/Headers/FSFileSystem.h`], which expands to
    `API_UNAVAILABLE(macos, ios, visionos …)` [`SDK/Headers/FSKitDefines.h`].
  - Its Swift entry protocol `FileSystemExtension` is `@available(macOS, unavailable)` [`SWIFTIF`].
  - The usable entry protocol is `UnaryFileSystemExtension`, whose `fileSystem` must be `FSUnaryFileSystem &
    FSUnaryFileSystemOperations` [`SWIFTIF`].
  - Apple: "The current version of FSKit supports only `FSUnaryFileSystem`"
    [https://developer.apple.com/documentation/fskit].
- **Unary means one resource, one container and one volume.** An `FSVolume` doc comment says a unary file system
  "by definition provides only one volume, while an `FSFileSystem` supports multiple volumes"
  [`SDK/Headers/FSVolume.h:218-219`]. For a unary file system the container ID equals the volume ID
  [`SDK/Headers/FSContainer.h:104-111`].
  - **Design consequence:** each mounted cloud account is its own resource, and so its own mount. That fits a
    "one volume per account" model.
- **`FSUnaryFileSystemOperations`** has three required methods and one optional
  [`SDK/Headers/FSUnaryFileSystem.h`]:
  - `probeResource(resource:replyHandler:)` returns an `FSProbeResult` (`notRecognized`, `recognized`,
    `usableButLimited` or `usable`) [`SDK/Headers/FSResource.h` (`FSMatchResult`, `FSProbeResult`)].
  - `loadResource(resource:options:replyHandler:)` returns the `FSVolume`.
  - `unloadResource(resource:options:replyHandler:)`
  - optional `didFinishLoading`
- **Container state:** `FSFileSystemBase.containerStatus` moves through `notReady` → `ready` → `active`, with a
  `blocked` side-state [`SDK/Headers/FSFileSystemBase.h` diagram; `SDK/Headers/FSContainer.h`].
  - `blocked` exists for "potentially-recoverable" errors such as a wrong password.
  - Suggested errors: `EAGAIN`/`ENOTCONN` for not ready, `ENEEDAUTH` for authentication needed, `EAUTH` for
    authentication failed [`SDK/Headers/FSContainer.h:30-48`].
  - **Design consequence:** an expired OAuth token or a dropped SFTP session maps naturally to `blocked` plus
    `ENEEDAUTH`/`EAUTH`. How Finder or mount surfaces `blocked` to the user is **UNVERIFIED**.

---

## 4. FSVolume and its operation protocols (macOS 15.4 – 26.x API, which is what SDK 26.5 has)

Subclass `FSVolume(volumeID:volumeName:)` and conform to the protocols below [`SDK/Headers/FSVolume.h:216-244`].
Every method is a reply-handler call. Each also has a Swift `async` form ("For an async Swift implementation, there's
no reply handler; simply return …") [`SDK/Headers/FSVolume.h`, e.g. lines 422, 456, 498].

### 4.1 Required: `FSVolume.Operations` (+ `FSVolume.PathConfOperations`)

All from `SDK/Headers/FSVolume.h:377-711` unless noted.

| Area | Methods / properties | Notes |
|---|---|---|
| Capabilities | `supportedVolumeCapabilities` (`FSVolume.SupportedCapabilities`), `volumeStatistics` (`FSStatFSResult`) | Capabilities cover symlinks, hard links, `caseFormat`, `supportsHiddenFiles`, `doesNotSupportVolumeSizes`, `supportsFastStatFS`, `supports64BitObjectIDs` and more [`:125-214`]. `FSStatFSResult` maps to `statfs(2)` [`:315-375`]. KhaosT notes Finder needs certain attributes set before it will show the volume [https://github.com/KhaosT/FSKitSample commit "Implement additional attributes so volume appears in Finder"] |
| PathConf | `maximumLinkCount`, `maximumNameLength`, `restrictsOwnershipChanges`, `truncatesLongNames`, optional `maximumXattrSize(InBits)` / `maximumFileSize(InBits)` | `-1` = no limit [`:246-313`] |
| Life cycle | `activate(options:)` → root `FSItem`; `mount(options:)`; `unmount()`; `synchronize(flags:)`; `deactivate(options:)` | Order: activate → mount → … → unmount → deactivate. FSKit caches the root item for the volume's lifetime [`:677-709`, `:415-445`]. Do no I/O in `deactivate` [`:698`] |
| Lookup | `lookupItem(named:inDirectory:)` → `(FSItem, FSFileName)` | Missing name → `ENOENT`. The returned name may differ from the request (case or Unicode normalization) [`:489-504`] |
| Enumerate | `enumerateDirectory(_:startingAt:verifier:attributes:packer:)` → verifier | Cookie/verifier paging with `FSDirectoryEntryPacker.packEntry(name:itemType:itemID:nextCookie:attributes:)`. Pack `.`/`..` **only** when `attributes == nil`. A bad cookie → `FSError.Code.invalidDirectoryCookie` [`:79-109`, `:647-675`; `SDK/Headers/FSKitError.h`] |
| Attributes | `attributes(_:of:)`, `setAttributes(_:on:)` | Fill only the `wantedAttributes`. Set `consumedAttributes` for what you applied. Unsupported attributes are not an error [`:447-487`; `SDK/Headers/FSItem.h:182-221`] |
| Create | `createItem(named:type:inDirectory:attributes:)` (file or directory), `createSymbolicLink(…)`, `createLink(…)` (hard link) | `EEXIST`, `EMLINK`, `ENOTSUP` as appropriate [`:528-583`] |
| Remove | `removeItem(_:named:fromDirectory:)` | Remove only the *name*. Free the object in `reclaimItem` [`:585-599`] |
| Rename | `renameItem(_:inDirectory:named:to:inDirectory:overItem:)` | The header spells out the algorithm (`ENOTEMPTY` etc.) [`:601-645`] |
| Symlink read | `readSymbolicLink(_:)` | [`:519-526`] |
| Reclaim | `reclaimItem(_:)` | FSKit guarantees a reclaim for every `FSItem` once the kernel drops it. This is the vnode-recycle equivalent [`:506-517`] |
| Optional | `enableOpenUnlinkEmulation` (macOS 26.0), `requestedMountOptions` = `.readOnly` (**macOS 26.4**) | [`:395-411`; `SDK/Headers/FSKitDefines.h` (V2 = 26.0, V2_4 = 26.4)] |

### 4.2 Optional protocols

Each optional protocol has an `…Inhibited` property that FSKit reads once, after `loadResource`, so you can switch
it off per volume [`SDK/Headers/FSVolume.h:732-736`, `:819-823`, etc.].

| Protocol | Methods | Notes | FlashDrive relevance |
|---|---|---|---|
| `FSVolume.ReadWriteOperations` | `read(from:at:length:into:)`, `write(contents:to:at:)` | The read fills an `FSMutableFileDataBuffer`, a "zero-copy" uio-like buffer. Reading past EOF → 0 bytes, not an error. A full volume → `ENOSPC` [`SDK/Headers/FSVolume.h:850-897`; `SDK/Headers/FSMutableFileDataBuffer.h`]. **This is the only data path for a network volume** (see KOIO below) | Core. Fetch on read, upload on write/close |
| `FSVolume.OpenCloseOperations` | `openItem(_:modes:)`, `closeItem(_:modes:)` | The final close comes after all mmaps are released [`:806-848`] | Use to hydrate on open and flush or upload on last close (cloudmount does this [https://github.com/ebreen/cloudmount]) |
| `FSVolume.XattrOperations` | `xattr(named:of:)`, `setXattr(named:to:on:policy:)`, `xattrs(of:)`, optional `supportedXattrNames(for:)` ("limited" xattr mode) | [`:713-791`]. Without xattr support, Finder tags are lost [https://cryptomator.org/blog/2026/10/30/beta-document-provider-fskit/] | Phase 2. Could map Finder tags locally |
| `FSVolume.AccessCheckOperations` | `checkAccess(to:requestedAccess:)` | [`:938-963`] | Optional |
| `FSVolume.RenameOperations` | `setVolumeName(_:)` | Renames the *volume* [`:965-987`] | Optional |
| `FSVolume.PreallocateOperations` | `preallocateSpace(for:at:length:flags:)` | [`:989-1043`] | Not needed |
| `FSVolume.ItemDeactivation` | `itemDeactivationPolicy`, `deactivateItem(_:)` | Equivalent to `VNOP_INACTIVE`. The call blocks the kernel, so use the narrowest policy [`:1045-1097`] | Possibly, to release cached file handles |
| `FSVolumeKernelOffloadedIOOperations` (KOIO) | `blockmapFile`, `completeIO`, extent-supplying `createFile`/`lookupItem`, optional `preallocateSpace` | **Block devices only.** The module hands the kernel extents on an `FSBlockDeviceResource`, and the kernel does the I/O [`SDK/Headers/FSVolumeExtent.h:8-16`, `:97-102` (packer takes an `FSBlockDeviceResource`)]. DTS: "you can't use it without a dev node" [**DTS** https://developer.apple.com/forums/thread/799283]. Exists since 15.4 and is deprecated in 27 in favour of `KernelOffloadedIOHandler` [https://developer.apple.com/documentation/fskit/fsvolumekerneloffloadediooperations] | **Not usable** for cloud storage |
| `FSManageableResourceMaintenanceOperations` | `startCheck(task:options:)`, `startFormat(task:options:)` | Required for block-device file systems. DiskArbitration won't mount until the check passes [`SDK/Headers/FSResource.h` (FSBlockDeviceResource doc + protocol)] | Not needed |

**Performance warning.** DTS, Sep 2025: "We haven't done much to optimize the FSVolumeReadWriteOperations path, so
its current performance is not great" [**DTS** https://developer.apple.com/forums/thread/799283].

- One developer measured 100–150% CPU under FSKit against about 40% under macFUSE [same thread].
- Cryptomator: large files are fast, many small files are noticeably slower
  [https://cryptomator.org/blog/2026/10/30/beta-document-provider-fskit/].

---

## 5. FSResource kinds — which fit a network-backed volume

`man fsck_fskit(8)` and `man newfs_fskit(8)` describe three resource categories: Block Device, Path URL and Generic
URL. The classes are in `SDK/Headers/FSResource.h`.

| Class | Since | What it is | Fit for FlashDrive |
|---|---|---|---|
| `FSBlockDeviceResource` | 15.4 | A disk partition (BSD name). Read, write and metadata I/O through the kernel buffer cache. Only `fskitd` creates non-proxy instances [`FSResource.h`] | ✘ Cloud data is not a block device. Faking a disk image (KhaosT, FSKitBridge use `hdiutil` dummy disks [https://github.com/KhaosT/FSKitSample; https://github.com/debox-network/FSKitBridge]) is a hack |
| `FSPathURLResource` | **26.0** | A `file://` path, optionally security-scoped, "transported intact from a client application to your extension" [`FSResource.h`] | △ Workable: mount a host-owned *config directory* and read account settings from it. GHFS (GitHub) and opendal-yinyang (S3) do this [https://github.com/indragiek/GHFS/blob/main/FSKIT.md; https://github.com/apache/opendal-yinyang/tree/main/platforms/macos] |
| `FSGenericURLResource` | **26.0** | "A completely abstract resource … a single URL … some sort of network address for a remote file system. FSKit leaves interpretation of the URL … entirely up to your implementation" [`FSResource.h`] | **✔ Best fit.** Apple's FTP module [`APPLE-FTP`] and sshfs-fskit [https://github.com/joelmsmith/sshfs-fskit] use it |

- Generic and path URL resources need macOS 26 or later. Apple: these mounts "require system infrastructure that
  isn't present in macOS 15" [**DTS** https://developer.apple.com/forums/thread/831330].
- **So FlashDrive's minimum OS is macOS 26.0.** 26.4 or later is needed for `requestedMountOptions` (§4.1). 27 is
  needed for the cache-coherency and mount APIs (§10).

---

## 6. How a mount is triggered

| Route | Works for | Details |
|---|---|---|
| `/sbin/mount -F -t <FSShortName> <resource> <dir>` | All resource kinds | mount(8): "`-F` Forces the file system type be considered as an FSModule delivered using FSKit" [`man mount(8)` lines 37-38]. The resource argument is a BSD name, a path, or a URL string, depending on the `FSSupports*` flag (§2.2). Always pass `-F`. Apple staff say it is only needed when a kext with the same name exists [**DTS** https://developer.apple.com/forums/thread/786270], but GHFS found it mandatory on 26.4 [https://github.com/indragiek/GHFS/blob/main/FSKIT.md] |
| DiskArbitration automount | Block devices only | Needs `FSSupportsBlockResources`, `FSMediaTypes`, `FSPersonalities`, a passing `startCheck`, and a `.usable` probe [DASupport.m; https://developer.apple.com/forums/thread/786270]. DTS: "block storage devices are the only reason DiskArbitration exists at all" [**DTS** https://developer.apple.com/forums/thread/799283]. Irrelevant to us |
| `FSClient.mountSingleVolume(resource:bundleID:options:)` | URL resources (inferred) | **macOS 27.0+ only.** Mounts under `/Volumes/` and needs `com.apple.developer.fskit.mount` [https://developer.apple.com/documentation/fskit/fsclient/mountsinglevolume(resource:bundleid:options:completionhandler:)]. **Not in our SDK 26.5** (`grep mountSingleVolume` over `SDK/Headers` + `SWIFTIF` → no match). Whether the mount entitlement is free, paid or approval-only is **UNVERIFIED** |
| `FSClient` on macOS 15.4–26.x | — | Only `fetchInstalledExtensions` → `[FSModuleIdentity]` (`bundleIdentifier`, `url`, `isEnabled`). No mount call [`SDK/Headers/FSClient.h`; `SDK/Headers/FSModuleIdentity.h`] |

Practical details for the `mount` route:

- **Run it as the user, not with sudo.** mount(8) drops back to `$SUDO_UID` so that fskitd finds modules as the real
  user [fskit_support.m per https://developer.apple.com/forums/thread/798328].
- A user-owned mount point works, for example `mount -t my_ngpc ngpc://login ~/my_ngpc` →
  `… (my_ngpc, noowners, noatime, fskit, mounted by …)` [https://developer.apple.com/forums/thread/816899].
- DTS on shelling out: "There's nothing particularly 'wrong' about doing the same thing by calling '/sbin/mount'
  yourself" [**DTS** https://developer.apple.com/forums/thread/799283].
- A **sandboxed** host app cannot easily exec `/sbin/mount` [same thread].
  - GHFS ships an **unsandboxed**, Developer-ID-notarized host app for this reason
    [https://github.com/indragiek/GHFS (GHFS.entitlements has no app-sandbox key; README)].
  - So does sshfs-fskit, with an unsandboxed CLI [https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md].
- Unmount with `umount <dir>`. `diskutil unmount` fails on FSKit volumes
  [https://github.com/antimatter-studios/diskjockey/pull/314].
  - Volumes without a `/dev/disk` don't appear in `diskutil` at all [**DTS** https://developer.apple.com/forums/thread/816899].
- **Passing configuration to the module** (account ID, options): reports conflict.
  - `FSTaskOptions.taskOptions` is the argv-like option array [`SDK/Headers/FSTaskOptions.h`].
  - The `mount(options:)` header says "There are no defined options currently" [`SDK/Headers/FSVolume.h:421`].
  - GHFS found that `-o` path options did not work [https://github.com/indragiek/GHFS/blob/main/FSKIT.md].
  - sshfs-fskit found that `-o` options arrive only at `activate`, after `loadResource`
    [https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md].
  - **Safest approach: put everything the module needs at load time into the resource URL**, for example
    `fdgdrive://<opaque-account-id>`. Never put tokens in the URL.
- **Finder sidebar:** Finder may hide volumes mounted inside the home folder [**DTS**
  https://developer.apple.com/forums/thread/816899]. `-o nobrowse` is currently ignored [**DTS**
  https://developer.apple.com/forums/thread/820931]. Choosing the mount location is an open design question.

---

## 7. Item identity and attribute-caching rules

- **`FSItem` is the user-space twin of a kernel vnode.** It is "a mostly opaque object, which your file system
  implementation defines as needed. For every FSKit vnode in the kernel, the FSModule hosting the volume has an
  instantiated FSItem" [`SDK/Headers/FSItem.h:92-111`]. We subclass it and keep our own state, such as the cloud file
  ID and cached metadata.
- **Item IDs** (`FSItem.Identifier`, UInt64) are fixed: `0` invalid, `1` parent-of-root, `2` root directory
  [`SDK/Headers/FSItem.h:78-90`]. Everything else is ours, "typically an inode number" [`SDK/Headers/FSVolume.h:97`].
  - **Design consequence:** cloud IDs (Drive file IDs, Dropbox IDs, SFTP paths) need a stable, persistent mapping to
    64-bit numbers. `supportsPersistentObjectIDs` and `supports64BitObjectIDs` describe what we promise
    [`SDK/Headers/FSVolume.h:130-131`, `:185-186`].
- **Life cycle:** FSKit issues exactly one `reclaimItem` per `FSItem` once upper layers drop it
  [`SDK/Headers/FSVolume.h:506-517`]. A removed item stays alive until its reclaim [`:585-588`].
- **Volume and container identity:** `FSEntityIdentifier` is a UUID plus an optional 8-byte qualifier, "in cases in
  which a file server can receive multiple connections from the same client, which differ by user credentials"
  [`SDK/Headers/FSEntityIdentifier.h`; `SDK/Headers/FSVolume.h:66-77`; `SDK/Headers/FSContainer.h:93-113`].
  - **Design consequence:** use a stable UUID per cloud account (or server+user), so remounts keep the same identity.
- **Attribute snapshots and ordering:** "FSKit internally maintains a unique sequence number for each set of
  attributes to determine the most up-to-date set … all attributes of a given `FSItemAttributes` object should be
  populated within the same synchronization context" [`SDK/Headers/FSItem.h:115-121`].
  - Fill only what `wantedAttributes` asks for, and test validity with `isValid(_:)` [`SDK/Headers/FSItem.h:96-106`,
    `:175-178`, `:205-221`].
  - For file systems without hard links, set `linkCount = 1` for files and symlinks
    [`SDK/Headers/FSVolume.h:449`].
- **Directory change detection is the module's job.** The enumerate verifier is opaque to FSKit. It is "a tool to
  detect whether the directory contents changed since the last call" [`SDK/Headers/FSVolume.h:29-37`, `:647-675`].
- **There is no change-notification or cache-invalidation call in SDK 26.5.** A grep of every header for
  invalidate/notify/cache finds only `FSItemAttributes.invalidateAllProperties()`, which clears a local attribute
  object, and buffer-cache metadata calls for block devices [`grep -i -E 'invalidat|notif|cache' SDK/Headers/*.h`].
  - So on macOS 26 the kernel's name and attribute caches can go stale after remote changes, and we cannot push an
    invalidation. How long the kernel caches attributes in that case is **UNVERIFIED**.
- **macOS 27 changes this.**
  - `FSVolume.DataCacheHandler` lets the module negotiate kernel data caching (noCache / readCache / writeThrough /
    writeBack) and trigger invalidation [https://developer.apple.com/documentation/fskit/fsvolume/datacachehandler].
  - Apple staff describe it as "a generalized form of 'leasing'" for network file systems [**DTS**
    https://developer.apple.com/forums/thread/831417].
  - Known bugs on 27:
    - invalidating the volume **root** fails with `kIOReturnBadArgument` [https://developer.apple.com/forums/thread/842736;
      https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md];
    - negative lookups were cached permanently until 27.2 [https://developer.apple.com/forums/thread/842736].

---

## 8. Threading and async model

- **The API is callback-based with Swift `async` overlays.** Every volume method takes a `replyHandler`. In Swift you
  may implement the `async` form, and then you "simply return normally" or throw [`SDK/Headers/FSVolume.h`, e.g.
  `:422`, `:456`, `:498`]. The swiftinterface adds `async throws` overloads for `FSBlockDeviceResource` read/write
  [`SWIFTIF`].
- **Concurrency is not documented.** The headers make no promise that calls are serialized. We should assume FSKit
  calls us concurrently, from arbitrary queues, and protect our own state.
  - Indirect evidence: `FSItemAttributes` "properties have no explicit thread safety provisions, since the operations
    that either get or set these properties enforce thread safety" [`SDK/Headers/FSItem.h:98`]. The
    sequence-number rule in §7 also implies parallel attribute traffic.
  - This is **UNVERIFIED** in Apple docs.
- **Sendability:**
  - `FSTask` is `NS_SWIFT_SENDABLE` [`SDK/Headers/FSTask.h:15`].
  - `FSEntityIdentifier` is `@unchecked Sendable` [`SWIFTIF`].
  - Most other types (`FSItem`, `FSVolume`, `FSFileName`) are plain `NSObject` subclasses with no Sendable
    annotation [`SDK/Headers/*.h`].
  - In Swift 6 language mode we should expect to need `@preconcurrency import FSKit` or `@unchecked Sendable`
    wrappers. **UNVERIFIED** until the spike builds.
- **Long-running work and cancellation:**
  - `FSTask` carries progress, logging and completion for long operations (`startCheck`, `startFormat`).
  - `cancellationHandler` was added in macOS 26 [`SDK/Headers/FSTask.h:12-125`].
- **Latency limits:**
  - fskitd reportedly kills a module that takes more than about 10 s to launch
    [https://github.com/madsmtm/objc2/blob/main/examples/fskit/README.md] (**UNVERIFIED** by Apple).
  - A hung volume call leaves calling processes stuck, with no timeout [https://developer.apple.com/forums/thread/831396].
  - **Design consequence:** every network call needs our own timeout, and must reply with an error (`ETIMEDOUT`,
    `ENOTCONN`) instead of hanging the kernel.

---

## 9. Error handling

- Reply with an `NSError`.
  - POSIX errors (`NSPOSIXErrorDomain`) are the norm: `ENOENT` (lookup), `EEXIST` (create), `ENOTEMPTY` (rename),
    `ENOSPC` (write), `EINVAL` (read-only attributes) [`SDK/Headers/FSVolume.h:466`, `:491`, `:530`, `:568-572`,
    `:616`, `:883`].
  - Helpers: `fs_errorForPOSIXError(_:)`, `fs_errorForMachError(_:)`, `fs_errorForCocoaError(_:)`
    [`SDK/Headers/FSKitFunctions.h`].
- FSKit's own domain is `FSKitErrorDomain` / `FSError.Code` [`SDK/Headers/FSKitError.h`]:
  - `moduleLoadFailed` 4500
  - `resourceUnrecognized` 4501
  - `resourceDamaged` 4502
  - `resourceUnusable` 4503
  - `statusOperationInProgress` 4504
  - `statusOperationPaused` 4505
  - `invalidDirectoryCookie` 4506
- For a read-only volume, writes should fail with `EROFS`. This is our choice and follows POSIX convention; FSKit does
  not prescribe it.
  - On 26.4+, also set `requestedMountOptions = .readOnly` [`SDK/Headers/FSVolume.h:59-64`, `:407-411`].
- Auth and connectivity failures belong in `containerStatus` (`blocked` + `ENEEDAUTH`/`EAUTH`, `notReady` +
  `ENOTCONN`) [`SDK/Headers/FSContainer.h:40-48`].
- **Known failure trap:** a failed `activate` can wedge that resource URL or mount point in fskitd until fskitd is
  killed [https://developer.apple.com/forums/thread/842736 (FB24419932);
  https://github.com/indragiek/GHFS/blob/main/FSKIT.md ("resource state is 5")]. Keep `activate` minimal, so it
  cannot fail on network problems.

---

## 10. Versions: what exists where

| macOS | FSKit milestone | Source |
|---|---|---|
| 15.0 | Announced in beta, then pulled from the release SDK | https://developer.apple.com/forums/thread/765424; https://github.com/macfuse/macfuse/issues/1025 |
| **15.4** | First shipping FSKit (`FSKIT_API_AVAILABILITY_V1`). Unary only, block resources, `*Operations` protocols, KOIO | `SDK/Headers/FSKitDefines.h`; `SWIFTIF` (`@available(macOS 15.4, *)`) |
| **26.0** | `FSGenericURLResource`, `FSPathURLResource` (`V2`), `enableOpenUnlinkEmulation`, `FSTask.cancellationHandler`. Apple's passthrough sample targets 26 | `SDK/Headers/FSKitDefines.h`; `SDK/Headers/FSResource.h`; `SDK/Headers/FSVolume.h:405`; `SDK/Headers/FSTask.h:125`; https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system |
| **26.4** | `FSVolume.MountOptions.readOnly` / `requestedMountOptions` (`V2_4`) | `SDK/Headers/FSKitDefines.h`; `SDK/Headers/FSVolume.h:59-64`, `:411` |
| 26.5 | fskitd stays in sync with LaunchServices more reliably | **DTS** https://developer.apple.com/forums/thread/831396 |
| **27.0** | New `FSVolume.Handler` family (`ReadWriteHandler`, `XattrHandler`, `DataCacheHandler`, …) deprecates `*Operations`. `FSContext` (caller uid/gid). `FSClient.mountSingleVolume`, `openFileSystemExtensionsSettings()`. Apple ships `com.apple.fskit.ftp` | https://developer.apple.com/documentation/updates/fskit; https://developer.apple.com/documentation/fskit/fsvolume/handler; `APPLE-FTP` (`LSMinimumSystemVersion` 27.0) |

- **No WWDC session about FSKit** exists for 2024, 2025 or 2026. The research agent searched the full session indexes
  (https://developer.apple.com/videos/wwdc2024/, …/wwdc2025/, …/wwdc2026/).
  - Apple ran a "File Systems Q&A" forum activity in June 2026 instead
    [https://developer.apple.com/forums/activities/1582080].
  - Claims of a WWDC FSKit session are **UNVERIFIED and probably false**.
- **Migration catch on 27:** one `FSVolume` subclass cannot conform to both `ReadWriteOperations` and
  `ReadWriteHandler`, because the selectors collide. The workaround is a shared base class with one thin subclass per
  OS version [**DTS** https://developer.apple.com/forums/thread/831376].
- **Our toolchain gap:** Xcode 26.5 only offers the 26.x API. Using the 27 APIs (`DataCacheHandler`,
  `mountSingleVolume`) needs Xcode 27.
  - Grep for `DataCacheHandler|setCacheState|mountSingleVolume` over `SDK/Headers` + `SWIFTIF` → no match.
  - Xcode 27's availability is **UNVERIFIED**. Apple's own modules on this Mac were built with `DTXcode 2700`
    [`APPLE-FTP` Info.plist].

---

## 11. Signing and distribution

| Topic | Finding | Source |
|---|---|---|
| Module entitlement | `com.apple.developer.fskit.fsmodule = true` on the extension. The template generates it. All of Apple's own modules carry it | `TEMPLATE/___PACKAGENAMEASIDENTIFIER___.entitlements`; `APPLE-FTP`/`APPLE-EXFAT`/`APPLE-MSDOS` entitlements; https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.fskit.fsmodule |
| Paid membership? | **Yes, a paid team is required.** Xcode's capability record `FSKIT_MODULE` has `validTeamTypes = [APPLE_DEVELOPER_ENTERPRISE_PROGRAM, APPLE_DEVELOPER_PROGRAM]`, with **no `XCODE_FREE_PROGRAM`**. By comparison, "App Groups" does list `XCODE_FREE_PROGRAM`. Apple's capability matrix: FSKit Module ✔ ADP / ✔ Developer ID / ✘ free "Apple Developer". DTS: "That's a restricted entitlement … To create that profile, you'll need to be a member of a paid team" | `PORTALCACHE` (entry `id: FSKIT_MODULE`); https://developer.apple.com/help/account/reference/supported-capabilities-macos; **DTS** https://developer.apple.com/forums/thread/817501 |
| Conflicting claim | GHFS's README says "the free tier is sufficient for local development". This conflicts with the three sources above, and we treat it as wrong for the fsmodule entitlement | https://github.com/indragiek/GHFS |
| Approval needed? | No separate request. `distributionApprovalRequired: false`, `canRequestFromPortal: false`, `isPublic: true`. It is a self-serve App ID capability for paid teams | `PORTALCACHE`; https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md |
| Distribution channels | Development, Ad hoc, **Developer ID**, App Store (`distributionTypes`). FSKit is "compatible with Mac App Store distribution" | `PORTALCACHE`; https://developer.apple.com/documentation/fskit |
| Without the entitlement | Reports conflict, so this is **UNVERIFIED**. DTS: the mount hangs (`fskitd: Hello FSClient! entitlement no`). objc2: ad-hoc signing works if you *omit* the entitlement. sshfs-fskit: an ad-hoc build loads, but cache control fails (`fsmodule_entitled 0`). Disabling SIP may bypass the check, but DTS advises against it and **we will not do it** | **DTS** https://developer.apple.com/forums/thread/817501; https://github.com/madsmtm/objc2/blob/main/examples/fskit/README.md; https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md |
| App Sandbox | Required in practice for the **extension**. The template sets `ENABLE_APP_SANDBOX = YES`, and every Apple module has `com.apple.security.app-sandbox`. A developer who removed it found the extension would not load. No Apple doc states the rule outright (**UNVERIFIED** as a formal rule) | `TEMPLATE/TemplateInfo.plist`; `APPLE-*` entitlements; https://developer.apple.com/forums/thread/808246 |
| Network | The extension needs `com.apple.security.network.client`. Apple's FTP module also has `network.server` (FTP active mode, presumably) | `APPLE-FTP` entitlements; https://github.com/indragiek/GHFS/blob/main/GHFSAppEx/GHFSAppEx.entitlements |
| Host app | Can be unsandboxed (Developer ID) so it can exec `/sbin/mount`. A sandboxed host cannot easily mount | https://developer.apple.com/forums/thread/799283; https://github.com/indragiek/GHFS |
| App Groups / Keychain sharing | **Reports conflict, so test early.** GHFS (26.4): "FSKit extensions cannot join App Groups" and cannot read the host's Keychain items. DiskJockey uses an App Group container successfully. Other workarounds: localhost TCP (FSKitBridge), or a launchd agent over XPC via a mach-lookup temporary exception (sshfs-fskit) | https://github.com/indragiek/GHFS/blob/main/FSKIT.md; https://github.com/antimatter-studios/diskjockey; https://github.com/debox-network/FSKitBridge; https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md |
| User enable step | System Settings → General → Login Items & Extensions → Extensions → "By Category" → File System Extensions (ⓘ) → toggle. Deep link used by GHFS: `x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.fskit.fsmodule`. macOS 27 API: `FSClient.shared.openFileSystemExtensionsSettings()`. Check state with `FSModuleIdentity.isEnabled` | https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system; https://github.com/indragiek/GHFS/blob/main/GHFS/Onboarding/OnboardingEnableExtensionStep.swift; https://developer.apple.com/documentation/fskit/fsclient/openfilesystemextensionssettings(); `SDK/Headers/FSModuleIdentity.h` |
| CLI enable | No supported way. `pluginkit` gives visibility only. Enablement is per user. The state file `~/Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist` is an implementation detail | **DTS** https://developer.apple.com/forums/thread/831843; **DTS** https://developer.apple.com/forums/thread/808594 |
| Listing modules | `pluginkit -m -v -p com.apple.fskit.fsmodule` lists registered modules (on this Mac: Apple's msdos/exfat/ftp, plus one third-party module) | local run, 2026-11-27 |
| Re-enable on rebuild | Ad-hoc ("Sign to Run Locally") builds must be re-enabled after each rebuild. DTS thinks proper signing avoids this. Use separate bundle IDs for dev and release builds. Stale copies in DerivedData or Archives can be picked up instead of `/Applications`; fix with `lsregister -f -R`, or `killall fskit_agent extensionkitservice` | **DTS** https://developer.apple.com/forums/thread/831843; **DTS** https://developer.apple.com/forums/thread/804432; https://github.com/indragiek/GHFS/blob/main/FSKIT.md |
| Minimum macOS | 15.4 for FSKit itself. **26.0 for URL resources, which makes it FlashDrive's floor.** 27.0 for cache coherency and the mount API | §10 |

---

## 12. Known bugs and limits (macOS 26 / 27)

Each item is cited. Most come from developers' reports to Apple in
https://developer.apple.com/forums/thread/842736 (macOS 27.0 betas), which is **[DTS]**-acknowledged.

**Data integrity and semantics**

- `fsync` / `F_FULLFSYNC` / `sync` never reach `synchronize()` on URL-backed volumes (FB24419870). Our durability
  must not rely on fsync, so upload on close or on a timer.
- No byte-range locks reach the module (FB24419974).
- No ACLs (FB24419979).
- `restrictsOwnershipChanges` is ignored (FB24419911).
- `RENAME_SWAP` destroys the destination (FB24419773).
- FIFOs are unsupported [https://github.com/debox-network/FSKitBridge].

**Caching**

- Negative lookups were cached permanently (FB24419825, fixed in 27.2 beta).
- The volume root cannot be invalidated (FB25077250) [same thread].
- There is no tree-change notification API (open question at https://developer.apple.com/forums/thread/832647).

**Performance**

- The read/write path is unoptimized [**DTS** https://developer.apple.com/forums/thread/799283].
- There is no "has xattrs" flag, so a cold `ls -l` of 500 entries costs about 2,000 round trips (FB24419964).

**Finder and Spotlight**

- `-o nobrowse` is ignored [**DTS** https://developer.apple.com/forums/thread/820931].
- Spotlight (`mds_stores`) hammers FSKit volumes. DTS suggests a `.metadata_never_index` file at the root [same
  thread].
- Finder may hide home-folder mounts from the sidebar [**DTS** https://developer.apple.com/forums/thread/816899].

**Robustness**

- A failed `activate` wedges the resource until fskitd restarts (FB24419932).
- Hung calls have no timeout [https://developer.apple.com/forums/thread/831396].
- A module process can linger after unmount [**DTS** https://developer.apple.com/forums/thread/837678].
- An extension crash can unmount the volume and expose the underlying directory
  [https://github.com/apache/opendal-yinyang/blob/main/platforms/macos/README.md].
- fskitd leaks mach ports per mount on 27.0.1 (FB25230024) [https://github.com/macfuse/macfuse/issues/1220].

**Registration**

- Intermittent "File system named X not found" / `extensionKit.errorDomain error 2` after rebuilds
  [**DTS** https://developer.apple.com/forums/thread/804432].
- A duplicate `FSShortName` means nothing gets spawned
  [https://github.com/madsmtm/objc2/blob/main/examples/fskit/README.md].
- One project could never get the System Settings toggle to stick on 26.2. Its notes suspect a provisioning
  profile without the entitlement, or missing option-syntax keys
  [https://github.com/ebreen/cloudmount/blob/main/.planning/debug/fskit-extension-toggle-bug.md].

**Privacy (TCC)**

- On first access you get the Local Network prompt (until it is allowed, connections fail with "No route to host")
  and a `SystemPolicyNetworkVolumes` consent prompt
  [https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md].
- Mounting on external volumes can fail with EPERM (27.2) [https://developer.apple.com/forums/thread/856011].

**Unconfirmed**

- mmap behaviour specific to FSKit: no report found (**UNVERIFIED**).

---

## 13. Open-source reference projects (permissive licences only)

Licences were checked against each repo's LICENSE file and the GitHub license API on 2026-11-27. These are
**references for understanding only.** Per `docs/CLEAN-ROOM.md`, our code is written from scratch.

| Project | Licence | What it shows |
|---|---|---|
| [joelmsmith/sshfs-fskit](https://github.com/joelmsmith/sshfs-fskit) | MIT ([LICENSE](https://github.com/joelmsmith/sshfs-fskit/blob/master/LICENSE)) | **The closest analogue.** A network (SFTP) volume using `FSGenericURLResource` with scheme `ssh`, on **macOS 27** `Handler`/`DataCacheHandler` APIs. Architecture: an unsandboxed CLI runs `mount -F`; the sandboxed appex reaches a `SMAppService` launchd helper over XPC to spawn `ssh`. Its [ARCHITECTURE.md](https://github.com/joelmsmith/sshfs-fskit/blob/master/docs/ARCHITECTURE.md) is a rich list of platform facts: signing, caching, and options arriving at `activate`. Early stage (0.1), 0 stars |
| [indragiek/GHFS](https://github.com/indragiek/GHFS) | MIT ([LICENSE.md](https://github.com/indragiek/GHFS/blob/main/LICENSE.md)) | A **shipped, notarized** read-only network file system (GitHub API) on macOS 26.4. Uses `FSPathURLResource` with a config directory as the mount source. Has an onboarding "enable the extension" flow (`FSClient` polling plus a settings deep link). [FSKIT.md](https://github.com/indragiek/GHFS/blob/main/FSKIT.md) has a long list of gotchas. About 420 stars |
| Apple, [Building a passthrough file system](https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system) | MIT-text sample licence, © 2026 Apple (`LICENSE.txt` in the sample zip) | Apple's canonical sample for macOS 26 / Xcode 26. `FSPathURLResource` passthrough to a local directory. Shows ReadWrite, OpenClose, Rename and Preallocate operations, and the exact enable-in-Settings steps |
| [KhaosT/FSKitSample](https://github.com/KhaosT/FSKitSample) | Apache-2.0 ([LICENSE](https://github.com/KhaosT/FSKitSample/blob/main/LICENSE)) | The smallest complete skeleton: an in-memory file system with all core protocols in about 450 lines, on macOS 15.4. Block resource on an `hdiutil` dummy disk. Shows which statfs and capability values make Finder show the volume |
| [debox-network/FSKitBridge](https://github.com/debox-network/FSKitBridge) (+ [fskit-rs](https://github.com/debox-network/fskit-rs)) | Apache-2.0 OR MIT ([LICENSE-APACHE](https://github.com/debox-network/FSKitBridge/blob/main/LICENSE-APACHE), [LICENSE-MIT](https://github.com/debox-network/FSKitBridge/blob/main/LICENSE-MIT)) | The widest protocol coverage (all nine volume protocols). Forwards every operation over localhost TCP/protobuf to an out-of-process backend, which sidesteps the App Group question. Points to a pjdfstest port for conformance testing |

Also seen:

- [ebreen/cloudmount](https://github.com/ebreen/cloudmount) (MIT, Backblaze B2, `FSGenericURLResource`). Its own
  notes say the extension never enabled, so it is a cautionary example.
- [apache/opendal-yinyang `platforms/macos`](https://github.com/apache/opendal-yinyang/tree/main/platforms/macos)
  (Apache-2.0, an S3 prototype on macOS 27).

Excluded:

- macFUSE: custom licence that bans bundling with commercial software, and closed-source parts
  [https://github.com/macfuse/macfuse/blob/master/LICENSE.txt].
- FUSE-T: commercial use requires a paid licence [https://github.com/macos-fuse-t/fuse-t/blob/main/License.txt].
- GPL/LGPL/MPL projects and repos with no licence.

---

## 14. Spike plan: "hello volume"

**Goal:** prove on this Mac (macOS 27.0, Xcode 26.5, Swift 6) that we can build, sign, enable and mount our own
FSKit module that serves a small **in-memory, read-only** tree in Finder. No cloud code, no network.

**Precondition, a decision for the human: an Apple Developer Program membership** (paid; US$99 per year per https://developer.apple.com/support/compare-memberships/, price not re-checked today, so **UNVERIFIED**).
Without one we cannot provision `com.apple.developer.fskit.fsmodule` (§11). This Mac has no signing identities yet,
so an Apple ID must be added in Xcode → Settings → Accounts first.

The plan includes a zero-cost step 0 that tests the ad-hoc path first. The ad-hoc path is UNVERIFIED (§11) and may
not work.

### 14.1 Targets

| Target | Type | Bundle ID (ours, placeholder) | Purpose |
|---|---|---|---|
| `FlashDriveHello` | macOS App (SwiftUI) | `app.flashdrive.dev.hello` | Host app and container for the extension. Shows whether the module is installed and enabled (`FSClient.shared.installedExtensions` → `isEnabled`) [`SDK/Headers/FSClient.h`, `FSModuleIdentity.h`]. Has a button that opens the settings deep link (§11) and a button that runs `/sbin/mount -F …` via `Process`. **Not sandboxed** (Developer ID style), so it can exec `/sbin/mount` (§6) |
| `FlashDriveHelloFS` | **File System Extension** (Xcode template, ExtensionKit), embedded in `Contents/Extensions/` | `app.flashdrive.dev.hello.fs` | The FSKit module |

- Use a **dev-only bundle ID namespace** (`…dev…`), so dev and release builds never collide in LaunchServices
  [**DTS** https://developer.apple.com/forums/thread/804432].
- Swift language mode 6. Deployment target: macOS 26.4 (needed for `requestedMountOptions`; §4.1).

### 14.2 Extension Info.plist (`EXAppExtensionAttributes`)

```xml
<key>EXAppExtensionAttributes</key>
<dict>
    <key>EXExtensionPointIdentifier</key><string>com.apple.fskit.fsmodule</string>
    <key>FSShortName</key><string>fdhello</string>            <!-- ≤15 chars, unique -->
    <key>FSSupportsGenericURLResources</key><true/>
    <key>FSSupportedSchemes</key><array><string>fdhello</string></array>
    <key>FSSupportsBlockResources</key><false/>
    <key>FSSupportsPathURLs</key><false/>
    <key>FSSupportsServerURLs</key><false/>
    <key>FSRequiresSecurityScopedPathURLResources</key><false/>
    <key>FSActivateOptionSyntax</key><dict><key>shortOptions</key><string>o:</string></dict>
    <key>FSCheckOptionSyntax</key><dict><key>shortOptions</key><string>nqy</string></dict>
    <key>FSFormatOptionSyntax</key><dict><key>shortOptions</key><string>v</string></dict>
    <key>FSMediaTypes</key><dict/>
    <key>FSPersonalities</key><dict/>
</dict>
```

This is modelled on the key set of the Xcode template and Apple's own `com.apple.fskit.ftp` module
[`TEMPLATE/TemplateInfo.plist`; `APPLE-FTP`]. The values are ours.

### 14.3 Entitlements

| Target | Entitlements | Source |
|---|---|---|
| Extension | `com.apple.developer.fskit.fsmodule = true`, `com.apple.security.app-sandbox = true` (no network for the hello spike; add `com.apple.security.network.client` for real backends) | `TEMPLATE` entitlements; `APPLE-EXFAT` (minimal set); `APPLE-FTP` (network) |
| Host app | none, and no App Sandbox (Hardened Runtime on for later notarization) | §6, §11 |

### 14.4 What the module implements

All of this is our own code, written for the spike.

- `UnaryFileSystemExtension` entry → `FSUnaryFileSystem & FSUnaryFileSystemOperations` [`SWIFTIF`; `TEMPLATE`]
  - `probeResource`: `.usable(name: "Hello", containerID: <fixed UUID>)`. Probing may be skipped for generic URLs
    (§2.2).
  - `loadResource`: accept only an `FSGenericURLResource` with scheme `fdhello`, and return the volume. Set
    `containerStatus = .ready`.
  - `unloadResource`: no-op.
- `HelloVolume: FSVolume, FSVolume.Operations, FSVolume.PathConfOperations, FSVolume.ReadWriteOperations`
  [`SDK/Headers/FSVolume.h`]:
  - Tree: `/hello.txt` ("Hello from FlashDrive\n") and `/docs/readme.txt`. Item IDs 2 (root), 3, 4, 5 (§7).
  - `activate` → root item. `mount`/`unmount`/`synchronize`/`deactivate` succeed.
  - `lookupItem`, `enumerateDirectory` (cookie = index; `.`/`..` only when `attributes == nil`), `attributes(_:of:)`
    (type, mode 0o444/0o555, linkCount 1, size, fileID, parentID, times), `read(from:at:length:into:)`.
  - Every mutating call (`createItem`, `removeItem`, `renameItem`, `setAttributes`, `write`, symlink, link) fails with
    `EROFS`. Set `requestedMountOptions = .readOnly` (26.4+).
  - `supportedVolumeCapabilities`: case-insensitive, case-preserving. `volumeStatistics`:
    `FSStatFSResult(fileSystemTypeName: "fdhello")` with small fixed sizes [`SDK/Headers/FSVolume.h:315-375`].
- **No** OpenClose, Xattr, KOIO or maintenance protocols in the spike.

### 14.5 Steps and pass criteria

0. **Free attempt: ad-hoc signing without the fsmodule entitlement.** Expected to fail or hang per DTS; if it works,
   it changes the cost picture (§11). Record the result either way. Do **not** disable SIP.
1. Build with `xcodebuild -scheme FlashDriveHello -configuration Debug build` under the paid team. **Pass:** the build
   succeeds and `codesign -d --entitlements - <appex>` shows `com.apple.developer.fskit.fsmodule`.
2. Copy the app to `/Applications` (avoids stale DerivedData registrations; §11) and launch it once.
   **Pass:** `pluginkit -m -v -p com.apple.fskit.fsmodule` lists `app.flashdrive.dev.hello.fs`.
3. Enable the module in System Settings → … → File System Extensions. **Pass:** the host app shows `isEnabled == true`.
4. Mount: `mkdir -p ~/fd-hello && /sbin/mount -F -t fdhello fdhello://demo ~/fd-hello` (as the user, no sudo).
   **Pass:** `mount | grep fdhello` shows the volume with `fskit`.
5. Read: `ls -la ~/fd-hello`, `cat ~/fd-hello/hello.txt`, `ls ~/fd-hello/docs`. Then open it in Finder (Go → Go to
   Folder). **Pass:** the content matches and Finder lists the files.
6. Write rejection: `touch ~/fd-hello/x` → "Read-only file system". **Pass:** EROFS, no crash.
7. Unmount: `umount ~/fd-hello`. **Pass:** clean unmount, and a later remount works.
8. Logs: `log show --last 10m --predicate 'process == "fskitd" OR process == "fskit_agent"'`. Capture the output into
   `.re/` (never committed). The extension process name depends on the bundle.

**Spike output:** a short spike-results doc under `docs/research/` (number to be assigned by the manager; `04` is already taken by `04-cloud-apis.md`) with pass/fail for each step, the timings, and
every workaround needed.

**Out of scope:**

- macOS 27 `Handler`/`DataCacheHandler` APIs (they need Xcode 27; §10)
- `FSClient.mountSingleVolume`
- network access
- App Groups / Keychain experiments (next spike)

---

## 15. FSKit vs File Provider vs macFUSE, for FlashDrive

| | **FSKit module** | **File Provider** (`NSFileProviderReplicatedExtension`) | **macFUSE** |
|---|---|---|---|
| Looks like | A real volume at a mount point we pick, or `/Volumes` via the 27 API [§6] | Folder under `~/Library/CloudStorage/`, shown in the Finder sidebar [https://tidbits.com/2023/03/10/apples-file-provider-forces-mac-cloud-storage-changes/] | A real volume |
| Min macOS | 26.0 for URL resources (15.4 for block only) [§5, §10] | 11.0 [https://developer.apple.com/documentation/fileprovider/nsfileproviderreplicatedextension] | 12+ (kext) / 15.4+ (FSKit backend) [https://github.com/macfuse/macfuse; https://github.com/macfuse/macfuse/wiki/Getting-Started] |
| Hydration, offline, eviction | **We build it all** | **Built in**: dataless files, download on read, system eviction, content policies [https://developer.apple.com/videos/play/wwdc2021/10182/; https://developer.apple.com/documentation/fileprovider/nsfileprovidercontentpolicy] | We build it all |
| Kernel extension / Reduced Security | No | No | The kext backend needs Reduced Security on Apple silicon plus a reboot. The FSKit backend doesn't [https://github.com/macfuse/macfuse/wiki/Getting-Started; https://support.apple.com/guide/security/securely-extending-the-kernel-sec8e454101b/web] |
| Maturity | New; Apple says "not there yet" for network file systems; slow read/write path [**DTS** https://developer.apple.com/forums/thread/842736; **DTS** https://developer.apple.com/forums/thread/799283] | Mature; used by Dropbox, Google Drive and iCloud (**UNVERIFIED** per vendor) | Most mature and fastest (kext) |
| Licence / redistribution | Apple SDK, our own code | Apple SDK, our own code | Proprietary-ish licence: no bundling with commercial software without permission; parts closed source [https://github.com/macfuse/macfuse/blob/master/LICENSE.txt; https://github.com/macfuse/macfuse/wiki/Open-Source-Status] |
| Paid dev account | Required (§11) | **UNVERIFIED** (File Provider needs App Groups, which the free tier allows per `PORTALCACHE`, but its own entitlement was not checked) | Not for the user; we would depend on a third-party installer |
| Fit for FlashDrive | ✔ What the studied app uses. Real volume UX. Best long-term bet as Apple fills gaps (27: cache coherency, mount API) | △ Less work for sync and offline, but not a "volume" UX | ✘ Licence and kext friction |

**Recommendation:** go with FSKit and `FSGenericURLResource`, require macOS 26.4 or later, and plan to adopt the
macOS 27 `Handler` + `DataCacheHandler` APIs once Xcode 27 is available. Build our own fetch-on-read cache layer.
Run the §14 spike before committing.
