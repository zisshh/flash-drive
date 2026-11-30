// S1. Finds the official rclone binary and checks it (01-architecture.md §3.1).
import Foundation

public struct RcloneLocator: RcloneLocating {
    /// 1.76.0, the version 05 researched [S48] and 06 verified.
    public static let minimumVersion = SemanticVersion(major: 1, minor: 76, patch: 0)
    /// `rclone version` must finish within this (§3.1 check 3).
    public static let versionTimeout: Duration = .seconds(5)

    private let runner: any ProcessRunning
    private let fs: any FileSystemProbing
    private let home: URL

    /// - Parameter home: the user's home folder. Used for `~/bin` and `~/.local/bin`, for the child's `HOME`, and to
    ///   find `<appSupport>` for the version check's `--config <appSupport>/probe.conf --cache-dir <appSupport>/vfs-cache`.
    public init(runner: any ProcessRunning, fs: any FileSystemProbing, home: URL) {
        self.runner = runner
        self.fs = fs
        self.home = home
    }

    /// The Settings override, then `/usr/local/bin`, `~/bin`, `~/.local/bin`, then `/opt/homebrew/bin` (probably a
    /// Homebrew build; reported, not used). A GUI app does not inherit the shell's PATH, so these are fixed paths.
    public func candidates(override: URL?) -> [URL] {
        let fixed = [
            URL(fileURLWithPath: "/usr/local/bin/rclone"),
            home.appending(path: "bin/rclone"),
            home.appending(path: ".local/bin/rclone"),
            URL(fileURLWithPath: "/opt/homebrew/bin/rclone"),
        ]
        return (override.map { [$0] } ?? []) + fixed
    }

    /// The first candidate that exists (and is not a folder) is the one checked; a broken binary is reported rather
    /// than silently skipped for the next one. Checks run in this order: executable, quarantine xattr, `rclone version`
    /// runs and parses, Homebrew tag, minimum version.
    public func locate(override: URL?) async -> Result<RcloneInstall, RcloneProblem> {
        let searched = candidates(override: override)
        guard let url = searched.first(where: { fs.exists($0) && !fs.isDirectory($0) }) else {
            return .failure(.notFound(searched: searched))
        }
        guard fs.isExecutable(url) else {
            return .failure(.unrunnable(url, detail: "the file is not executable"))
        }
        if fs.extendedAttribute("com.apple.quarantine", of: url) != nil {
            return .failure(.quarantined(url))
        }

        let result: ProcessResult
        do {
            result = try await runner.run(versionSpec(url), stdin: nil, timeout: Self.versionTimeout)
        } catch {
            return .failure(.unrunnable(url, detail: Self.describe(error)))
        }
        guard result.exitCode == 0 else {
            let stderr = Self.summary(result.stderr)
            return .failure(.unrunnable(url, detail: "rclone version: exit \(result.exitCode)" + (stderr.isEmpty ? "" : ": \(stderr)")))
        }
        guard let info = RcloneVersionParser.parse(String(decoding: result.stdout, as: UTF8.self)) else {
            return .failure(.unrunnable(url, detail: "unrecognised `rclone version` output: \(Self.summary(result.stdout))"))
        }
        if RcloneVersionParser.isHomebrewBuild(goTags: info.goTags) {
            return .failure(.homebrewBuild(url))
        }
        if info.version < Self.minimumVersion {
            return .failure(.tooOld(found: info.version, minimum: Self.minimumVersion))
        }
        return .success(RcloneInstall(url: url, version: info.version, goTags: info.goTags,
                                      supportsMount: RcloneVersionParser.supportsMount(goTags: info.goTags)))
    }

    /// Even `rclone version` creates `~/.config/rclone/` unless `--config` is given (06 §6 item 1).
    func versionSpec(_ url: URL) -> ProcessSpec {
        let support = AppPaths.standard(home: home).appSupport
        return ProcessSpec(executable: url,
                           arguments: ["version",
                                       "--config", support.appending(path: "probe.conf").path,
                                       "--cache-dir", support.appending(path: "vfs-cache").path],
                           environment: Self.childEnvironment(home: home))
    }

    /// The §4.1 base child environment, built from scratch (nothing inherited from the app). Shared by S1's children.
    static func childEnvironment(home: URL) -> [String: String] {
        [
            "HOME": home.path,
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "LANG": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case ProcessError.timedOut:
            return "rclone version did not finish within \(versionTimeout.components.seconds) s"
        case ProcessError.launchFailed(let message):
            return "could not start rclone: \(Redactor.redact(message))"
        case ProcessError.executableMissing(let url):
            return "the executable is missing: \(url.path)"
        default:
            return Redactor.redact(String(describing: error))
        }
    }

    /// First few lines of child output, redacted, for a user-facing detail string.
    static func summary(_ data: Data, maxLength: Int = 300) -> String {
        let text = Redactor.redact(String(decoding: data, as: UTF8.self))
            .split(whereSeparator: \.isNewline).prefix(3).joined(separator: " | ")
            .trimmingCharacters(in: .whitespaces)
        return text.count > maxLength ? String(text.prefix(maxLength)) + "…" : text
    }
}
