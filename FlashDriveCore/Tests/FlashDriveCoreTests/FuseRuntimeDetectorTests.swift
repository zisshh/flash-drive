import Foundation
import Testing
@testable import FlashDriveCore

/// Which FUSE runtimes are installed (file checks) and what pluginkit says about their FSKit modules (01 §3.2).
@Suite("FuseRuntimeDetector")
struct FuseRuntimeDetectorTests {
    let fs = FakeFileSystem()
    let runner = FakeProcessRunner()
    var detector: FuseRuntimeDetector { FuseRuntimeDetector(runner: runner, fs: fs) }

    let fuseTLib = URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib")
    let macFUSELib = URL(fileURLWithPath: "/usr/local/lib/libfuse.2.dylib")
    let macFUSEBundle = URL(fileURLWithPath: "/Library/Filesystems/macfuse.fs", isDirectory: true)

    private func pluginkit(_ fixtureName: String) throws {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/pluginkit/\(fixtureName)")
        runner.on(URL(fileURLWithPath: "/usr/bin/pluginkit"),
                  respond: .result(ProcessResult(exitCode: 0, stdout: try Data(contentsOf: url))))
    }

    @Test func nothingInstalled() async throws {
        try pluginkit("fuse-t-absent.txt")
        let report = await detector.detect()
        #expect(report.installed.isEmpty)
        #expect(report.extensionState == [.fuseT: .notListed, .macFUSE: .notListed])
        #expect(report.preferred(nil) == nil)
    }

    @Test func fuseTIsPresentWhenItsLibraryExists() async throws {
        try pluginkit("fuse-t-enabled.txt")
        fs.addFile(fuseTLib)
        let report = await detector.detect()
        #expect(report.installed == [FuseRuntime(kind: .fuseT, libraryPath: fuseTLib)])
        #expect(report.extensionState[.fuseT] == .enabled)
    }

    @Test func fuseTWithItsExtensionDisabled() async throws {
        try pluginkit("fuse-t-disabled.txt")
        fs.addFile(fuseTLib)
        let report = await detector.detect()
        #expect(report.installed.map(\.kind) == [.fuseT])
        #expect(report.extensionState[.fuseT] == .disabled)
    }

    @Test func fuseTSupportFolderAloneIsNotEnough() async throws {
        try pluginkit("fuse-t-absent.txt")
        fs.addDirectory(URL(fileURLWithPath: "/Library/Application Support/fuse-t"))
        #expect(await detector.detect().installed.isEmpty)
    }

    @Test func macFUSENeedsBothItsLibraryAndItsBundle() async throws {
        try pluginkit("fuse-t-absent.txt")
        fs.addFile(macFUSELib)
        #expect(await detector.detect().installed.isEmpty)

        fs.addDirectory(macFUSEBundle)
        #expect(await detector.detect().installed == [FuseRuntime(kind: .macFUSE, libraryPath: macFUSELib)])
    }

    @Test func macFUSEVersionComesFromItsBundleInfoPlist() async throws {
        try pluginkit("both-runtimes.txt")
        fs.addFile(macFUSELib)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "5.5.0"],
                                                       format: .xml, options: 0)
        fs.addFile(macFUSEBundle.appending(path: "Contents/Info.plist"), data: plist)
        let report = await detector.detect()
        #expect(report.installed == [FuseRuntime(kind: .macFUSE, libraryPath: macFUSELib, version: "5.5.0")])
        #expect(report.extensionState[.macFUSE] == .enabled)
    }

    @Test func bothInstalledListsFuseTFirstAndPrefersIt() async throws {
        try pluginkit("both-runtimes.txt")
        fs.addFile(fuseTLib)
        fs.addFile(macFUSELib)
        fs.addDirectory(macFUSEBundle)
        let report = await detector.detect()
        #expect(report.installed.map(\.kind) == [.fuseT, .macFUSE])
        #expect(report.preferred(nil)?.kind == .fuseT)
        #expect(report.preferred(.macFUSE)?.kind == .macFUSE)
        #expect(report.extensionState == [.fuseT: .unknown, .macFUSE: .enabled])
    }

    @Test(arguments: [
        FakeProcessRunner.Response.failure(.launchFailed("no such file")),
        .failure(.timedOut),
        .result(ProcessResult(exitCode: 1, stderr: Data("pluginkit: error\n".utf8))),
    ])
    func pluginkitFailureMakesTheStateUnknownButKeepsTheFileChecks(response: FakeProcessRunner.Response) async {
        runner.on(URL(fileURLWithPath: "/usr/bin/pluginkit"), respond: response)
        fs.addFile(fuseTLib)
        let report = await detector.detect()
        #expect(report.installed.map(\.kind) == [.fuseT])
        #expect(report.extensionState == [.fuseT: .unknown, .macFUSE: .unknown])
    }

    @Test func pluginkitIsRunReadOnlyWithABuiltEnvironment() async throws {
        try pluginkit("fuse-t-absent.txt")
        _ = await detector.detect()
        let spec = try #require(runner.recorded.first)
        #expect(runner.recorded.count == 1)
        #expect(spec.executable == URL(fileURLWithPath: "/usr/bin/pluginkit"))
        #expect(spec.arguments == ["-m", "-v", "-p", "com.apple.fskit.fsmodule"])
        #expect(Set(spec.environment.keys) == ["HOME", "TMPDIR", "LANG", "PATH"])
    }
}
