import Foundation
import Testing
@testable import FlashDriveCore

/// The package links, the frozen contracts behave as documented, and the real LocalFileSystem and SystemClock work.
@Suite("Smoke")
struct SmokeTests {
    // MARK: - Contracts

    @Test func settingsDefaultsMatchTheMountCommandLine() {
        // §4.2 flag values. Cache limits are requirement R4's: a small, short-lived cache.
        let s = FlashDriveSettings.default
        #expect(s.cacheMaxSize == .gib(2))
        #expect(s.cacheMaxSize.rcloneSuffix == "2G")
        #expect(s.cacheMinFreeSpace == .gib(5))
        #expect(s.cacheMinFreeSpace.rcloneSuffix == "5G")
        #expect(s.cacheMaxAge == .minutes(15))
        #expect(s.readAhead.rcloneSuffix == "64M")
        #expect(s.bufferSize.rcloneSuffix == "16M")
        #expect(s.writeBack == .seconds(5))
        #expect(s.dirCacheTime == .seconds(300))
        #expect(s.pollInterval == .seconds(60))
        #expect(s.mountRoot.lastPathComponent == "FlashDrive")
        #expect(s.preferredRuntime == nil)
        #expect(!s.allowNFSFallback)
        #expect(!s.useFuseTNFSBackend)
        #expect(!s.useNoMtime)
        #expect(s.rclonePathOverride == nil)
        #expect(s.validated().isEmpty)
    }

    @Test func settingsFieldValidation() {
        var s = FlashDriveSettings.default
        s.pollInterval = s.dirCacheTime
        s.cacheMaxSize = .mib(512)
        #expect(s.validated() == [.pollNotBelowDirCache, .cacheTooSmall])
    }

    @Test func settingsRoundTripAndTolerateMissingKeys() throws {
        var s = FlashDriveSettings.default
        s.useNoMtime = true
        s.useFuseTNFSBackend = true
        s.preferredRuntime = .macFUSE
        s.rclonePathOverride = URL(fileURLWithPath: "/opt/rclone")
        let data = try JSONEncoder().encode(s)
        #expect(try JSONDecoder().decode(FlashDriveSettings.self, from: data) == s)

        let partial = try JSONDecoder().decode(FlashDriveSettings.self, from: Data(#"{"useNoMtime": true}"#.utf8))
        #expect(partial.useNoMtime)
        #expect(partial.cacheMaxSize == .gib(2))
        #expect(partial.cacheMaxAge == .minutes(15))
        #expect(partial.cacheMinFreeSpace == .gib(5))
        // A settings.json written before review round 1 has no useFuseTNFSBackend key: it decodes as false, not corrupt.
        #expect(!partial.useFuseTNFSBackend)
        let encoded = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(encoded["useFuseTNFSBackend"] as? Bool == true)
    }

    @Test func mountRouteRawValuesAreTheCaseNames() throws {
        #expect(MountRoute.fuseTFSKit.rawValue == "fuseTFSKit")
        #expect(MountRoute.fuseTNFS.rawValue == "fuseTNFS")
        #expect(MountRoute.macFUSEFSKit.rawValue == "macFUSEFSKit")
        #expect(MountRoute.nfsmount.rawValue == "nfsmount")
        let routes = try JSONDecoder().decode([MountRoute].self, from: Data(#"["fuseTFSKit","fuseTNFS","macFUSEFSKit","nfsmount"]"#.utf8))
        #expect(routes == [.fuseTFSKit, .fuseTNFS, .macFUSEFSKit, .nfsmount])
    }

    @Test func preferredRuntime() {
        let fuseT = FuseRuntime(kind: .fuseT, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib"))
        let macFUSE = FuseRuntime(kind: .macFUSE, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse.2.dylib"))
        let both = FuseRuntimeReport(installed: [macFUSE, fuseT], extensionState: [:])
        #expect(both.preferred(nil) == fuseT)
        #expect(both.preferred(.macFUSE) == macFUSE)
        #expect(FuseRuntimeReport(installed: [macFUSE], extensionState: [:]).preferred(.fuseT) == macFUSE)
        #expect(FuseRuntimeReport(installed: [], extensionState: [:]).preferred(nil) == nil)
    }

    @Test func randomRcEndpoint() throws {
        struct FixedPort: PortAllocating { func freeLoopbackPort() throws -> UInt16 { 50123 } }
        let a = try RcEndpoint.random(portAllocator: FixedPort())
        let b = try RcEndpoint.random(portAllocator: FixedPort())
        #expect(a.port == 50123)
        #expect(a.user.count == 16)
        #expect(a.password.count == 32)
        #expect(a != b)
        let allowed = Set(RcEndpoint.urlSafeAlphabet)
        #expect((a.user + a.password).allSatisfy { allowed.contains($0) })
    }

    @Test func durationHelpers() {
        #expect(Duration.minutes(2) == .seconds(120))
        #expect(Duration.hours(1) == .seconds(3600))
    }

    @Test func fixturesFolderIsBundled() throws {
        let base = try #require(Bundle.module.resourceURL)
        #expect(FileManager.default.fileExists(atPath: base.appending(path: "Fixtures/README.md").path))
    }

    // MARK: - Fakes behave as documented (other slices rely on them)

    @Test func fakeClockWakesSleepersOnAdvance() async throws {
        let clock = FakeClock()
        let start = clock.now()
        let woke = Task { try await clock.sleep(for: .seconds(2)); return clock.now() }
        #expect(await clock.waitForSleepers(1))
        clock.advance(by: .seconds(1))
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .seconds(1))
        #expect(try await woke.value.timeIntervalSince(start) == 2)
        #expect(clock.sleepCalls == [.seconds(2)])
    }

    @Test func fakeClockSleepIsCancellable() async {
        let clock = FakeClock()
        let task = Task { try await clock.sleep(for: .seconds(60)) }
        #expect(await clock.waitForSleepers(1))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(clock.sleeperCount == 0)
    }

    @Test func fakeProcessRunnerMatchesRecordsAndScripts() async throws {
        let runner = FakeProcessRunner()
        let rclone = URL(fileURLWithPath: "/usr/local/bin/rclone")
        runner.on(rclone, argsPrefix: ["version"], respond: .result(ProcessResult(exitCode: 0, stdout: Data("rclone v1.76.0\n".utf8))))
        runner.on(argsPrefix: ["mount"], once: true, respond: .failure(.launchFailed("busy")))
        runner.on(argsPrefix: ["mount"], respond: .process { FakeRunningProcess(pid: 7, stderr: ["up"]) })

        let spec = ProcessSpec(executable: rclone, arguments: ["version"], environment: ["RCLONE_RC_PASS": "x"])
        let result = try await runner.run(spec, stdin: nil, timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "rclone v1.76.0\n")

        let mount = ProcessSpec(executable: rclone, arguments: ["mount", "gd:", "/m"], environment: [:])
        #expect(throws: ProcessError.launchFailed("busy")) { _ = try runner.launch(mount) }
        let child = try runner.launch(mount)
        #expect(child.pid == 7)
        child.signal(.terminate)
        #expect(await child.waitForExit() == 143)
        var lines: [String] = []
        for await line in child.stderrLines { lines.append(line) }
        #expect(lines == ["up"])

        #expect(runner.recorded.count == 3)
        #expect(runner.recorded[0].environment["RCLONE_RC_PASS"] == "x")
        #expect(runner.launched.first?.receivedSignals == [.terminate])
        await #expect(throws: ProcessError.self) {
            _ = try await runner.run(ProcessSpec(executable: rclone, arguments: ["about"], environment: [:]),
                                     stdin: nil, timeout: .seconds(1))
        }
    }

    @Test func fakeRcClientScriptsRepeatTheLastAnswer() async throws {
        let item = QueueItem(name: "a.bin", id: 1, size: 10, expiry: 5, tries: 0, delay: 60, uploading: false)
        let rc = FakeRcClient { $0.queue = [.success([item]), .success([])] }
        #expect(try await rc.vfsQueue() == [item])
        #expect(try await rc.vfsQueue() == [])
        #expect(try await rc.vfsQueue() == [])
        try await rc.setQueueExpiry(id: 1, expiry: -1e9)
        rc.configure { $0.pid = [.failure(.unreachable)] }
        await #expect(throws: RcError.unreachable) { _ = try await rc.pid() }
        #expect(rc.calls == [.vfsQueue, .vfsQueue, .vfsQueue, .setQueueExpiry(id: 1, expiry: -1e9), .pid])
    }

    @Test func fakeFileSystemTree() throws {
        let fs = FakeFileSystem()
        let mnt = URL(fileURLWithPath: "/Users/t/FlashDrive/Drive", isDirectory: true)
        fs.addDirectory(mnt)
        #expect(try fs.contentsOfDirectory(mnt).isEmpty)
        fs.addFile(mnt.appending(path: ".DS_Store"))
        #expect(try fs.contentsOfDirectory(mnt).map(\.lastPathComponent) == [".DS_Store"])
        fs.addMount(MountEntry(mountedOn: mnt, from: "gd:", fsTypeName: "fskit"))
        #expect(fs.mountEntry(at: URL(fileURLWithPath: "/Users/t/FlashDrive/Drive/"))?.fsTypeName == "fskit")

        let cache = URL(fileURLWithPath: "/c/vfs/gd")
        fs.addFile(cache.appending(path: "big.bin"), data: Data(count: 10), allocatedSize: 4)
        fs.addFile(URL(fileURLWithPath: "/c/vfs/other/x"), data: Data(count: 100))
        #expect(try fs.directorySize(cache) == 4)
        try fs.removeItem(cache)
        #expect(!fs.exists(cache.appending(path: "big.bin")))
        #expect(fs.exists(URL(fileURLWithPath: "/c/vfs/other/x")))

        let file = URL(fileURLWithPath: "/a/settings.json")
        try fs.writeFile(Data("12345".utf8), to: file, posixPermissions: 0o600)
        #expect(try fs.readFile(file, offset: 1, maxLength: 2) == Data("23".utf8))
        try fs.moveItem(at: file, to: URL(fileURLWithPath: "/a/settings.json.bak"))
        #expect(fs.fileSize(URL(fileURLWithPath: "/a/settings.json.bak")) == 5)
        fs.setFailure(CocoaError(.fileWriteNoPermission), for: file)
        #expect(throws: CocoaError.self) { try fs.writeFile(Data(), to: file, posixPermissions: nil) }
    }

    @Test func otherFakesConform() async throws {
        let record = RemoteRecord(id: "gd", displayName: "Drive", provider: .googleDrive, autoMount: true,
                                  createdAt: FakeClock.epoch)
        let store = FakeRemoteStore()
        store.setAddScript([.starting, .finished(record)])
        var steps: [AuthProgress] = []
        for try await step in store.add(.googleDrive(displayName: "Drive", clientID: "x", clientSecret: "y")) {
            steps.append(step)
        }
        #expect(steps == [.starting, .finished(record)])
        #expect(try await store.list() == [record])

        let mounts = FakeMountManager()
        mounts.setStatus(MountStatus(remoteID: "gd", phase: .mounted(.healthy), mountPoint: URL(fileURLWithPath: "/m")))
        await mounts.eject("gd", waitForUploads: true, reason: .clearCache)
        await mounts.recheckBlocked()
        #expect(await mounts.statuses()["gd"]?.phase == .mounted(.healthy))
        #expect(mounts.calls == [.eject("gd", waitForUploads: true, reason: .clearCache), .recheckBlocked])

        let monitor = FakeActivityMonitor()
        monitor.publish(["gd": RemoteActivity(uploadsQueued: 2)])
        var iterator = monitor.updates().makeAsyncIterator()
        #expect(await iterator.next()?["gd"]?.uploadsQueued == 2)

        let secrets = FakeSecretStore()
        try secrets.write(Data("pw".utf8), service: "s", account: "a")
        #expect(try secrets.read(service: "s", account: "a") == Data("pw".utf8))

        #expect(await FakeRcloneLocator().locate(override: nil) == .success(FakeRcloneLocator.official))
        #expect(FakeRcloneLocator.minimumVersion == SemanticVersion(major: 1, minor: 76, patch: 0))
        #expect(await FakeFuseRuntimeDetector().detect().preferred(nil)?.kind == .fuseT)
        let probe = FakeMountProbe([.timedOut, .ok(fsTypeName: nil)])
        let scratch = URL(fileURLWithPath: "/tmp/p")
        let fuseT = FakeFuseRuntimeDetector.fuseT
        let rclone = FakeRcloneLocator.official
        #expect(await probe.probe(runtime: fuseT, rclone: rclone, scratch: scratch) == .timedOut)
        #expect(await probe.probe(runtime: fuseT, rclone: rclone, scratch: scratch) == .ok(fsTypeName: nil))
        #expect(probe.calls.count == 2)
    }

    // MARK: - SystemClock

    @Test func systemClock() async throws {
        let clock = SystemClock()
        let before = clock.now()
        try await clock.sleep(for: .milliseconds(20))
        #expect(clock.now().timeIntervalSince(before) >= 0.015)
    }

    // MARK: - LocalFileSystem (real disk, inside a unique temp folder)

    @Test func localFileSystemBasics() async throws {
        let fs = LocalFileSystem()
        try await withScratchFolder("smoke") { dir in
            let nested = dir.appending(path: "a/b", directoryHint: .isDirectory)
            try fs.createDirectory(nested)
            #expect(fs.exists(nested))
            #expect(fs.isDirectory(nested))

            let file = nested.appending(path: "f.txt")
            try fs.writeFile(Data("hello world".utf8), to: file, posixPermissions: 0o600)
            #expect(fs.exists(file))
            #expect(!fs.isDirectory(file))
            #expect(!fs.isExecutable(file))
            #expect(fs.fileSize(file) == 11)
            #expect(try fs.readFile(file) == Data("hello world".utf8))
            #expect(try fs.readFile(file, offset: 6, maxLength: 3) == Data("wor".utf8))
            #expect(try fs.readFile(file, offset: 6, maxLength: nil) == Data("world".utf8))
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.int16Value == 0o600)

            #expect(try fs.contentsOfDirectory(nested).map(\.lastPathComponent) == ["f.txt"])
            #expect(try fs.directorySize(dir) >= 11)

            let moved = dir.appending(path: "moved.txt")
            try fs.writeFile(Data("old".utf8), to: moved, posixPermissions: nil)
            try fs.moveItem(at: file, to: moved)
            #expect(!fs.exists(file))
            #expect(try fs.readFile(moved) == Data("hello world".utf8))

            try fs.removeItem(nested)
            #expect(!fs.exists(nested))
            #expect(fs.fileSize(nested) == nil)
        }
    }

    @Test func localFileSystemExecutableAndXattr() async throws {
        let fs = LocalFileSystem()
        #expect(fs.isExecutable(URL(fileURLWithPath: "/bin/sh")))
        try await withScratchFolder("smoke") { dir in
            let file = dir.appending(path: "x")
            try fs.writeFile(Data(), to: file, posixPermissions: nil)
            #expect(fs.extendedAttribute("com.apple.quarantine", of: file) == nil)
            let value = Data("0081;00000000;Test;".utf8)
            let rc = value.withUnsafeBytes { setxattr(file.path, "com.apple.quarantine", $0.baseAddress, value.count, 0, 0) }
            #expect(rc == 0)
            #expect(fs.extendedAttribute("com.apple.quarantine", of: file) == value)
            try fs.setExcludedFromBackup(dir)
            #expect(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
    }

    @Test func localFileSystemMountTable() async throws {
        let fs = LocalFileSystem()
        let root = try #require(fs.mountEntry(at: URL(fileURLWithPath: "/")))
        #expect(root.mountedOn.path == "/")
        #expect(!root.fsTypeName.isEmpty)
        try await withScratchFolder("smoke") { dir in
            #expect(fs.mountEntry(at: dir) == nil)
        }
    }

    // MARK: - Reference-round delta (01 §14(b), Δ20–Δ31)

    @Test func restartPolicyDefaultsIncludeReferenceRoundFields() {
        let policy = RestartPolicy()
        #expect(policy.baseDelay == .seconds(2))
        #expect(policy.maxDelay == .seconds(60))
        #expect(policy.maxAttemptsInWindow == 5)
        #expect(policy.window == .seconds(600))
        #expect(policy.settleAfterUnmount == .seconds(5))
        #expect(policy.fuseStartupTimeout == .seconds(60))
        #expect(policy.nfsStartupTimeout == .seconds(20))
        #expect(policy.uncountedInitRaces == 3)
        var tuned = policy
        tuned.uncountedInitRaces = 0
        #expect(tuned != policy)
    }

    @Test func fuseInitRaceIsDistinctFromFuseMissingAndExited() {
        #expect(ExitCause.fuseInitRace != .fuseMissing)
        #expect(ExitCause.fuseInitRace != .other)
        #expect(MountError.fuseInitRace != .exited(code: 1, summary: "mount stopped before calling Init"))
        #expect(MountPhase.failed(.fuseInitRace) == .failed(.fuseInitRace))
        #expect(StopNext.backoff(last: .fuseInitRace) != .backoff(last: .mountTimeout))
    }

    @Test func dailyUploadLimitAndRemountCasesExist() {
        #expect(ClassifiedError.dailyUploadLimit != .rateLimited)
        #expect(ClassifiedError.dailyUploadLimit != .quotaExceeded)
        let activity = RemoteActivity(lastError: .dailyUploadLimit)
        #expect(activity.lastError == .dailyUploadLimit)
        let id: RemoteID = "gdrive-1"
        #expect(UIAction.remount(id) == .remount(id))
        #expect(UIAction.remount(id) != .eject(id))
    }

    @Test func spaceUsageOtherIsOptionalOnDecode() throws {
        let old = try JSONDecoder().decode(SpaceUsage.self, from: Data(#"{"total":10,"used":4,"free":6}"#.utf8))
        #expect(old == SpaceUsage(total: 10, used: 4, free: 6))
        #expect(old.other == nil)
        let drive = try JSONDecoder().decode(SpaceUsage.self, from: Data(#"{"total":10,"used":4,"free":5,"other":1}"#.utf8))
        #expect(drive.other == 1)
        let roundTrip = try JSONDecoder().decode(SpaceUsage.self, from: JSONEncoder().encode(drive))
        #expect(roundTrip == drive)
    }

    @Test func fakeProcessRunnerRecordsQualityOfService() async throws {
        let runner = FakeProcessRunner()
        runner.on(argsPrefix: ["mount"], respond: .result(ProcessResult(exitCode: 0)))
        let mount = ProcessSpec(executable: URL(fileURLWithPath: "/fake/rclone"), arguments: ["mount"],
                                environment: [:], qualityOfService: .userInitiated)
        _ = try await runner.run(mount, stdin: nil, timeout: .seconds(1))
        _ = try runner.launch(ProcessSpec(executable: URL(fileURLWithPath: "/fake/rclone"), arguments: ["mount"],
                                          environment: [:]))
        #expect(runner.recorded.map(\.qualityOfService) == [.userInitiated, .default])
    }
}
