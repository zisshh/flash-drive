// S1. Parses `pluginkit -m -v -p com.apple.fskit.fsmodule` (00-environment.md §4, 01-architecture.md §3.2). Pure; no IO.
import Foundation

/// One module line: `<election>    <bundleID>(<version>)\t<uuid>\t<date>\t<path>`.
public struct PluginKitEntry: Equatable, Sendable {
    /// `+` use, `-` ignore, `!` debug, `=` superseded, `?` unknown; nil when the column is blank (the default).
    public var election: Character?
    public var bundleID: String
    /// Nil when pluginkit prints `(null)`.
    public var version: String?
    public var uuid: String?
    public var path: String?

    public init(election: Character?, bundleID: String, version: String?, uuid: String?, path: String?) {
        self.election = election
        self.bundleID = bundleID
        self.version = version
        self.uuid = uuid
        self.path = path
    }
}

public enum PluginKitParser {
    static let electionMarks: Set<Character> = ["+", "-", "!", "=", "?"]

    /// Module lines only; the trailing ` (N plug-ins)` summary, blank lines and lines without a tab are skipped.
    public static func parse(_ text: String) -> [PluginKitEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { parseLine(String($0)) }
    }

    /// Advisory extension state for both runtimes (MountProbe is authoritative). A line belongs to a runtime when its
    /// bundle ID or path contains `fuse-t` / `macfuse`, case-insensitively; the real bundle IDs are UNVERIFIED (01 §3.2).
    /// Several matching lines: any `+` wins, else any `-`, else `.unknown`. No matching line: `.notListed`.
    public static func extensionStates(in text: String) -> [FuseRuntimeKind: ExtensionState] {
        let entries = parse(text)
        var states: [FuseRuntimeKind: ExtensionState] = [:]
        for kind in [FuseRuntimeKind.fuseT, .macFUSE] {
            let elections = entries.filter { runtime(of: $0) == kind }.map(\.election)
            if elections.isEmpty {
                states[kind] = .notListed
            } else if elections.contains("+") {
                states[kind] = .enabled
            } else if elections.contains("-") {
                states[kind] = .disabled
            } else {
                states[kind] = .unknown
            }
        }
        return states
    }

    static func runtime(of entry: PluginKitEntry) -> FuseRuntimeKind? {
        let haystack = (entry.bundleID + "\t" + (entry.path ?? "")).lowercased()
        if haystack.contains("fuse-t") { return .fuseT }
        if haystack.contains("macfuse") { return .macFUSE }
        return nil
    }

    private static func parseLine(_ line: String) -> PluginKitEntry? {
        guard line.contains("\t"), let first = line.first else { return nil }
        let election: Character? = electionMarks.contains(first) ? first : nil
        let rest = (election == nil ? Substring(line) : line.dropFirst()).drop { $0 == " " }
        let fields = rest.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let head = fields.first, !head.isEmpty else { return nil }

        var bundleID = head
        var version: String?
        if let open = head.firstIndex(of: "("), head.hasSuffix(")") {
            bundleID = String(head[..<open])
            let inner = String(head[head.index(after: open)..<head.index(before: head.endIndex)])
            version = inner == "(null)" || inner.isEmpty ? nil : inner
        }
        guard !bundleID.isEmpty else { return nil }
        return PluginKitEntry(election: election, bundleID: bundleID, version: version,
                              uuid: fields.count > 1 ? fields[1] : nil,
                              path: fields.count > 3 ? fields[3] : nil)
    }
}
