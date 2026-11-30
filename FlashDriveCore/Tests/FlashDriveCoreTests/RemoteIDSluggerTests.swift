import Foundation
import Testing
@testable import FlashDriveCore

/// `RemoteIDSlugger`: display name → `RemoteID` (`^[a-z][a-z0-9_]{0,31}$`), unique among existing ids (01 §3.0, §3.3).
@Suite("RemoteIDSlugger")
struct RemoteIDSluggerTests {
    @Test(arguments: [
        ("Google Drive", "google_drive"),
        ("My  Dropbox!!", "my_dropbox"),
        ("  Work / Docs  ", "work_docs"),
        ("Café Fotos", "cafe_fotos"),
        ("ÜBER", "uber"),
        ("already_ok", "already_ok"),
        ("2024 Archive", "r_2024_archive"),
        ("___", "remote"),
        ("", "remote"),
        ("日本語", "remote"),
        ("a-b.c", "a_b_c"),
    ])
    func slugOfDisplayName(name: String, expected: String) {
        #expect(RemoteIDSlugger.slug(for: name, existing: []) == expected)
    }

    @Test func everySlugMatchesTheRemoteIDPattern() {
        let names = ["Google Drive", "", "9", "x", String(repeating: "Long Name ", count: 20), "Ünïcödé", "a_", "_a", "--"]
        for name in names {
            let id = RemoteIDSlugger.slug(for: name, existing: [])
            #expect(RemoteIDSlugger.isValid(id), "\(name) → \(id)")
        }
    }

    @Test func longNamesAreCutTo32WithoutATrailingUnderscore() {
        let id = RemoteIDSlugger.slug(for: "abcdefghijklmnopqrstuvwxyz abcde fgh", existing: [])
        #expect(id.count <= 32)
        #expect(id == "abcdefghijklmnopqrstuvwxyz_abcde")
        let cut = RemoteIDSlugger.slug(for: String(repeating: "a", count: 31) + " b", existing: [])
        #expect(cut == String(repeating: "a", count: 31))
    }

    @Test func clashesGetANumericSuffix() {
        #expect(RemoteIDSlugger.slug(for: "Google Drive", existing: ["google_drive"]) == "google_drive_2")
        #expect(RemoteIDSlugger.slug(for: "Google Drive", existing: ["google_drive", "google_drive_2"]) == "google_drive_3")
        #expect(RemoteIDSlugger.slug(for: "Other", existing: ["google_drive"]) == "other")
    }

    @Test func suffixedLongNamesStayWithin32() {
        let base = String(repeating: "a", count: 32)
        let id = RemoteIDSlugger.slug(for: base, existing: [base])
        #expect(id == String(repeating: "a", count: 30) + "_2")
        #expect(RemoteIDSlugger.isValid(id))
    }

    @Test func manyClashesAllStayUnique() {
        var existing: Set<RemoteID> = []
        for _ in 0..<25 {
            let id = RemoteIDSlugger.slug(for: "Drive", existing: existing)
            #expect(!existing.contains(id))
            #expect(RemoteIDSlugger.isValid(id))
            existing.insert(id)
        }
        #expect(existing.count == 25)
    }

    @Test(arguments: ["a", "gd", "google_drive_2", "a" + String(repeating: "0", count: 31)])
    func validIDs(id: String) {
        #expect(RemoteIDSlugger.isValid(id))
    }

    @Test(arguments: ["", "2a", "_a", "A", "a-b", "a b", "a" + String(repeating: "0", count: 32), "é"])
    func invalidIDs(id: String) {
        #expect(!RemoteIDSlugger.isValid(id))
    }
}
