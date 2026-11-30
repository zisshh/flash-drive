import Foundation
import Testing
@testable import FlashDriveCore

/// `pluginkit -m -v -p com.apple.fskit.fsmodule` parsing (00 §4, 01 §3.2). Fixtures: Fixtures/pluginkit/README.md.
@Suite("PluginKitParser")
struct PluginKitParserTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/pluginkit/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func parsesEveryModuleLineOfTheRealListing() throws {
        let entries = PluginKitParser.parse(try fixture("fuse-t-absent.txt"))
        #expect(entries.map(\.bundleID) == [
            "com.apple.fskit.msdos", "com.example.other.fsmodule", "com.apple.fskit.exfat", "com.apple.fskit.ftp",
        ])
        let msdos = try #require(entries.first)
        #expect(msdos.election == nil)
        #expect(msdos.version == nil)                       // "(null)"
        #expect(msdos.uuid == "848E0003-CF81-5F93-B43A-9F8929BDFBFE")
        #expect(msdos.path == "/System/Library/ExtensionKit/Extensions/com.apple.fskit.msdos.appex")
        #expect(entries[1].version == "1.0.0")
        #expect(entries[1].path == "/Applications/Example Other.app/Contents/Extensions/ExampleOtherFS.appex")
    }

    @Test func fuseTAbsentIsNotListed() throws {
        let states = PluginKitParser.extensionStates(in: try fixture("fuse-t-absent.txt"))
        #expect(states == [.fuseT: .notListed, .macFUSE: .notListed])
    }

    @Test func plusMeansEnabled() throws {
        let text = try fixture("fuse-t-enabled.txt")
        let fuseT = try #require(PluginKitParser.parse(text).first { $0.bundleID.contains("fuse-t") })
        #expect(fuseT.election == "+")
        #expect(PluginKitParser.extensionStates(in: text) == [.fuseT: .enabled, .macFUSE: .notListed])
    }

    @Test func minusMeansDisabled() throws {
        let states = PluginKitParser.extensionStates(in: try fixture("fuse-t-disabled.txt"))
        #expect(states == [.fuseT: .disabled, .macFUSE: .notListed])
    }

    @Test func blankElectionIsUnknownAndMacFUSEIsMatched() throws {
        let states = PluginKitParser.extensionStates(in: try fixture("both-runtimes.txt"))
        #expect(states == [.fuseT: .unknown, .macFUSE: .enabled])
    }

    @Test(arguments: [("!", ExtensionState.unknown), ("=", .unknown), ("?", .unknown), ("+", .enabled), ("-", .disabled)])
    func electionCharacters(mark: String, expected: ExtensionState) {
        let line = "\(mark)    org.example.thing(2.0)\tUUID\t2026-01-01 00:00:00 +0000\t/Library/Filesystems/macfuse.fs/x.appex\n"
        #expect(PluginKitParser.extensionStates(in: line)[.macFUSE] == expected)
    }

    @Test func matchesOnPathAsWellAsBundleIDCaseInsensitively() {
        let line = "+    com.example.vendor.fs(1.0)\tUUID\tdate\t/Applications/X.app/Contents/Extensions/FUSE-T.appex\n"
        #expect(PluginKitParser.extensionStates(in: line)[.fuseT] == .enabled)
    }

    @Test func anyEnabledLineWinsOverADisabledOne() {
        let text = """
        -    com.example.fuse-t.old(0.9)\tU1\tdate\t/old/fuse-t.appex
        +    com.example.fuse-t.new(1.0)\tU2\tdate\t/new/fuse-t.appex
        """
        #expect(PluginKitParser.extensionStates(in: text)[.fuseT] == .enabled)
    }

    @Test(arguments: ["", "(no matches)\n", " (0 plug-ins)\n", "garbage without tabs\n"])
    func emptyOrOddOutputListsNothing(text: String) {
        #expect(PluginKitParser.extensionStates(in: text) == [.fuseT: .notListed, .macFUSE: .notListed])
    }
}
