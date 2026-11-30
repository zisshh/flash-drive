import Foundation
import Testing
@testable import FlashDriveCore

/// `RemoteIndex`: `remotes.json`, the secret-free list of `RemoteRecord`s (01 §3.3, §5.2), via `FileSystemProbing`.
@Suite("RemoteIndex")
struct RemoteIndexTests {
    let file = URL(fileURLWithPath: "/home/Library/Application Support/com.example.flashdrive/remotes.json")

    static let records = [
        RemoteRecord(id: "gd", displayName: "Google Drive", provider: .googleDrive, autoMount: true,
                     createdAt: FakeClock.epoch),
        RemoteRecord(id: "db", displayName: "Dropbox", provider: .dropbox, autoMount: false,
                     createdAt: FakeClock.epoch.addingTimeInterval(60)),
    ]

    /// `remotes.json` written before `rootPath` existed still loads; the field is then nil.
    @Test func anOlderIndexWithoutRootPathStillLoads() throws {
        let fs = FakeFileSystem()
        fs.addFile(file, data: Data(#"""
            {"remotes":[{"autoMount":true,"createdAt":"2027-01-15T08:00:00Z","displayName":"Google Drive","id":"gd","provider":"drive"}]}
            """#.utf8))
        let records = try RemoteIndex(file: file, fs: fs).load()
        #expect(records == [Self.records[0]])
        #expect(records.first?.rootPath == nil)
    }

    @Test func rootPathRoundTripsAndIsOmittedWhenNil() throws {
        let fs = FakeFileSystem()
        let index = RemoteIndex(file: file, fs: fs)
        let local = RemoteRecord(id: "photos", displayName: "Photos", provider: .local, autoMount: true,
                                 createdAt: FakeClock.epoch, rootPath: "/Users/tester/My Photos")
        try index.save([local, Self.records[0]])
        #expect(try index.load() == [local, Self.records[0]])
        #expect(try index.load().first?.rootPath == "/Users/tester/My Photos")
        let text = String(decoding: try #require(fs.node(file)).data, as: UTF8.self)
        #expect(text.components(separatedBy: "\"rootPath\"").count == 2, "only the local record has the key:\n\(text)")
    }

    @Test func missingFileIsAnEmptyIndex() throws {
        #expect(try RemoteIndex(file: file, fs: FakeFileSystem()).load().isEmpty)
    }

    @Test func roundTripsInOrder() throws {
        let fs = FakeFileSystem()
        let index = RemoteIndex(file: file, fs: fs)
        try index.save(Self.records)
        #expect(try index.load() == Self.records)
    }

    @Test func writesReadableJSONWithIsoDatesAndPrivateMode() throws {
        let fs = FakeFileSystem()
        try RemoteIndex(file: file, fs: fs).save(Self.records)
        let node = try #require(fs.node(file))
        #expect(node.posixPermissions == 0o600)
        let text = String(decoding: node.data, as: UTF8.self)
        #expect(text.contains(#""id" : "gd""#))
        #expect(text.contains(#""provider" : "drive""#))
        #expect(text.contains("2027-01-15T"))
    }

    @Test func corruptFileThrowsInsteadOfLosingRemotes() throws {
        let fs = FakeFileSystem()
        fs.addFile(file, data: Data("{not json".utf8))
        #expect(throws: RemoteIndex.CorruptIndex.self) { try RemoteIndex(file: file, fs: fs).load() }
    }

    @Test func readErrorsPropagate() throws {
        let fs = FakeFileSystem()
        fs.addFile(file, data: Data("{}".utf8))
        fs.setFailure(CocoaError(.fileReadNoPermission), for: file)
        #expect(throws: CocoaError.self) { try RemoteIndex(file: file, fs: fs).load() }
    }
}
