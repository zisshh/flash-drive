import Foundation
import Testing
@testable import FlashDriveCore

/// R4 (docs/REQUIREMENTS.md) on the built-in mode (route a), as it reads since research 12: `--vfs-cache-mode full`,
/// `--vfs-cache-max-age 30s`, `--vfs-read-ahead 2M`, `--buffer-size 0` (`MountCommandBuilder.nfsmount…`). What is
/// read, and up to 2 MiB beyond each place read, is kept for up to about a minute after the last read (5 s handle
/// grace, the 30 s age, up to one 30 s poll):
/// - reading a part of a large file keeps about that part plus the read-ahead, not the whole file;
/// - with nothing pressed, the cache is back to about zero within 90 s after the file is closed; this part read is
///   under the size limit, so only the age can give it back: this is the test that proves the age;
/// - reading a whole file keeps all of it while it is read, even above the cache size (the app says so); the size
///   limit then gives it back at the first poll after the grace, so that test proves the limit, not the age;
/// - a drained eject, and quitting, give it back at once;
/// - new folders and copied files still reach the backing folder (R2, R3).
/// Run with `scripts/integration.sh --filter MountReadCache` (it needs FLASHDRIVE_RCLONE).
@Suite("R4 the built-in mode keeps what is read for up to about a minute", .serialized)
struct MountReadCacheIntegrationTests {
    static let fileSize = 320 * 1024 * 1024
    /// Each part read: 8 MiB at the start and 8 MiB at 60 %.
    static let part = 8 * 1024 * 1024
    static let partOffsets = [0, fileSize / 10 * 6]
    /// The route's fixed read-ahead (`MountCommandBuilder.nfsmountReadAhead`): rclone fetches and keeps up to this
    /// much past each place read. Measured: exactly 2 MiB per place (20,484 KiB for two 8 MiB parts).
    static let readAheadKiB: Int64 = 2 * 1024
    /// rclone's own bookkeeping (folders, metadata files) after the data is gone: far below one part.
    static let nearZeroKiB: Int64 = 256
    /// The promise is "up to about a minute": the grace (5 s), the age (30 s), one cache poll (30 s), and a margin.
    static let givenBackWithin: Double = 90

    @Test(.requiresRclone) func readingPartsOfALargeFileKeepsAboutThosePartsThenGivesThemBackWithNothingPressed()
        async throws {
        try await MountRig.with("r4-part") { rig in
            let source = rig.backing.appending(path: "big.bin")
            try Self.makeFile(source, size: Self.fileSize)
            try await rig.mountAndWait()
            let args = try await Self.rcloneArguments(rig)
            for flag in ["--vfs-cache-mode full", "--vfs-cache-max-age 30s", "--vfs-read-ahead 2M", "--buffer-size 0",
                         "--vfs-cache-max-size 2G"] {
                #expect(args.contains(flag), "\(flag) missing: \(args)")
            }

            let cache = rig.paths.cacheDir
            let target = rig.point.appending(path: "big.bin")
            let handle = try FileHandle(forReadingFrom: target)
            var whileOpen: Int64 = 0
            do {
                for offset in Self.partOffsets {
                    let got = try Self.read(handle, offset: offset, count: Self.part)
                    #expect(got == (try Self.read(source, offset: offset, count: Self.part)), "bytes at \(offset)")
                }
                try await Task.sleep(for: .seconds(2))
                whileOpen = Self.allocatedKiB(cache)
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()
            let closedAt = Date()
            let readKiB = Int64(Self.partOffsets.count * Self.part / 1024)
            let back = await rig.eventually(within: Self.givenBackWithin) { Self.allocatedKiB(cache) <= Self.nearZeroKiB }
            let after = Date().timeIntervalSince(closedAt)
            print("R4 part: read \(readKiB) KiB of a \(Self.fileSize / 1024) KiB file; cache \(whileOpen) KiB while open; "
                  + "back to \(Self.allocatedKiB(cache)) KiB \(String(format: "%.1f", after)) s after closing")
            #expect(whileOpen >= readKiB * 3 / 4, "the parts read are kept after reading: \(whileOpen) KiB")
            let readAheadKiB = Int64(Self.partOffsets.count) * Self.readAheadKiB
            #expect(whileOpen <= readKiB + readAheadKiB + 1024,
                    "the parts read and 2 MiB beyond each, not more: \(whileOpen) KiB")
            #expect(whileOpen < Int64(Self.fileSize / 1024 / 4), "not the whole file: \(whileOpen) KiB")
            #expect(back, "cache still \(Self.allocatedKiB(cache)) KiB \(Self.givenBackWithin) s after closing")

            try await Self.foldersAndCopiesStillArrive(rig)
        }
    }

    /// The whole file is over the 64 MiB limit, so the first cache poll after the 5 s grace removes it for the limit
    /// (rclone logs `RemoveNotInUse (maxAge=0 …)`), well before the 30 s age could. This proves that the size limit
    /// gives a whole read back; it says nothing about the age (the part-read test above does).
    @Test(.requiresRclone) func readingAWholeFileKeepsItAboveTheLimitThenTheLimitGivesItBack() async throws {
        let lowLimit: (inout FlashDriveSettings) -> Void = { $0.cacheMaxSize = .mib(64) }
        try await MountRig.with("r4-whole", configure: lowLimit) { rig in
            let source = rig.backing.appending(path: "big.bin")
            try Self.makeFile(source, size: Self.fileSize)
            try await rig.mountAndWait()
            #expect(try await Self.rcloneArguments(rig).contains("--vfs-cache-max-size 64M"))

            let cache = rig.paths.cacheDir
            let handle = try FileHandle(forReadingFrom: rig.point.appending(path: "big.bin"))
            var total = 0, peak: Int64 = 0
            do {
                while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { total += data.count }
                peak = Self.allocatedKiB(cache)
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()
            let closedAt = Date()
            let back = await rig.eventually(within: Self.givenBackWithin) { Self.allocatedKiB(cache) <= Self.nearZeroKiB }
            let after = Date().timeIntervalSince(closedAt)
            print("R4 whole: read \(total) B with a 64 MiB limit; cache \(peak) KiB at the end of the read; given back "
                  + "by the limit, \(Self.allocatedKiB(cache)) KiB \(String(format: "%.1f", after)) s after closing")
            #expect(total == Self.fileSize)
            #expect(peak >= Int64(Self.fileSize / 1024) * 9 / 10, "a whole read keeps the whole file: \(peak) KiB")
            #expect(back, "cache still \(Self.allocatedKiB(cache)) KiB \(Self.givenBackWithin) s after closing")
        }
    }

    /// FlashDrive's own eject and quit (the composition, with its janitor), not rclone's age rule: the cache folders
    /// go a moment after rclone has stopped, which no age rule can do.
    @Test(.requiresRclone) func ejectAndQuitGiveWhatWasReadBackAtOnce() async throws {
        let rclone = try IntegrationGate.rclone()
        let scratch = try MountRig.scratchDirectory("r4-eject")
        var mountPoint: URL?
        do {
            try await Self.ejectAndQuit(rclone: rclone, scratch: scratch, mountPoint: &mountPoint)
        } catch {
            await CompositionEndToEndTests.leaveNothingBehind(scratch, mountPoint: mountPoint)
            throw error
        }
        await CompositionEndToEndTests.leaveNothingBehind(scratch, mountPoint: mountPoint)
    }

    static func ejectAndQuit(rclone: URL, scratch: URL, mountPoint: inout URL?) async throws {
        typealias E2E = CompositionEndToEndTests
        let home = scratch.appending(path: "home", directoryHint: .isDirectory)
        let backing = scratch.appending(path: "backing", directoryHint: .isDirectory)
        let mountRoot = scratch.appending(path: "mnt", directoryHint: .isDirectory)
        let files = FileManager.default
        for dir in [home, backing, mountRoot] { try files.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Self.makeFile(backing.appending(path: "big.bin"), size: 64 * 1024 * 1024)
        let (helper, secrets) = try E2E.passwordHelper(in: scratch)
        let fs = LocalFileSystem()
        let paths = AppPaths.standard(home: home)
        var chosen = FlashDriveSettings(mountRoot: mountRoot)
        chosen.allowNFSFallback = true
        chosen.rclonePathOverride = rclone
        try await SettingsStore(file: paths.settingsFile, fs: fs).save(chosen)
        let basics = CompositionBasics(home: home, runner: SystemProcessRunner(), fs: fs, clock: SystemClock(),
                                       secrets: secrets, helperExecutable: helper, detector: MountRig.NoFuseRuntime())
        let composition = FlashDriveComposition(basics: basics)
        do {
            await composition.start()
            _ = await E2E.state(of: composition, "environment detected", within: 20) { $0.environment.rclone != nil }
            var last: AuthProgress?
            for try await step in composition.addRemote(.local(displayName: "Local", path: backing)) { last = step }
            guard case .finished(let record) = last else {
                Issue.record("add did not finish: \(String(describing: last))")
                await composition.finalize()
                return
            }

            // Eject: read a part, then eject at once, well inside the 30 s age.
            let point = try await Self.mountAndReadAPart(composition, record, paths)
            mountPoint = point
            let report = try #require(CacheReportStore(paths: paths, fs: fs).read(record.id), "no cache report")
            let cacheFolders = [report.path, report.pathMeta].map { URL(fileURLWithPath: $0, isDirectory: true) }
            let beforeEject = Self.allocatedKiB(URL(fileURLWithPath: report.path, isDirectory: true))
            let ejected = Date()
            _ = await composition.perform(.eject(record.id))
            let down = await E2E.state(of: composition, "unmounted after a drained eject", within: 60) {
                if case .unmounted = $0.statuses[record.id]?.phase { true } else { false }
            }
            #expect(down != nil)
            let unmountedAfter = Date().timeIntervalSince(ejected)
            let given = await E2E.eventually(within: 10) { cacheFolders.allSatisfy { !files.fileExists(atPath: $0.path) } }
            let givenAfter = Date().timeIntervalSince(ejected)
            print("R4 eject: \(beforeEject) KiB cached before the eject; unmounted after "
                  + "\(String(format: "%.1f", unmountedAfter)) s; cache folders gone after \(String(format: "%.1f", givenAfter)) s")
            #expect(beforeEject >= 4 * 1024, "the part read was cached before the eject: \(beforeEject) KiB")
            #expect(given, "cache kept after a drained eject:\n\(E2E.cacheEvidence(paths, fs, record.id))")

            // Quit: mount again, read a part, then quit with nothing owed.
            _ = try await Self.mountAndReadAPart(composition, record, paths)
            let again = try #require(CacheReportStore(paths: paths, fs: fs).read(record.id))
            let beforeQuit = Self.allocatedKiB(URL(fileURLWithPath: again.path, isDirectory: true))
            #expect(await composition.evaluate() == .quitNow)
            let quit = Date()
            await composition.finalize()
            let quitAfter = Date().timeIntervalSince(quit)
            let gone = [again.path, again.pathMeta].allSatisfy { !files.fileExists(atPath: $0) }
            print("R4 quit: \(beforeQuit) KiB cached before quitting; quit took \(String(format: "%.1f", quitAfter)) s; "
                  + "cache folders gone when it returned: \(gone)")
            #expect(beforeQuit >= 4 * 1024, "the part read was cached before quitting: \(beforeQuit) KiB")
            #expect(gone, "cache kept after quitting:\n\(E2E.cacheEvidence(paths, fs, record.id))")
        } catch {
            await composition.finalize()
            throw error
        }
    }

    /// Mounts through the composition, waits for the cache report, reads 8 MiB at 25 % and returns the mount point.
    static func mountAndReadAPart(_ composition: FlashDriveComposition, _ record: RemoteRecord,
                                  _ paths: AppPaths) async throws -> URL {
        _ = await composition.perform(.mount(record.id))
        let up = await CompositionEndToEndTests.state(of: composition, "menu shows Local mounted", within: 45) {
            $0.menu.rows.first { $0.id == record.id }?.chip == "Mounted · experimental"
        }
        let point = try #require(up?.statuses[record.id]?.mountPoint,
                                 "log:\n\(CompositionEndToEndTests.logTail(paths, record.id))")
        let handle = try FileHandle(forReadingFrom: point.appending(path: "big.bin"))
        defer { try? handle.close() }
        let got = try Self.read(handle, offset: 16 * 1024 * 1024, count: part)
        #expect(got.count == part)
        let reported = await CompositionEndToEndTests.state(of: composition, "cache figure reported", within: 30) {
            $0.menu.cacheLine != nil
        }
        #expect(reported != nil)
        return point
    }

    /// A new folder and a copied file still reach the backing folder byte for byte (R2, R3), as before research 12.
    static func foldersAndCopiesStillArrive(_ rig: MountRig) async throws {
        let files = FileManager.default
        let folder = rig.point.appending(path: "R4 Folder", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(rig.fs.isDirectory(rig.backing.appending(path: "R4 Folder")), "R2: the folder at once")
        let small = MountRig.randomData(64 * 1024 + 3)
        let original = rig.scratch.appending(path: "small.bin")
        try small.write(to: original)
        let copied = try await rig.run("/bin/cp", ["-X", original.path, folder.appending(path: "small.bin").path])
        #expect(copied.exitCode == 0, "cp: \(String(decoding: copied.stderr, as: UTF8.self))")
        try await Task.sleep(for: .seconds(33))   // the 30 s route-a write-back (§4.6) plus a margin
        let landed = await rig.eventually(within: 30) {
            await rig.queueCount() == 0
                && MountRig.sha256(rig.backing.appending(path: "R4 Folder/small.bin")) == MountRig.sha256(small)
        }
        #expect(landed, "R3: the copy is byte-identical in the backing folder: \(rig.logTail(10))")
    }

    /// rclone's own command line, from `ps`.
    static func rcloneArguments(_ rig: MountRig) async throws -> String {
        let pid = try #require(rig.runRecord?.pid)
        return String(decoding: try await rig.run("/bin/ps", ["-ww", "-o", "args=", "-p", "\(pid)"]).stdout, as: UTF8.self)
    }

    /// A file of `size` bytes, really on disk: one random MiB repeated, each copy stamped with its index.
    static func makeFile(_ url: URL, size: Int) throws {
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let block = MountRig.randomData(1024 * 1024)
        for index in 0..<(size / block.count) {
            var copy = block
            withUnsafeBytes(of: UInt32(index).bigEndian) { copy.replaceSubrange(0..<4, with: $0) }
            try handle.write(contentsOf: copy)
        }
    }

    static func read(_ handle: FileHandle, offset: Int, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(offset))
        var data = Data()
        while data.count < count, let piece = try handle.read(upToCount: count - data.count), !piece.isEmpty {
            data.append(piece)
        }
        return data
    }

    static func read(_ url: URL, offset: Int, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try read(handle, offset: offset, count: count)
    }

    /// The real allocated size of every file under `folder` in KiB, as `du` counts it (0 if it does not exist).
    static func allocatedKiB(_ folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var bytes: Int64 = 0
        for case let url as URL in walk {
            bytes += Int64((try? url.resourceValues(forKeys: Set(keys)).totalFileAllocatedSize) ?? 0)
        }
        return bytes / 1024
    }
}
