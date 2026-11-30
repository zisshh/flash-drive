import Foundation
import Testing
@testable import FlashDriveCore

@Suite("SettingsStore")
struct SettingsStoreTests {
    let file = URL(fileURLWithPath: "/Users/tester/Library/Application Support/com.example.flashdrive/settings.json")
    var backup: URL { URL(fileURLWithPath: file.path + ".bak") }

    static let custom = FlashDriveSettings(
        mountRoot: URL(fileURLWithPath: "/Users/tester/Cloud Drives", isDirectory: true),
        cacheMaxSize: .gib(20), cacheMinFreeSpace: .gib(8), cacheMaxAge: .hours(48),
        readAhead: .mib(128), bufferSize: .mib(32), writeBack: .seconds(10),
        dirCacheTime: .minutes(10), pollInterval: .seconds(30),
        preferredRuntime: .macFUSE, allowNFSFallback: true, useFuseTNFSBackend: true, useNoMtime: true,
        rclonePathOverride: URL(fileURLWithPath: "/opt/rclone/rclone"))

    @Test func missingFileLoadsDefault() async {
        let store = SettingsStore(file: file, fs: FakeFileSystem())
        #expect(await store.load() == .default)
    }

    @Test func roundTripThroughAFreshStore() async throws {
        let fs = FakeFileSystem()
        try await SettingsStore(file: file, fs: fs).save(Self.custom)
        #expect(fs.exists(file))
        #expect(await SettingsStore(file: file, fs: fs).load() == Self.custom)
    }

    @Test func roundTripOfTheDefault() async throws {
        let fs = FakeFileSystem()
        try await SettingsStore(file: file, fs: fs).save(.default)
        #expect(await SettingsStore(file: file, fs: fs).load() == .default)
    }

    @Test func savedFileIsJSON() async throws {
        let fs = FakeFileSystem()
        try await SettingsStore(file: file, fs: fs).save(Self.custom)
        let data = try fs.readFile(file)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["allowNFSFallback"] as? Bool == true)
        #expect(object?["useNoMtime"] as? Bool == true)
    }

    @Test func corruptFileFallsBackToDefaultAndKeepsBak() async {
        let fs = FakeFileSystem()
        let garbage = Data("{ not json".utf8)
        fs.addFile(file, data: garbage)
        let store = SettingsStore(file: file, fs: fs)
        #expect(await store.load() == .default)
        #expect(fs.node(backup)?.data == garbage)
        #expect(!fs.exists(file))
        // The next launch sees no file and no corruption, and the .bak is left alone.
        #expect(await SettingsStore(file: file, fs: fs).load() == .default)
        #expect(fs.node(backup)?.data == garbage)
    }

    @Test func wrongTypeIsCorruptToo() async {
        let fs = FakeFileSystem()
        let wrong = Data(#"{"allowNFSFallback":"yes"}"#.utf8)
        fs.addFile(file, data: wrong)
        #expect(await SettingsStore(file: file, fs: fs).load() == .default)
        #expect(fs.node(backup)?.data == wrong)
    }

    @Test func partialFileKeepsDefaultsForMissingKeys() async {
        let fs = FakeFileSystem()
        fs.addFile(file, data: Data(#"{"allowNFSFallback":true}"#.utf8))
        var expected = FlashDriveSettings.default
        expected.allowNFSFallback = true
        #expect(await SettingsStore(file: file, fs: fs).load() == expected)
        #expect(!fs.exists(backup))
    }

    @Test func unreadableFileLoadsDefaultWithoutBak() async throws {
        let fs = FakeFileSystem()
        fs.addFile(file, data: try JSONEncoder().encode(Self.custom))
        fs.setFailure(CocoaError(.fileReadNoPermission), for: file)
        #expect(await SettingsStore(file: file, fs: fs).load() == .default)
        #expect(!fs.exists(backup))
    }

    @Test func saveFailurePropagates() async {
        let fs = FakeFileSystem()
        fs.setFailure(CocoaError(.fileWriteNoPermission), for: file)
        await #expect(throws: CocoaError.self) {
            try await SettingsStore(file: file, fs: fs).save(Self.custom)
        }
    }

    @Test func saveCreatesTheParentFolder() async throws {
        let fs = FakeFileSystem()
        try await SettingsStore(file: file, fs: fs).save(.default)
        #expect(fs.isDirectory(file.deletingLastPathComponent()))
    }

    @Test func changesEmitsEachSave() async throws {
        let store = SettingsStore(file: file, fs: FakeFileSystem())
        var iterator = store.changes.makeAsyncIterator()
        try await store.save(Self.custom)
        var second = Self.custom
        second.useNoMtime = false
        try await store.save(second)
        #expect(await iterator.next() == Self.custom)
        #expect(await iterator.next() == second)
    }

    @Test func everySubscriberGetsTheChange() async throws {
        let store = SettingsStore(file: file, fs: FakeFileSystem())
        var a = store.changes.makeAsyncIterator()
        var b = store.changes.makeAsyncIterator()
        try await store.save(Self.custom)
        #expect(await a.next() == Self.custom)
        #expect(await b.next() == Self.custom)
    }

    @Test func failedSaveEmitsNothing() async throws {
        let fs = FakeFileSystem()
        let store = SettingsStore(file: file, fs: fs)
        var iterator = store.changes.makeAsyncIterator()
        fs.setFailure(CocoaError(.fileWriteNoPermission), for: file)
        _ = try? await store.save(Self.custom)
        fs.setFailure(nil, for: file)
        try await store.save(.default)
        #expect(await iterator.next() == .default)
    }

    @Test func loadEmitsNothing() async throws {
        let fs = FakeFileSystem()
        fs.addFile(file, data: try JSONEncoder().encode(Self.custom))
        let store = SettingsStore(file: file, fs: fs)
        var iterator = store.changes.makeAsyncIterator()
        _ = await store.load()
        try await store.save(.default)
        #expect(await iterator.next() == .default)
    }
}
