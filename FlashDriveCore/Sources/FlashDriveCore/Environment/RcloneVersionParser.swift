// S1. Parses `rclone version` output (01-architecture.md §3.1, 06 §1). Pure; no IO.
import Foundation

/// What `rclone version` tells us: the `rclone vX.Y.Z` line and the `- go/tags:` line.
public struct RcloneVersionInfo: Equatable, Sendable {
    public var version: SemanticVersion
    public var goTags: [String]

    public init(version: SemanticVersion, goTags: [String]) {
        self.version = version
        self.goTags = goTags
    }
}

public enum RcloneVersionParser {
    /// Nil unless some line reads `rclone v<major>.<minor>.<patch>[-suffix]`. A missing `- go/tags:` line means no tags;
    /// `go/tags: none` is also no tags. Tags may be separated by spaces or commas.
    public static func parse(_ output: String) -> RcloneVersionInfo? {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let versionLine = lines.first(where: { $0.hasPrefix("rclone ") }),
              let version = SemanticVersion(parsing: String(versionLine.dropFirst("rclone ".count)))
        else { return nil }

        let tagsPrefix = "- go/tags:"
        let tags = lines.first { $0.hasPrefix(tagsPrefix) }
            .map { line in
                line.dropFirst(tagsPrefix.count)
                    .split { $0 == " " || $0 == "," || $0 == "\t" }
                    .map(String.init)
                    .filter { $0 != "none" }
            } ?? []
        return RcloneVersionInfo(version: version, goTags: tags)
    }

    /// The official macOS build is tagged `cmount` (06 §1). Homebrew builds carry `brew`, and their `mount` only
    /// answers "not supported on MacOS when rclone is installed via Homebrew" [R10].
    public static func supportsMount(goTags: [String]) -> Bool {
        goTags.contains("cmount") && !isHomebrewBuild(goTags: goTags)
    }

    public static func isHomebrewBuild(goTags: [String]) -> Bool {
        goTags.contains("brew")
    }
}
