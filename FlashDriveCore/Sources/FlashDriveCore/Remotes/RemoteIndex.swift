import Foundation

/// `remotes.json`: the app's list of `RemoteRecord`s (01 §3.3, §5.2). It holds no secrets: credentials live only
/// in the encrypted `remotes/<id>.conf`. All IO goes through `FileSystemProbing`.
public struct RemoteIndex: Sendable {
    /// The file exists but is not a valid index. Never treated as empty, so a bad file cannot erase the list.
    public struct CorruptIndex: Error, Equatable, Sendable {
        public var file: URL
    }

    private struct Document: Codable {
        var remotes: [RemoteRecord]
    }

    public let file: URL
    private let fs: any FileSystemProbing

    public init(file: URL, fs: any FileSystemProbing) {
        self.file = file
        self.fs = fs
    }

    /// The records in saved order; `[]` when the file does not exist yet.
    public func load() throws -> [RemoteRecord] {
        guard fs.exists(file) else { return [] }
        let data = try fs.readFile(file)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Document.self, from: data).remotes
        } catch {
            throw CorruptIndex(file: file)
        }
    }

    /// Atomic replace, mode 0600.
    public func save(_ records: [RemoteRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try fs.writeFile(try encoder.encode(Document(remotes: records)), to: file, posixPermissions: 0o600)
    }
}
