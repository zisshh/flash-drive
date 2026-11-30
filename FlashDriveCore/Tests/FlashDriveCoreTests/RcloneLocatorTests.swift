import Foundation
import Testing
@testable import FlashDriveCore

/// Finding and checking the official rclone (01 §3.1): search order, every `RcloneProblem`, and the `rclone version`
/// child spec (its own --config and --cache-dir, never the user's ~/.config/rclone; 06 §6 item 1).
@Suite("RcloneLocator")
struct RcloneLocatorTests {
    let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    let fs = FakeFileSystem()
    let runner = FakeProcessRunner()

    var locator: RcloneLocator { RcloneLocator(runner: runner, fs: fs, home: home) }

    var usrLocal: URL { URL(fileURLWithPath: "/usr/local/bin/rclone") }
    var homeBin: URL { home.appending(path: "bin/rclone") }
    var homeLocalBin: URL { home.appending(path: ".local/bin/rclone") }
    var homebrew: URL { URL(fileURLWithPath: "/opt/homebrew/bin/rclone") }

    private func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/rclone-version/\(name)")
        return try Data(contentsOf: url)
    }

    private func install(_ url: URL, version fixtureName: String = "official.txt") throws {
        fs.addFile(url, data: Data("binary".utf8), executable: true)
        runner.on(url, argsPrefix: ["version"], respond: .result(ProcessResult(exitCode: 0, stdout: try fixture(fixtureName))))
    }

    // MARK: - Search order

    @Test func searchOrderIsOverrideThenFixedPathsWithHomebrewLast() {
        let override = URL(fileURLWithPath: "/Applications/Tools/rclone")
        #expect(locator.candidates(override: override) == [override, usrLocal, homeBin, homeLocalBin, homebrew])
        #expect(locator.candidates(override: nil) == [usrLocal, homeBin, homeLocalBin, homebrew])
    }

    @Test func notFoundReportsEveryPathSearchedAndRunsNothing() async {
        let override = URL(fileURLWithPath: "/nowhere/rclone")
        let result = await locator.locate(override: override)
        #expect(result == .failure(.notFound(searched: [override, usrLocal, homeBin, homeLocalBin, homebrew])))
        #expect(runner.recorded.isEmpty)
    }

    @Test func theOverrideWinsOverTheFixedPaths() async throws {
        let override = URL(fileURLWithPath: "/Applications/Tools/rclone")
        try install(override)
        try install(usrLocal)
        let install = try await locator.locate(override: override).get()
        #expect(install.url == override)
        #expect(runner.recorded.map(\.executable) == [override])
    }

    @Test func aMissingOverrideFallsThroughToTheFixedPaths() async throws {
        try install(usrLocal)
        let install = try await locator.locate(override: URL(fileURLWithPath: "/gone/rclone")).get()
        #expect(install.url == usrLocal)
    }

    @Test func theFirstPathFoundIsTheOneChecked() async throws {
        try install(homeLocalBin)
        try install(homeBin)
        try install(homebrew, version: "brew.txt")
        let install = try await locator.locate(override: nil).get()
        #expect(install.url == homeBin)
        #expect(runner.recorded.map(\.executable) == [homeBin])
    }

    @Test func aDirectoryNamedRcloneIsSkipped() async throws {
        fs.addDirectory(usrLocal)
        try install(homeBin)
        #expect(try await locator.locate(override: nil).get().url == homeBin)
    }

    // MARK: - Success and the go/tags rule

    @Test func officialBuildIsAccepted() async throws {
        try install(usrLocal)
        let result = await locator.locate(override: nil)
        #expect(result == .success(RcloneInstall(url: usrLocal, version: SemanticVersion(major: 1, minor: 76, patch: 0),
                                                 goTags: ["cmount"], supportsMount: true)))
    }

    @Test func homebrewBuildIsReported() async throws {
        try install(homebrew, version: "brew.txt")
        #expect(await locator.locate(override: nil) == .failure(.homebrewBuild(homebrew)))
    }

    @Test func homebrewTagIsTheRuleNotThePath() async throws {
        try install(usrLocal, version: "brew.txt")
        #expect(await locator.locate(override: nil) == .failure(.homebrewBuild(usrLocal)))
    }

    @Test func aBuildWithoutCmountIsFoundButCannotMount() async throws {
        fs.addFile(usrLocal, executable: true)
        runner.on(usrLocal, argsPrefix: ["version"],
                  respond: .result(ProcessResult(exitCode: 0, stdout: Data("rclone v1.76.0\n- go/tags: none\n".utf8))))
        let install = try await locator.locate(override: nil).get()
        #expect(install.goTags.isEmpty)
        #expect(!install.supportsMount)
    }

    // MARK: - Every other RcloneProblem

    @Test func tooOld() async throws {
        try install(usrLocal, version: "old.txt")
        #expect(await locator.locate(override: nil)
                == .failure(.tooOld(found: SemanticVersion(major: 1, minor: 65, patch: 2), minimum: RcloneLocator.minimumVersion)))
        #expect(RcloneLocator.minimumVersion == SemanticVersion(major: 1, minor: 76, patch: 0))
    }

    @Test func quarantinedBinaryIsReportedWithoutRunningIt() async throws {
        try install(usrLocal)
        fs.setXattr("com.apple.quarantine", Data("0081;6745a1b2;Safari;".utf8), on: usrLocal)
        #expect(await locator.locate(override: nil) == .failure(.quarantined(usrLocal)))
        #expect(runner.recorded.isEmpty)
    }

    @Test func notExecutableIsUnrunnable() async {
        fs.addFile(usrLocal, executable: false)
        guard case .failure(.unrunnable(let url, let detail)) = await locator.locate(override: nil) else {
            Issue.record("expected .unrunnable")
            return
        }
        #expect(url == usrLocal)
        #expect(detail.contains("not executable"))
        #expect(runner.recorded.isEmpty)
    }

    @Test(arguments: [
        (FakeProcessRunner.Response.failure(.launchFailed("Operation not permitted")), "Operation not permitted"),
        (.failure(.timedOut), "5 s"),
        (.failure(.executableMissing(URL(fileURLWithPath: "/usr/local/bin/rclone"))), "missing"),
        (.result(ProcessResult(exitCode: 137, stderr: Data("Killed: 9\n".utf8))), "exit 137"),
        (.result(ProcessResult(exitCode: 0, stdout: Data("something else\n".utf8))), "unrecognised"),
    ])
    func unrunnable(response: FakeProcessRunner.Response, detailContains: String) async {
        fs.addFile(usrLocal, executable: true)
        runner.on(usrLocal, argsPrefix: ["version"], respond: response)
        guard case .failure(.unrunnable(let url, let detail)) = await locator.locate(override: nil) else {
            Issue.record("expected .unrunnable")
            return
        }
        #expect(url == usrLocal)
        #expect(detail.contains(detailContains), "detail: \(detail)")
    }

    @Test func unrunnableDetailIsRedacted() async {
        fs.addFile(usrLocal, executable: true)
        let stderr = "DEBUG : Setting --rc-pass \"FIXTURE-SECRET-1\" from environment variable RCLONE_RC_PASS=FIXTURE-SECRET-1\n"
        runner.on(usrLocal, argsPrefix: ["version"], respond: .result(ProcessResult(exitCode: 1, stderr: Data(stderr.utf8))))
        guard case .failure(.unrunnable(_, let detail)) = await locator.locate(override: nil) else {
            Issue.record("expected .unrunnable")
            return
        }
        #expect(!detail.contains("FIXTURE-SECRET-1"))
    }

    // MARK: - The `rclone version` child

    @Test func versionCheckUsesItsOwnConfigAndCacheAndABuiltEnvironment() async throws {
        try install(usrLocal)
        _ = await locator.locate(override: nil)
        let spec = try #require(runner.recorded.first)
        let support = AppPaths.standard(home: home).appSupport
        #expect(spec.executable == usrLocal)
        #expect(spec.arguments == ["version",
                                   "--config", support.appending(path: "probe.conf").path,
                                   "--cache-dir", support.appending(path: "vfs-cache").path])
        #expect(Set(spec.environment.keys) == ["HOME", "TMPDIR", "LANG", "PATH"])
        #expect(spec.environment["HOME"] == home.path)
        #expect(spec.environment["LANG"] == "en_US.UTF-8")
        #expect(spec.environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(!spec.arguments.contains { $0.contains("/.config/rclone") || $0.contains("Library/Caches") })
        #expect(runner.recordedStdin == [nil])
    }
}
