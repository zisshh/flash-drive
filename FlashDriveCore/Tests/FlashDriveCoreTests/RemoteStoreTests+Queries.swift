import Foundation
import Testing
@testable import FlashDriveCore

/// `RemoteStore.list`, `remove` and `spaceUsage` (split from RemoteStoreTests.swift for the file length limit).
extension RemoteStoreTests {
    // MARK: - List, remove, spaceUsage

    @Test func listIsTheIndexIntersectedWithListremotesPerFile() async throws {
        let h = Harness()
        try h.addRecord(Self.record("gd"))
        try h.addRecord(Self.record("db", "Dropbox", .dropbox))
        try h.addRecord(Self.record("gone", "Gone", .dropbox), conf: false)
        h.runner.on(argsPrefix: ["listremotes", "--long", "--config", h.conf("gd").path],
                    respond: .result(ProcessResult(exitCode: 0, stdout: Data("gd:     drive\n".utf8))))
        h.runner.on(argsPrefix: ["listremotes", "--long", "--config", h.conf("db").path],
                    respond: .result(ProcessResult(exitCode: 0, stdout: Data("other:  dropbox\n".utf8))))
        #expect(try await h.store.list() == [Self.record("gd")])
        #expect(h.runner.recorded.map(\.arguments) == [
            ["listremotes", "--long", "--config", h.conf("gd").path, "--password-command", Self.passwordCommand,
             "--ask-password=false"],
            ["listremotes", "--long", "--config", h.conf("db").path, "--password-command", Self.passwordCommand,
             "--ask-password=false"],
        ])
    }

    @Test func listReturnsTheRootPathOfALocalRemote() async throws {
        let h = Harness()
        var local = Self.record("photos", "Photos", .local)
        local.rootPath = "/Users/tester/My Photos"
        try h.addRecord(local)
        h.runner.on(argsPrefix: ["listremotes"], respond: .result(ProcessResult(
            exitCode: 0, stdout: Data("photos: local /Users/tester/My Photos\n".utf8))))
        #expect(try await h.store.list() == [local])
    }

    @Test func listToleratesTheDescriptionColumn() async throws {
        let h = Harness()
        try h.addRecord(Self.record("scratch", "Scratch", .local))
        h.runner.on(argsPrefix: ["listremotes"],
                    respond: .result(ProcessResult(exitCode: 0, stdout: Data("scratch: local /tmp/fd it/src\n".utf8))))
        #expect(try await h.store.list().map(\.id) == ["scratch"])
    }

    @Test func listWithoutRemotesRunsNothing() async throws {
        let h = Harness()
        #expect(try await h.store.list().isEmpty)
        #expect(h.runner.recorded.isEmpty)
    }

    @Test func listReportsAnUnavailablePassword() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.runner.on(argsPrefix: ["listremotes"], respond: .result(ProcessResult(exitCode: 1, stderr: Data(
            #"2026/11/27 14:41:42 CRITICAL: Failed to load config file "/x/gd.conf": password command failed: exit status 1"#.utf8))))
        await #expect(throws: RemoteStoreError.configPasswordUnavailable) { try await h.store.list() }
    }

    @Test func listReportsOtherFailuresWithARedactedSummary() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.runner.on(argsPrefix: ["listremotes"], respond: .result(ProcessResult(exitCode: 1, stderr: Data(
            "NOTICE: first\n2026/11/27 14:41:42 CRITICAL: broken token={\"access_token\":\"FIXTURE-SECRET-2\"}\n".utf8))))
        let error = await #expect(throws: RemoteStoreError.self) { try await h.store.list() }
        guard case .rcloneFailed(exitCode: 1, let summary) = error else {
            Issue.record("expected rcloneFailed(1), got \(String(describing: error))")
            return
        }
        #expect(summary.hasPrefix("CRITICAL: broken token="))   // last line, timestamp stripped
        #expect(!summary.contains("FIXTURE-SECRET-2"))
    }

    @Test func removeDeletesTheConfigAndTheIndexEntry() async throws {
        let h = Harness()
        try h.addRecord(Self.record("gd"))
        try h.addRecord(Self.record("db", "Dropbox", .dropbox))
        try await h.store.remove("gd")
        #expect(!h.fs.exists(h.conf("gd")))
        #expect(try h.index().map(\.id) == ["db"])
        await #expect(throws: RemoteStoreError.notFound("gd")) { try await h.store.remove("gd") }
        #expect(h.runner.recorded.isEmpty)
    }

    @Test func spaceUsageRunsAboutJSONOnTheRemotesOwnConfig() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.runner.on(argsPrefix: ["about"], respond: .result(ProcessResult(exitCode: 0, stdout: Data(
            #"{"total": 16106127360, "used": 1073741824, "free": 15032385536, "trashed": 0, "other": 52428800}"#.utf8))))
        let usage = try await h.store.spaceUsage("gd")
        #expect(usage == SpaceUsage(total: 16_106_127_360, used: 1_073_741_824, free: 15_032_385_536, trashed: 0,
                                    other: 52_428_800))
        #expect(h.runner.recorded.map(\.arguments) == [[
            "about", "gd:", "--json", "--config", h.conf("gd").path, "--password-command", Self.passwordCommand,
            "--ask-password=false",
        ]])
    }

    /// 01 §3.3: never for a mounted remote (its own rc answers `operations/about`). While `run/<id>.json` exists the
    /// remote is mounted, so the store answers nil without starting a second rclone on the same config and token.
    @Test func spaceUsageIsNeverRunForAMountedRemote() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.fs.addFile(h.paths.runFile(for: "gd"), data: Data("{}".utf8))
        #expect(try await h.store.spaceUsage("gd") == nil)
        #expect(h.runner.recorded.isEmpty)
    }

    @Test func spaceUsageOfABackendWithoutAboutIsNil() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.runner.on(argsPrefix: ["about"], respond: .result(ProcessResult(exitCode: 1, stderr: Data(
            "2026/11/27 12:00:00 CRITICAL: Failed to about: gd: doesn't support about\n".utf8))))
        #expect(try await h.store.spaceUsage("gd") == nil)
    }

    @Test func spaceUsageErrors() async throws {
        let h = Harness()
        await #expect(throws: RemoteStoreError.notFound("gd")) { try await h.store.spaceUsage("gd") }
        try h.addRecord(Self.record())
        h.runner.on(argsPrefix: ["about"], respond: .result(ProcessResult(exitCode: 0, stdout: Data("not json".utf8))))
        await #expect(throws: RemoteStoreError.rcloneFailed(exitCode: 0, summary: "rclone about printed unreadable JSON")) {
            try await h.store.spaceUsage("gd")
        }
    }
}
