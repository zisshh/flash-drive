import Foundation
import Testing

/// Runs `body` with a fresh, empty folder under the system temporary folder, for tests that need the real file
/// system, and takes the folder and everything in it away again when `body` returns, throws or records an issue.
/// A folder that cannot be taken away is recorded as an issue. scripts/test.sh also fails any run that leaves a
/// `flashdrive-` entry behind in the temporary folder.
func withScratchFolder<T>(_ name: String, isolation: isolated (any Actor)? = #isolation,
                          _ body: (URL) async throws -> T) async throws -> T {
    let folder = FileManager.default.temporaryDirectory
        .appending(path: "flashdrive-tests-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            Issue.record("the scratch folder \(folder.path) was left behind: \(error)")
        }
    }
    return try await body(folder)
}
