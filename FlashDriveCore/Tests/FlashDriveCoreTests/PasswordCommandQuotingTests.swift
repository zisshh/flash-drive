import Foundation
import Testing
@testable import FlashDriveCore

/// rclone reads `--password-command` as a SpaceSepList: space-separated, CSV-quoted [R2]
/// ("if the path to the executable contains a space, it must be quoted too").
@Suite("PasswordCommandQuoting")
struct PasswordCommandQuotingTests {
    let helper = URL(fileURLWithPath: "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive")

    @Test func plainPathIsNotQuoted() {
        #expect(PasswordCommandQuoting.quote(helper, ["--rclone-config-password"])
            == "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive --rclone-config-password")
    }

    @Test func pathWithSpacesIsQuoted() {
        let spaced = URL(fileURLWithPath: "/Users/Jo Doe/Applications/Flash Drive.app/Contents/MacOS/FlashDrive")
        #expect(PasswordCommandQuoting.quote(spaced, ["--rclone-config-password"])
            == #""/Users/Jo Doe/Applications/Flash Drive.app/Contents/MacOS/FlashDrive" --rclone-config-password"#)
    }

    @Test func noArguments() {
        #expect(PasswordCommandQuoting.quote(helper, []) == "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive")
    }

    @Test func argumentWithSpaceIsQuoted() {
        #expect(PasswordCommandQuoting.quote(helper, ["a b", "c"])
            == #"/Applications/FlashDrive.app/Contents/MacOS/FlashDrive "a b" c"#)
    }

    @Test func embeddedQuotesAreDoubledInsideQuotes() {
        let odd = URL(fileURLWithPath: #"/tmp/say "hi"/helper"#)
        #expect(PasswordCommandQuoting.quote(odd, [#"x"y"#])
            == #""/tmp/say ""hi""/helper" "x""y""#)
    }

    @Test func emptyArgumentIsKeptAsEmptyQuotes() {
        #expect(PasswordCommandQuoting.quote(helper, [""])
            == #"/Applications/FlashDrive.app/Contents/MacOS/FlashDrive """#)
    }

    @Test func tabsAndNewlinesAreQuoted() {
        #expect(PasswordCommandQuoting.quote(helper, ["a\tb", "c\nd"])
            == "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive \"a\tb\" \"c\nd\"")
    }

    /// A reader for the same CSV rule (separator = space), so every quoted line is proven to split back
    /// into exactly the original fields.
    @Test(arguments: [
        ["/Applications/FlashDrive.app/Contents/MacOS/FlashDrive", "--rclone-config-password"],
        ["/Users/Jo Doe/Flash Drive.app/Contents/MacOS/FlashDrive", "--rclone-config-password"],
        [#"/tmp/q"uote/helper"#, "", "two words", #""leading"#],
    ])
    func roundTrips(_ fields: [String]) {
        let line = PasswordCommandQuoting.quote(URL(fileURLWithPath: fields[0]), Array(fields.dropFirst()))
        #expect(Self.splitSpaceSeparatedCSV(line) == fields)
    }

    /// Minimal RFC 4180 reader with ' ' as the separator (what Go's encoding/csv does for rclone).
    static func splitSpaceSeparatedCSV(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var chars = Array(line)[...]
        var atFieldStart = true
        while let c = chars.popFirst() {
            if atFieldStart && c == "\"" {
                while let q = chars.popFirst() {
                    if q == "\"" {
                        if chars.first == "\"" { current.append("\""); chars.removeFirst() } else { break }
                    } else {
                        current.append(q)
                    }
                }
                atFieldStart = false
            } else if c == " " {
                fields.append(current)
                current = ""
                atFieldStart = true
            } else {
                current.append(c)
                atFieldStart = false
            }
        }
        fields.append(current)
        return fields
    }
}
