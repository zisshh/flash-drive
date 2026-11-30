import Foundation
import Testing
@testable import FlashDriveCore

@Suite("SemanticVersion")
struct SemanticVersionTests {
    @Test("parses", arguments: [
        ("v1.76.0", 1, 76, 0),
        ("1.76.0", 1, 76, 0),
        ("1.77.0-beta.9001.abcdef", 1, 77, 0),
        ("  v1.76.0\n", 1, 76, 0),
        ("V2.0.10", 2, 0, 10),
        ("1.76.0+build.5", 1, 76, 0)
    ])
    func parses(_ text: String, _ major: Int, _ minor: Int, _ patch: Int) throws {
        let version = try #require(SemanticVersion(parsing: text))
        #expect(version == SemanticVersion(major: major, minor: minor, patch: patch))
    }

    @Test("rejects", arguments: ["", "v", "1.76", "1.76.x", "rclone v1.76.0", "1..0", "1.76.0.1", "1.76.0beta"])
    func rejects(_ text: String) {
        #expect(SemanticVersion(parsing: text) == nil)
    }

    @Test func ordering() throws {
        let minimum = SemanticVersion(major: 1, minor: 76, patch: 0)
        #expect(SemanticVersion(major: 1, minor: 75, patch: 9) < minimum)
        #expect(minimum < SemanticVersion(major: 1, minor: 76, patch: 1))
        #expect(minimum < SemanticVersion(major: 2, minor: 0, patch: 0))
        #expect(SemanticVersion(major: 1, minor: 100, patch: 0) > minimum)   // numeric, not lexical
        #expect(try #require(SemanticVersion(parsing: "1.76.0-beta.1")) == minimum)
    }

    @Test func description() {
        #expect(SemanticVersion(major: 1, minor: 76, patch: 0).description == "1.76.0")
    }
}
