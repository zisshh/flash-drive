import Foundation
import Testing
@testable import FlashDriveCore

@Suite("MountCommandBuilder")
struct MountCommandBuilderTests {
    // MARK: - Fixture inputs (the golden files' header names the same values)

    static let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    static let tmp = URL(fileURLWithPath: "/var/folders/zz/tester/T", isDirectory: true)
    static let paths = AppPaths.standard(home: home)
    static let rclone = RcloneInstall(url: URL(fileURLWithPath: "/usr/local/bin/rclone"),
                                      version: SemanticVersion(major: 1, minor: 76, patch: 0),
                                      goTags: ["cmount"], supportsMount: true)
    static let helper = URL(fileURLWithPath: "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive")
    static let rc = RcEndpoint(port: 50123, user: "FIXTURE-RC-USER", password: "FIXTURE-SECRET-RC-PASS")
    static let fuseT = FuseRuntime(kind: .fuseT, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib"))
    static let macFUSE = FuseRuntime(kind: .macFUSE, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse.2.dylib"))
    static let dropbox = RemoteRecord(id: "dbx", displayName: "Dropbox", provider: .dropbox, autoMount: true,
                                      createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    static let drive = RemoteRecord(id: "gdrive", displayName: "Google Drive", provider: .googleDrive, autoMount: true,
                                    createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    /// A local remote's folder travels as `rootPath` (a named local remote has no root option; S5).
    static let local = RemoteRecord(id: "photos", displayName: "Photos", provider: .local, autoMount: true,
                                    createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                    rootPath: "/Users/tester/Pictures/My Photos")
    static let settings = FlashDriveSettings(mountRoot: home.appending(path: "FlashDrive", directoryHint: .isDirectory))
    static let allRoutes: [MountRoute] = [.fuseTFSKit, .fuseTNFS, .macFUSEFSKit, .nfsmount]

    let builder = MountCommandBuilder(home: Self.home, temporaryDirectory: Self.tmp)

    static func runtime(for route: MountRoute) -> FuseRuntime? {
        switch route {
        case .fuseTFSKit, .fuseTNFS: fuseT
        case .macFUSEFSKit: macFUSE
        case .nfsmount: nil
        }
    }

    func plan(_ route: MountRoute, remote: RemoteRecord = Self.dropbox, settings: FlashDriveSettings = Self.settings,
              helper: URL = Self.helper) throws -> MountPlan {
        try builder.plan(remote: remote, route: route, runtime: Self.runtime(for: route), rclone: Self.rclone,
                         settings: settings, paths: Self.paths, rc: Self.rc, helperExecutable: helper)
    }

    // MARK: - Golden argv + environment, one per route (§4.1, §4.2, §4.5, §4.6)

    struct GoldenCase: CustomTestStringConvertible, Sendable {
        var fixture: String
        var route: MountRoute
        var remote: RemoteRecord
        var testDescription: String { fixture }
    }

    static let goldens = [
        GoldenCase(fixture: "c1", route: .fuseTFSKit, remote: dropbox),
        GoldenCase(fixture: "c1n", route: .fuseTNFS, remote: dropbox),
        GoldenCase(fixture: "c2", route: .macFUSEFSKit, remote: dropbox),
        GoldenCase(fixture: "a", route: .nfsmount, remote: dropbox),
        GoldenCase(fixture: "c1-drive", route: .fuseTFSKit, remote: drive),
        GoldenCase(fixture: "a-local", route: .nfsmount, remote: local),
    ]

    // MARK: - The mount source: `<id>:` then rootPath when set, on every route

    @Test(arguments: allRoutes)
    func sourceIsTheRemoteIdAColonThenTheRootPath(_ route: MountRoute) throws {
        #expect(try plan(route, remote: Self.local).spec.arguments[1] == "photos:/Users/tester/Pictures/My Photos")
    }

    @Test(arguments: allRoutes)
    func driveAndDropboxSourcesAreUnchanged(_ route: MountRoute) throws {
        #expect(try plan(route, remote: Self.drive).spec.arguments[1] == "gdrive:")
        #expect(try plan(route, remote: Self.dropbox).spec.arguments[1] == "dbx:")
        var withoutRoot = Self.local
        withoutRoot.rootPath = nil
        #expect(try plan(route, remote: withoutRoot).spec.arguments[1] == "photos:")
    }

    @Test(arguments: goldens)
    func goldenArgvAndEnvironment(_ golden: GoldenCase) throws {
        let spec = try plan(golden.route, remote: golden.remote).spec
        let expected = try Self.loadGolden(golden.fixture)
        let actual = Self.render(spec)
        #expect(actual == expected, "\(golden.fixture).golden.txt differs; diff:\n\(Self.diff(expected, actual))")
    }

    /// The golden format: `[executable]`, `[qualityOfService]`, `[arguments]` (one element per line),
    /// `[environment]` (KEY=VALUE, sorted).
    static func render(_ spec: ProcessSpec) -> [String] {
        ["[executable]", spec.executable.path, "[qualityOfService]", qosName(spec.qualityOfService), "[arguments]"]
            + spec.arguments + ["[environment]"]
            + spec.environment.keys.sorted().map { "\($0)=\(spec.environment[$0]!)" }
    }

    static func qosName(_ qos: QualityOfService) -> String {
        switch qos {
        case .userInteractive: "userInteractive"
        case .userInitiated: "userInitiated"
        case .utility: "utility"
        case .background: "background"
        case .default: "default"
        @unknown default: "unknown(\(qos.rawValue))"
        }
    }

    static func loadGolden(_ name: String) throws -> [String] {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/argv/\(name).golden.txt")
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("#") }
    }

    static func diff(_ expected: [String], _ actual: [String]) -> String {
        actual.difference(from: expected).map { change in
            switch change {
            case let .insert(offset, element, _): "+\(offset): \(element)"
            case let .remove(offset, element, _): "-\(offset): \(element)"
            }
        }.joined(separator: "\n")
    }

    // MARK: - The pure route rule (§3.5), one case per branch

    struct RouteCase: CustomTestStringConvertible, Sendable {
        var name: String
        var installed: [FuseRuntime]
        var preferred: FuseRuntimeKind?
        var nfsBackend = false
        var allowNFS = false
        var expected: MountRoute?
        var testDescription: String { name }
    }

    static let routeCases = [
        RouteCase(name: "FUSE-T → c1", installed: [fuseT], expected: .fuseTFSKit),
        RouteCase(name: "FUSE-T + useFuseTNFSBackend → c1n", installed: [fuseT], nfsBackend: true, expected: .fuseTNFS),
        RouteCase(name: "macFUSE → c2", installed: [macFUSE], expected: .macFUSEFSKit),
        RouteCase(name: "macFUSE ignores useFuseTNFSBackend → c2", installed: [macFUSE], nfsBackend: true,
                  expected: .macFUSEFSKit),
        RouteCase(name: "no runtime + allowNFSFallback → a", installed: [], allowNFS: true, expected: .nfsmount),
        RouteCase(name: "no runtime, no consent → nil", installed: [], expected: nil),
        RouteCase(name: "no runtime + useFuseTNFSBackend only → nil", installed: [], nfsBackend: true, expected: nil),
        RouteCase(name: "a runtime wins over allowNFSFallback → c1", installed: [fuseT], allowNFS: true,
                  expected: .fuseTFSKit),
        RouteCase(name: "both, no preference → FUSE-T", installed: [macFUSE, fuseT], expected: .fuseTFSKit),
        RouteCase(name: "both, prefer macFUSE → c2", installed: [fuseT, macFUSE], preferred: .macFUSE,
                  expected: .macFUSEFSKit),
        RouteCase(name: "prefer macFUSE but only FUSE-T installed → c1", installed: [fuseT], preferred: .macFUSE,
                  expected: .fuseTFSKit),
    ]

    @Test(arguments: routeCases)
    func routeRule(_ c: RouteCase) {
        var s = Self.settings
        s.preferredRuntime = c.preferred
        s.useFuseTNFSBackend = c.nfsBackend
        s.allowNFSFallback = c.allowNFS
        let report = FuseRuntimeReport(installed: c.installed, extensionState: [:])
        #expect(builder.route(for: report, settings: s) == c.expected)
    }

    // MARK: - Flags on every route

    @Test(arguments: allRoutes)
    func everyRouteCarriesTheSafetyFlags(_ route: MountRoute) throws {
        let argv = try plan(route).spec.arguments
        #expect(argv.contains("--ask-password=false"))
        #expect(Self.value(of: "--vfs-cache-mode", in: argv).count == 1, "exactly one cache mode on \(route)")
        #expect(Self.value(of: "--vfs-cache-poll-interval", in: argv) == ["30s"])
        #expect(Self.value(of: "--exclude", in: argv) == ["._*", ".DS_Store"])
        #expect(Self.value(of: "--config", in: argv) == [Self.paths.configFile(for: "dbx").path])
        #expect(Self.value(of: "--cache-dir", in: argv) == [Self.paths.cacheDir.path])
        #expect(Self.value(of: "--log-level", in: argv) == ["INFO"])
        #expect(argv.contains("--use-json-log"))
        for banned in ["--drive-stop-on-upload-limit", "--allow-non-empty", "--daemon", "--vfs-refresh", "--noappledouble",
                       "--rc-pass", "--rc-user", "-vv", "--verbose"] {
            #expect(!argv.contains { $0 == banned || $0.hasPrefix(banned + "=") }, "\(banned) on \(route)")
        }
    }

    @Test(arguments: allRoutes)
    func rcPasswordOnlyInTheEnvironment(_ route: MountRoute) throws {
        let spec = try plan(route).spec
        #expect(spec.environment["RCLONE_RC_PASS"] == Self.rc.password)
        #expect(spec.environment["RCLONE_RC_USER"] == Self.rc.user)
        #expect(!spec.arguments.contains { $0.contains(Self.rc.password) })
        #expect(!spec.arguments.contains { $0.contains(Self.rc.user) })
        #expect(!spec.redactedDescription.contains(Self.rc.password))
        #expect(Self.value(of: "--rc-addr", in: spec.arguments) == ["127.0.0.1:50123"])
    }

    @Test(arguments: allRoutes)
    func environmentIsBuiltNotInherited(_ route: MountRoute) throws {
        let env = try plan(route).spec.environment
        #expect(env["HOME"] == "/Users/tester")
        #expect(env["TMPDIR"] == "/var/folders/zz/tester/T")
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        let expectedKeys: Set = ["HOME", "TMPDIR", "LANG", "PATH", "RCLONE_RC_USER", "RCLONE_RC_PASS"]
        #expect(Set(env.keys).subtracting(["CGOFUSE_LIBFUSE_PATH"]) == expectedKeys)
    }

    @Test(arguments: [
        (MountRoute.fuseTFSKit, "/usr/local/lib/libfuse-t.dylib" as String?),
        (.fuseTNFS, "/usr/local/lib/libfuse-t.dylib"),
        (.macFUSEFSKit, "/usr/local/lib/libfuse.2.dylib"),
        (.nfsmount, nil),
    ])
    func cgofuseLibraryMatchesTheRoute(_ route: MountRoute, _ library: String?) throws {
        #expect(try plan(route).spec.environment["CGOFUSE_LIBFUSE_PATH"] == library)
    }

    @Test func cgofuseLibraryComesFromTheDetectedRuntime() throws {
        let custom = FuseRuntime(kind: .fuseT, libraryPath: URL(fileURLWithPath: "/opt/fuse-t/lib/libfuse-t.dylib"))
        let spec = try builder.plan(remote: Self.dropbox, route: .fuseTFSKit, runtime: custom, rclone: Self.rclone,
                                    settings: Self.settings, paths: Self.paths, rc: Self.rc,
                                    helperExecutable: Self.helper).spec
        #expect(spec.environment["CGOFUSE_LIBFUSE_PATH"] == "/opt/fuse-t/lib/libfuse-t.dylib")
    }

    // MARK: - Provider-keyed flags (07 D6, D7, D11)

    @Test(arguments: allRoutes)
    func driveGetsChangePollingFlags(_ route: MountRoute) throws {
        var s = Self.settings
        s.dirCacheTime = .minutes(10)   // ignored for Drive
        s.pollInterval = .minutes(2)
        let argv = try plan(route, remote: Self.drive, settings: s).spec.arguments
        #expect(Self.value(of: "--dir-cache-time", in: argv) == ["1000h"])
        #expect(Self.value(of: "--poll-interval", in: argv) == ["30s"])
        #expect(Self.value(of: "--drive-chunk-size", in: argv) == ["64M"])
        #expect(argv.filter { $0.hasPrefix("--drive-") } == ["--drive-chunk-size"])
    }

    @Test(arguments: [ProviderKind.dropbox, .local, .sftp])
    func otherProvidersUseTheSettingsAndNoDriveFlags(_ provider: ProviderKind) throws {
        var s = Self.settings
        s.dirCacheTime = .minutes(10)
        s.pollInterval = .minutes(2)
        let remote = RemoteRecord(id: "r1", displayName: "R1", provider: provider, autoMount: false,
                                  createdAt: Self.dropbox.createdAt)
        for route in Self.allRoutes {
            let argv = try plan(route, remote: remote, settings: s).spec.arguments
            #expect(Self.value(of: "--dir-cache-time", in: argv) == ["10m"])
            #expect(Self.value(of: "--poll-interval", in: argv) == ["2m"])
            #expect(!argv.contains { $0.hasPrefix("--drive-") })
        }
    }

    // MARK: - Cache mode per route (R4; docs/research/12-read-performance-built-in-mode.md, Measured outcome)

    /// Every route is `full`. On nfsmount `writes` (research 09) made each 32 KiB NFS read a new cloud download, two
    /// first-byte delays each; `full` shares one downloader per file, so a jump costs one delay (research 12).
    @Test(arguments: [(MountRoute.fuseTFSKit, "full"), (.fuseTNFS, "full"), (.macFUSEFSKit, "full"),
                      (.nfsmount, "full")])
    func cacheModeDependsOnTheRoute(_ route: MountRoute, _ mode: String) throws {
        for remote in [Self.dropbox, Self.drive, Self.local] {
            let argv = try plan(route, remote: remote).spec.arguments
            #expect(Self.value(of: "--vfs-cache-mode", in: argv) == [mode], "\(route), \(remote.id)")
        }
    }

    /// `--vfs-read-ahead` comes from the settings on the FUSE routes; nfsmount always sends its fixed 2M, so that
    /// several files read at once do not restart their downloads (research 12, Several files at once). Every cache
    /// flag is there once on every route.
    @Test(arguments: allRoutes)
    func readAheadFollowsTheSettingOnlyOnTheFuseRoutes(_ route: MountRoute) throws {
        let argv = try plan(route).spec.arguments
        #expect(Self.value(of: "--vfs-read-ahead", in: argv) == (route == .nfsmount ? ["2M"] : ["64M"]), "\(route)")
        for kept in ["--vfs-cache-max-size", "--vfs-cache-min-free-space", "--vfs-cache-max-age",
                     "--vfs-cache-poll-interval", "--vfs-read-ahead", "--buffer-size", "--vfs-write-back"] {
            #expect(Self.value(of: kept, in: argv).count == 1, "\(kept) on \(route)")
        }
    }

    /// Route a's read values are fixed in one place (`MountCommandBuilder.nfsmount…`): `full`, a 30 s age, a 2M
    /// read-ahead and a zero buffer, whatever "Free cached data after", the buffer and read-ahead settings say. The
    /// size limit and keep-free still follow the settings there, and the FUSE routes still take the age, read-ahead
    /// and buffer from them.
    @Test(arguments: [ProviderKind.dropbox, .googleDrive, .local])
    func builtInModeReadValuesIgnoreTheAgeAndBufferSettings(_ provider: ProviderKind) throws {
        var s = Self.settings
        s.cacheMaxAge = .hours(6)
        s.bufferSize = .mib(32)
        s.readAhead = .mib(128)
        s.cacheMaxSize = .gib(5)
        s.cacheMinFreeSpace = .gib(10)
        let remote = try #require([Self.dropbox, Self.drive, Self.local].first { $0.provider == provider })
        let builtIn = try plan(.nfsmount, remote: remote, settings: s).spec.arguments
        #expect(Self.value(of: "--vfs-cache-mode", in: builtIn) == ["full"])
        #expect(Self.value(of: "--vfs-cache-max-age", in: builtIn) == ["30s"])
        #expect(Self.value(of: "--buffer-size", in: builtIn) == ["0"])
        #expect(Self.value(of: "--vfs-read-ahead", in: builtIn) == ["2M"])
        #expect(Self.value(of: "--vfs-cache-max-size", in: builtIn) == ["5G"])
        #expect(Self.value(of: "--vfs-cache-min-free-space", in: builtIn) == ["10G"])
        let fuse = try plan(.fuseTFSKit, remote: remote, settings: s).spec.arguments
        #expect(Self.value(of: "--vfs-cache-max-age", in: fuse) == ["6h"])
        #expect(Self.value(of: "--buffer-size", in: fuse) == ["32M"])
        #expect(Self.value(of: "--vfs-read-ahead", in: fuse) == ["128M"])
    }

    /// Full mode hashes a local file whole on its first open (3.5 s for 2 GiB on route a; research 12), so a local
    /// remote on nfsmount gets `--vfs-fast-fingerprint`. Cloud remotes list their hashes, and the FUSE routes stay as
    /// they were.
    @Test(arguments: allRoutes)
    func fastFingerprintOnlyForALocalRemoteOnTheBuiltInMode(_ route: MountRoute) throws {
        for remote in [Self.dropbox, Self.drive, Self.local] {
            let argv = try plan(route, remote: remote).spec.arguments
            let expected = route == .nfsmount && remote.provider == .local
            #expect(argv.contains("--vfs-fast-fingerprint") == expected, "\(route), \(remote.id)")
        }
    }

    // MARK: - Settings reach the flags

    @Test func settingsValuesBecomeRcloneSuffixes() throws {
        var s = Self.settings
        s.cacheMaxSize = .gib(25)
        s.cacheMinFreeSpace = .mib(1536)
        s.cacheMaxAge = .hours(48)
        s.readAhead = .mib(128)
        s.bufferSize = ByteCount(bytes: 0)
        s.writeBack = .seconds(10)
        let argv = try plan(.fuseTFSKit, settings: s).spec.arguments
        #expect(Self.value(of: "--vfs-cache-max-size", in: argv) == ["25G"])
        #expect(Self.value(of: "--vfs-cache-min-free-space", in: argv) == ["1536M"])
        #expect(Self.value(of: "--vfs-cache-max-age", in: argv) == ["48h"])
        #expect(Self.value(of: "--vfs-read-ahead", in: argv) == ["128M"])
        #expect(Self.value(of: "--buffer-size", in: argv) == ["0"])
        #expect(Self.value(of: "--vfs-write-back", in: argv) == ["10s"])
    }

    /// R4 defaults, rendered as rclone v1.76.0 accepts them (SizeSuffix "2G"/"5G", Duration "15m"). nfsmount's age is
    /// its fixed 30 s (research 12).
    @Test func r4DefaultCacheFlags() throws {
        for route in Self.allRoutes {
            let argv = try plan(route, settings: Self.settings).spec.arguments
            #expect(Self.value(of: "--vfs-cache-max-size", in: argv) == ["2G"], "\(route)")
            #expect(Self.value(of: "--vfs-cache-min-free-space", in: argv) == ["5G"], "\(route)")
            #expect(Self.value(of: "--vfs-cache-max-age", in: argv) == [route == .nfsmount ? "30s" : "15m"], "\(route)")
        }
    }

    @Test(arguments: [MountRoute.fuseTNFS, .nfsmount])
    func nfsRoutesWriteBackAtLeast30s(_ route: MountRoute) throws {
        var s = Self.settings
        s.writeBack = .seconds(90)
        #expect(Self.value(of: "--vfs-write-back", in: try plan(route, settings: s).spec.arguments) == ["90s"])
        s.writeBack = .seconds(1)
        #expect(Self.value(of: "--vfs-write-back", in: try plan(route, settings: s).spec.arguments) == ["30s"])
    }

    @Test(arguments: [
        (Duration.zero, "0s"), (.seconds(30), "30s"), (.seconds(90), "90s"), (.minutes(5), "5m"),
        (.minutes(15), "15m"), (.hours(1000), "1000h"), (.milliseconds(1500), "1500ms"),
    ])
    func rcloneDurationText(_ d: Duration, _ text: String) {
        #expect(MountCommandBuilder.rcloneDuration(d) == text)
    }

    @Test func nomtimeToggles() throws {
        var s = Self.settings
        #expect(!(try plan(.fuseTFSKit, settings: s).spec.arguments.contains("nomtime")))
        s.useNoMtime = true
        for route in [MountRoute.fuseTFSKit, .fuseTNFS] {
            let options = Self.value(of: "-o", in: try plan(route, settings: s).spec.arguments)
            #expect(options.last == "nomtime", "\(route)")
        }
        // nomtime is a FUSE-T option: never sent to macFUSE or nfsmount.
        for route in [MountRoute.macFUSEFSKit, .nfsmount] {
            #expect(!(try plan(route, settings: s).spec.arguments.contains("nomtime")), "\(route)")
        }
    }

    /// Route a mounts `localhost:/`, so Finder's sidebar entry for it reads "localhost" and a drop onto that listing is
    /// refused. `-o nobrowse` keeps the volume out of the sidebar and off the Desktop; the drive is reached through its
    /// folder (docs/research/10-finder-presentation.md §4.2, candidate a1). The FUSE routes stay browsable.
    @Test func onlyRouteAIsMountedNobrowse() throws {
        #expect(Self.value(of: "-o", in: try plan(.nfsmount).spec.arguments) == ["nobrowse"])
        for route in [MountRoute.fuseTFSKit, .fuseTNFS, .macFUSEFSKit] {
            #expect(!(try plan(route).spec.arguments.contains("nobrowse")), "\(route)")
        }
    }

    // MARK: - Paths and quoting

    @Test func helperPathWithSpacesIsQuotedInThePasswordCommand() throws {
        let spaced = URL(fileURLWithPath: "/Users/Jo Doe/Applications/Flash Drive.app/Contents/MacOS/FlashDrive")
        let argv = try plan(.fuseTFSKit, helper: spaced).spec.arguments
        #expect(Self.value(of: "--password-command", in: argv)
            == [#""/Users/Jo Doe/Applications/Flash Drive.app/Contents/MacOS/FlashDrive" --rclone-config-password"#])
    }

    @Test func mountPathWithSpacesStaysOneUnquotedElement() throws {
        var s = Self.settings
        s.mountRoot = URL(fileURLWithPath: "/Users/tester/Cloud Drives", isDirectory: true)
        let plan = try plan(.fuseTFSKit, remote: Self.drive, settings: s)
        #expect(plan.mountPoint.path == "/Users/tester/Cloud Drives/Google Drive")
        #expect(Array(plan.spec.arguments.prefix(3)) == ["mount", "gdrive:", "/Users/tester/Cloud Drives/Google Drive"])
        #expect(Self.value(of: "--volname", in: plan.spec.arguments) == ["Google Drive"])
    }

    /// rclone must never run at background priority (07 D17; design §14 Δ20). Not a flag: a ProcessSpec field.
    @Test(arguments: allRoutes)
    func mountProcessRunsUserInitiated(_ route: MountRoute) throws {
        #expect(try plan(route).spec.qualityOfService == .userInitiated)
        #expect(try plan(route, remote: Self.drive).spec.qualityOfService == .userInitiated)
    }

    @Test func planCarriesTheInputs() throws {
        let plan = try plan(.macFUSEFSKit)
        #expect(plan.remoteID == "dbx")
        #expect(plan.route == .macFUSEFSKit)
        #expect(plan.rc == Self.rc)
        #expect(plan.mountPoint == Self.settings.mountRoot.appending(path: "Dropbox", directoryHint: .isDirectory))
        #expect(plan.spec.executable == Self.rclone.url)
    }

    // MARK: - Refusals

    @Test(arguments: [
        (MountRoute.fuseTFSKit, nil as FuseRuntimeKind?), (.fuseTFSKit, .macFUSE), (.fuseTNFS, .macFUSE),
        (.fuseTNFS, nil), (.macFUSEFSKit, .fuseT), (.macFUSEFSKit, nil),
    ])
    func routeNeedsItsRuntime(_ route: MountRoute, _ kind: FuseRuntimeKind?) {
        let runtime = kind.map { $0 == .fuseT ? Self.fuseT : Self.macFUSE }
        #expect(throws: MountCommandBuilderError.runtimeMismatch(route: route, runtime: kind)) {
            try builder.plan(remote: Self.dropbox, route: route, runtime: runtime, rclone: Self.rclone,
                             settings: Self.settings, paths: Self.paths, rc: Self.rc, helperExecutable: Self.helper)
        }
    }

    @Test func nfsmountIgnoresAnyRuntime() throws {
        let spec = try builder.plan(remote: Self.dropbox, route: .nfsmount, runtime: Self.fuseT, rclone: Self.rclone,
                                    settings: Self.settings, paths: Self.paths, rc: Self.rc,
                                    helperExecutable: Self.helper).spec
        #expect(spec.environment["CGOFUSE_LIBFUSE_PATH"] == nil)
    }

    @Test(arguments: ["", ".", "..", "a/b", "/abs", "nul\u{0}"])
    func unusableDisplayNameIsRefused(_ name: String) {
        var remote = Self.dropbox
        remote.displayName = name
        #expect(throws: MountCommandBuilderError.invalidDisplayName(name)) { try plan(.fuseTFSKit, remote: remote) }
    }

    // MARK: - Helpers

    /// Every value that follows `flag` in argv, in order.
    static func value(of flag: String, in argv: [String]) -> [String] {
        zip(argv, argv.dropFirst()).filter { $0.0 == flag }.map(\.1)
    }
}
