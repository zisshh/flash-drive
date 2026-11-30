import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// S9b end to end (01-architecture.md §9 S9, R1–R4): the whole `FlashDriveComposition` built by
/// `CompositionServices.live`, with the real rclone and no cloud account, no Keychain and no FUSE runtime.
/// The config password comes from a small script in the scratch folder (as in I2) and an in-memory secret store;
/// every path (home, config, cache, logs, mount root) lives inside one scratch folder under `FLASHDRIVE_SCRATCH`.
///
/// Adds a local remote, mounts it on the consented built-in route (a), waits for the menu to show it mounted,
/// creates a folder and copies a file through the mount point, checks that the cache figure is reported, ejects with
/// the uploads drained, checks both arrived in the backing folder byte for byte and that the remote's cache folders
/// were given back (R4), then mounts again, writes a file that is still owed when *Quit anyway* runs (route (a)
/// holds writes at least 30 s), checks that the cache holding it was kept, relaunches (a second composition on the
/// same home, which auto-mounts) and waits for the file to arrive in the backing folder, then runs the quit path and
/// proves with the mount table and the process list that nothing is left.
/// Run with `scripts/integration.sh --filter CompositionEndToEnd` (it needs FLASHDRIVE_RCLONE).
@Suite("S9b composition end to end", .serialized)
struct CompositionEndToEndTests {
    static let password = "s9b-e2e-fixed-password"

    final class MemorySecretStore: SecretStoring {
        private let items = Mutex<[String: Data]>([:])
        func read(service: String, account: String) throws -> Data? { items.withLock { $0["\(service)/\(account)"] } }
        func write(_ data: Data, service: String, account: String) throws {
            items.withLock { $0["\(service)/\(account)"] = data }
        }
        func delete(service: String, account: String) throws { _ = items.withLock { $0.removeValue(forKey: "\(service)/\(account)") } }
    }

    /// Polls `test` every 200 ms; records an issue and returns nil on timeout.
    static func state(of composition: FlashDriveComposition, _ what: String, within seconds: Double,
                      sourceLocation: SourceLocation = #_sourceLocation,
                      _ test: (AppState) -> Bool) async -> AppState? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let now = await composition.current(), test(now) { return now }
            try? await Task.sleep(for: .milliseconds(200))
        }
        Issue.record("never: \(what) in \(seconds) s", sourceLocation: sourceLocation)
        return nil
    }

    static func eventually(within seconds: Double, _ test: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if await test() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        } while Date() < deadline
        return false
    }

    static func run(_ tool: String, _ arguments: [String], home: URL) async throws -> ProcessResult {
        try await SystemProcessRunner().run(
            ProcessSpec(executable: URL(fileURLWithPath: tool), arguments: arguments,
                        environment: IntegrationGate.childEnvironment(home: home)),
            stdin: nil, timeout: .seconds(20))
    }

    @Test(.requiresRclone)
    func addMountCopyEjectAndQuitLeaveNothingBehind() async throws {
        let rclone = try IntegrationGate.rclone()
        let scratch = try MountRig.scratchDirectory("s9b-e2e")
        var mountPoint: URL?
        do {
            try await Self.addMountCopyEjectAndQuit(rclone: rclone, scratch: scratch, mountPoint: &mountPoint)
        } catch {
            await Self.leaveNothingBehind(scratch, mountPoint: mountPoint)
            throw error
        }
        await Self.leaveNothingBehind(scratch, mountPoint: mountPoint)
    }

    /// The steps of the test above. `mountPoint` is set once the mount is up, so the teardown can check it on every
    /// way out: a return, a thrown error or a failed `#require`.
    static func addMountCopyEjectAndQuit(rclone: URL, scratch: URL, mountPoint: inout URL?) async throws {
        let home = scratch.appending(path: "home", directoryHint: .isDirectory)
        let backing = scratch.appending(path: "backing", directoryHint: .isDirectory)
        let mountRoot = scratch.appending(path: "mnt", directoryHint: .isDirectory)
        let files = FileManager.default
        for dir in [home, backing, mountRoot] { try files.createDirectory(at: dir, withIntermediateDirectories: true) }

        let (helper, secrets) = try Self.passwordHelper(in: scratch)

        // Route (a) allowed, as after the consent sheet; rclone from the gate; mount root in the scratch folder.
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
            let first = await Self.state(of: composition, "environment detected", within: 20) { $0.environment.rclone != nil }
            #expect(first?.environment.route == .nfsmount)
            #expect(first?.paths == paths)

            // Add the local remote through the composition, as the Add storage window does.
            var last: AuthProgress?
            for try await step in composition.addRemote(.local(displayName: "Local", path: backing)) { last = step }
            guard case .finished(let record) = last else {
                Issue.record("add did not finish: \(String(describing: last))")
                await composition.finalize()
                return
            }
            #expect(record.provider == .local)

            _ = await composition.perform(.mount(record.id))
            let up = await Self.state(of: composition, "menu shows Local mounted", within: 45) {
                $0.menu.rows.first { $0.id == record.id }?.chip == "Mounted · experimental"
            }
            let point = try #require(up?.statuses[record.id]?.mountPoint, "log:\n\(Self.logTail(paths, record.id))")
            mountPoint = point
            #expect(point.path.hasPrefix(mountRoot.path))
            #expect(fs.mountEntry(at: point) != nil)

            // A folder and a file through the mount point.
            let payload = MountRig.randomData(700 * 1024)
            let folder = point.appending(path: "Reports", directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try payload.write(to: folder.appending(path: "q3.bin"))
            #expect(try Data(contentsOf: folder.appending(path: "q3.bin")) == payload)

            // The cache figure reaches the menu (vfs/stats through the activity monitor).
            let cached = await Self.state(of: composition, "cache figure reported", within: 30) { $0.menu.cacheLine != nil }
            #expect(cached?.menu.cacheLine?.hasPrefix("Cache ") == true)
            #expect(cached?.activity[record.id]?.cacheBytesUsed != nil)
            // The folders the mount reported (persisted by the activity monitor for the janitor) are on disk.
            let report = try #require(CacheReportStore(paths: paths, fs: fs).read(record.id), "no cache report")
            let cacheFolders = [report.path, report.pathMeta].map { URL(fileURLWithPath: $0, isDirectory: true) }
            #expect(cacheFolders.allSatisfy { files.fileExists(atPath: $0.path) })

            // Eject waits for the uploads (expiry −1e9), then the process exits and the volume goes.
            _ = await composition.perform(.eject(record.id))
            let down = await Self.state(of: composition, "unmounted after a drained eject", within: 120) {
                if case .unmounted = $0.statuses[record.id]?.phase { true } else { false }
            }
            #expect(down != nil)
            // With no rclone running the row is on no route, so it no longer says experimental (review1).
            #expect(down?.menu.rows.first { $0.id == record.id }?.chip == "Not mounted")

            // Both arrived in the backing folder, byte for byte.
            var isDirectory: ObjCBool = false
            #expect(files.fileExists(atPath: backing.appending(path: "Reports").path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
            #expect(MountRig.sha256(backing.appending(path: "Reports/q3.bin")) == MountRig.sha256(payload))

            // R4: the drained eject gives the remote's cache folders back once it is unmounted.
            let given = await Self.eventually(within: 20) { cacheFolders.allSatisfy { !files.fileExists(atPath: $0.path) } }
            #expect(given, "cache kept after a drained eject:\n\(Self.cacheEvidence(paths, fs, record.id))")

            try await Self.quitAnywayKeepsTheCacheForTheNextMount(Run(composition: composition, basics: basics,
                record: record, paths: paths, fs: fs, backing: backing, report: report, cacheFolders: cacheFolders))
        } catch {
            await composition.finalize()
            throw error
        }
    }

    /// Nothing left: no mount in the table, no process referencing the scratch folder. The scratch folder goes only
    /// when both hold, so nothing is ever deleted through a live mount.
    static func leaveNothingBehind(_ scratch: URL, mountPoint: URL?) async {
        let fs = LocalFileSystem()
        if let point = mountPoint, fs.mountEntry(at: point) != nil {
            Issue.record("a mount was left at \(point.path); clearing it with /sbin/umount")
            _ = try? await Self.run("/sbin/umount", [point.path], home: scratch)
        }
        if let point = mountPoint { #expect(fs.mountEntry(at: point) == nil) }
        let gone = await Self.eventually(within: 10) {
            (try? await Self.run("/usr/bin/pgrep", ["-f", scratch.path], home: scratch))?.exitCode == 1
        }
        #expect(gone, "a process still references \(scratch.path)")
        if gone, mountPoint.map({ fs.mountEntry(at: $0) == nil }) ?? true {
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    /// What the second half of the run needs from the first.
    struct Run {
        var composition: FlashDriveComposition
        var basics: CompositionBasics
        var record: RemoteRecord
        var paths: AppPaths
        var fs: LocalFileSystem
        var backing: URL
        var report: CacheReport
        var cacheFolders: [URL]
        var reports: CacheReportStore { CacheReportStore(paths: paths, fs: fs) }
    }

    /// R4 (09-cache-footprint.md item 7): *Quit anyway* with an upload still owed keeps the cache, which holds the
    /// only copy; the next launch keeps it at startup, auto-mounts, and rclone uploads the file from there.
    static func quitAnywayKeepsTheCacheForTheNextMount(_ run: Run) async throws {
        // Mount again and write a file that is still owed at quit (route (a): write-back at least 30 s).
        _ = await run.composition.perform(.mount(run.record.id))
        let again = await Self.state(of: run.composition, "menu shows Local mounted again", within: 45) {
            $0.menu.rows.first { $0.id == run.record.id }?.chip == "Mounted · experimental"
        }
        let secondPoint = try #require(again?.statuses[run.record.id]?.mountPoint)
        let late = MountRig.randomData(300 * 1024)
        try late.write(to: secondPoint.appending(path: "Reports/late.bin"))
        let owed = await Self.eventually(within: 20) {
            if case .confirm = await run.composition.evaluate() { true } else { false }
        }
        #expect(owed, "the late file never showed as pending")

        // *Quit anyway*: the cache holds the only copy, so it stays; nothing has reached the backing folder.
        await run.composition.finalize()
        let kept = try #require(run.reports.read(run.record.id))
        #expect([kept.path, kept.pathMeta] == [run.report.path, run.report.pathMeta])
        let cachedLate = URL(fileURLWithPath: kept.path, isDirectory: true).appending(path: "Reports/late.bin")
        let files = FileManager.default
        #expect(run.cacheFolders.allSatisfy { files.fileExists(atPath: $0.path) }, "the cache was deleted at quit")
        #expect(MountRig.sha256(cachedLate) == MountRig.sha256(late), "the cached copy is not the late file")
        #expect(!files.fileExists(atPath: run.backing.appending(path: "Reports/late.bin").path))

        // Relaunch: startup keeps the cache (an upload is owed), auto-mounts, and rclone uploads the file.
        let next = FlashDriveComposition(basics: run.basics)
        do {
            try await relaunch(next, run, cachedLate: cachedLate, late: late)
        } catch {
            await next.finalize()
            throw error
        }
    }

    static func relaunch(_ next: FlashDriveComposition, _ run: Run, cachedLate: URL, late: Data) async throws {
        await next.start()
        #expect(MountRig.sha256(cachedLate) == MountRig.sha256(late), "startup deleted the cache holding the late file")
        let back = await Self.state(of: next, "auto-mounted after the relaunch", within: 45) {
            $0.menu.rows.first { $0.id == run.record.id }?.chip == "Mounted · experimental"
        }
        #expect(back != nil, "log:\n\(Self.logTail(run.paths, run.record.id))")
        let arrived = await Self.eventually(within: 120) {
            MountRig.sha256(run.backing.appending(path: "Reports/late.bin")) == MountRig.sha256(late)
        }
        #expect(arrived, "the late file never reached the backing folder; log:\n\(Self.logTail(run.paths, run.record.id))")

        // The quit path: a drained eject, nothing pending, so quit now, then finalize.
        _ = await next.perform(.eject(run.record.id))
        let downAgain = await Self.state(of: next, "unmounted after the second drained eject", within: 120) {
            if case .unmounted = $0.statuses[run.record.id]?.phase { true } else { false }
        }
        #expect(downAgain != nil)
        #expect(await next.evaluate() == .quitNow)
        await next.finalize()
    }

    /// rclone runs the script as `--password-command "<helper> --rclone-config-password"`; it prints the fixed
    /// password, which the in-memory store also holds (so the composition's `passwordCreatingIfNeeded` agrees).
    static func passwordHelper(in scratch: URL) throws -> (URL, MemorySecretStore) {
        let helper = scratch.appending(path: "password-helper.sh")
        try Data("#!/bin/sh\nprintf '%s' '\(password)'\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let secrets = MemorySecretStore()
        try secrets.write(Data(password.utf8), service: ConfigPasswordProvider.defaultService,
                          account: ConfigPasswordProvider.defaultAccount)
        return (helper, secrets)
    }

    /// On a failure: the persisted report, the phase, and every rclone metadata item with its Dirty flag.
    static func cacheEvidence(_ paths: AppPaths, _ fs: LocalFileSystem, _ id: RemoteID) -> String {
        guard let report = CacheReportStore(paths: paths, fs: fs).read(id) else { return "no report" }
        var lines = ["report: \(report)", "run record present: \(fs.exists(paths.runFile(for: id)))"]
        let meta = URL(fileURLWithPath: report.pathMeta, isDirectory: true)
        let walker = FileManager.default.enumerator(at: meta, includingPropertiesForKeys: nil)
        while let item = walker?.nextObject() as? URL {
            guard let data = try? Data(contentsOf: item),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                lines.append("\(item.lastPathComponent): not an item"); continue
            }
            lines.append("\(item.lastPathComponent): Dirty=\(info["Dirty"] ?? "nil")")
        }
        return lines.joined(separator: "\n")
    }

    static func logTail(_ paths: AppPaths, _ id: RemoteID, lines: Int = 30) -> String {
        let text = (try? String(contentsOf: paths.logFile(for: id), encoding: .utf8)) ?? "<no log>"
        return text.split(separator: "\n").suffix(lines).joined(separator: "\n")
    }
}
