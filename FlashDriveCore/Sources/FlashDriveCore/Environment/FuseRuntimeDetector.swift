// S1. Which FUSE runtimes are installed, and what pluginkit says about their FSKit modules (01-architecture.md §3.2).
import Foundation

public struct FuseRuntimeDetector: FuseRuntimeDetecting {
    public static let fuseTLibrary = URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib")
    public static let macFUSELibrary = URL(fileURLWithPath: "/usr/local/lib/libfuse.2.dylib")
    public static let macFUSEBundle = URL(fileURLWithPath: "/Library/Filesystems/macfuse.fs", isDirectory: true)
    public static let pluginkit = URL(fileURLWithPath: "/usr/bin/pluginkit")
    public static let pluginkitArguments = ["-m", "-v", "-p", "com.apple.fskit.fsmodule"]
    static let pluginkitTimeout: Duration = .seconds(5)

    private let runner: any ProcessRunning
    private let fs: any FileSystemProbing
    private let home: URL

    /// - Parameter home: only the pluginkit child's `HOME`; defaults to the current user's.
    public init(runner: any ProcessRunning, fs: any FileSystemProbing,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.runner = runner
        self.fs = fs
        self.home = home
    }

    /// File checks decide `installed` (FUSE-T first, then macFUSE). pluginkit (read-only listing) decides
    /// `extensionState` for both kinds; if it cannot run or fails, both are `.unknown`. Never throws.
    public func detect() async -> FuseRuntimeReport {
        var installed: [FuseRuntime] = []
        // FUSE-T: the library is what cgofuse loads (CGOFUSE_LIBFUSE_PATH), so it alone decides.
        if fs.exists(Self.fuseTLibrary) {
            installed.append(FuseRuntime(kind: .fuseT, libraryPath: Self.fuseTLibrary))
        }
        if fs.exists(Self.macFUSELibrary) && fs.isDirectory(Self.macFUSEBundle) {
            installed.append(FuseRuntime(kind: .macFUSE, libraryPath: Self.macFUSELibrary, version: macFUSEVersion()))
        }
        return FuseRuntimeReport(installed: installed, extensionState: await extensionStates())
    }

    private func extensionStates() async -> [FuseRuntimeKind: ExtensionState] {
        let spec = ProcessSpec(executable: Self.pluginkit, arguments: Self.pluginkitArguments,
                               environment: RcloneLocator.childEnvironment(home: home))
        guard let result = try? await runner.run(spec, stdin: nil, timeout: Self.pluginkitTimeout),
              result.exitCode == 0
        else { return [.fuseT: .unknown, .macFUSE: .unknown] }
        return PluginKitParser.extensionStates(in: String(decoding: result.stdout, as: UTF8.self))
    }

    /// Best effort: `CFBundleShortVersionString` of macfuse.fs.
    private func macFUSEVersion() -> String? {
        let plist = Self.macFUSEBundle.appending(path: "Contents/Info.plist")
        guard let data = try? fs.readFile(plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }
}
