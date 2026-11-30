import Foundation
import Testing
@testable import FlashDriveCore

/// `rclone version` parsing and the go/tags rule that tells the official build from a Homebrew one (01 §3.1).
@Suite("RcloneVersionParser")
struct RcloneVersionParserTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/rclone-version/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func parsesTheOfficialBuild() throws {
        let info = try #require(RcloneVersionParser.parse(try fixture("official.txt")))
        #expect(info.version == SemanticVersion(major: 1, minor: 76, patch: 0))
        #expect(info.goTags == ["cmount"])
        #expect(RcloneVersionParser.supportsMount(goTags: info.goTags))
        #expect(!RcloneVersionParser.isHomebrewBuild(goTags: info.goTags))
    }

    @Test func recognisesTheHomebrewBuild() throws {
        let info = try #require(RcloneVersionParser.parse(try fixture("brew.txt")))
        #expect(info.version == SemanticVersion(major: 1, minor: 76, patch: 0))
        #expect(info.goTags == ["brew"])
        #expect(RcloneVersionParser.isHomebrewBuild(goTags: info.goTags))
        #expect(!RcloneVersionParser.supportsMount(goTags: info.goTags))
    }

    @Test func parsesAnOldBuild() throws {
        let info = try #require(RcloneVersionParser.parse(try fixture("old.txt")))
        #expect(info.version == SemanticVersion(major: 1, minor: 65, patch: 2))
        #expect(info.version < RcloneLocator.minimumVersion)
    }

    @Test(arguments: [
        ("- go/tags: cmount", ["cmount"], true, false),
        ("- go/tags: cmount brew", ["cmount", "brew"], false, true),
        ("- go/tags: brew,cmount", ["brew", "cmount"], false, true),
        ("- go/tags: none", [], false, false),
        ("- go/tags: noselfupdate cmount", ["noselfupdate", "cmount"], true, false),
    ])
    func goTagsRule(line: String, tags: [String], mounts: Bool, brew: Bool) throws {
        let info = try #require(RcloneVersionParser.parse("rclone v1.76.0\n- os/type: darwin\n\(line)\n"))
        #expect(info.goTags == tags)
        #expect(RcloneVersionParser.supportsMount(goTags: info.goTags) == mounts)
        #expect(RcloneVersionParser.isHomebrewBuild(goTags: info.goTags) == brew)
    }

    @Test func missingTagsLineMeansNoTags() throws {
        let info = try #require(RcloneVersionParser.parse("rclone v1.77.1\n- os/type: darwin\n"))
        #expect(info.version == SemanticVersion(major: 1, minor: 77, patch: 1))
        #expect(info.goTags.isEmpty)
        #expect(!RcloneVersionParser.supportsMount(goTags: info.goTags))
    }

    @Test func toleratesBetaVersionsAndCarriageReturns() throws {
        let info = try #require(RcloneVersionParser.parse("rclone v1.77.0-beta.9001.abc123\r\n- go/tags: cmount\r\n"))
        #expect(info.version == SemanticVersion(major: 1, minor: 77, patch: 0))
        #expect(info.goTags == ["cmount"])
    }

    @Test(arguments: ["", "not rclone at all\n", "rclone vX.Y\n- go/tags: cmount\n", "Usage:\n  rclone [flags]\n"])
    func rejectsUnrecognisedOutput(text: String) {
        #expect(RcloneVersionParser.parse(text) == nil)
    }
}
