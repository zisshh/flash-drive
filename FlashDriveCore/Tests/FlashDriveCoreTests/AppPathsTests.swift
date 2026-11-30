import Foundation
import Testing
@testable import FlashDriveCore

@Suite("AppPaths")
struct AppPathsTests {
    let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

    @Test func standardLayout() {
        let paths = AppPaths.standard(home: home)
        let support = "/Users/tester/Library/Application Support/com.example.flashdrive"
        #expect(paths.appSupport.path == support)
        #expect(paths.remotesDir.path == support + "/remotes")
        #expect(paths.remotesIndex.path == support + "/remotes.json")
        #expect(paths.settingsFile.path == support + "/settings.json")
        #expect(paths.cacheDir.path == support + "/vfs-cache")
        #expect(paths.runDir.path == support + "/run")
        #expect(paths.logsDir.path == "/Users/tester/Library/Logs/com.example.flashdrive")
    }

    @Test func cacheIsNotInLibraryCaches() {
        // §4.3: the cache holds pending uploads, so it must not live where the system may purge it.
        #expect(!AppPaths.standard(home: home).cacheDir.path.contains("/Library/Caches"))
    }

    @Test func customBundleID() {
        let paths = AppPaths.standard(home: home, bundleID: "org.test.fd")
        #expect(paths.appSupport.lastPathComponent == "org.test.fd")
        #expect(paths.logsDir.lastPathComponent == "org.test.fd")
    }

    @Test func perRemoteFiles() {
        let paths = AppPaths.standard(home: home)
        #expect(paths.configFile(for: "gdrive_1").path == paths.remotesDir.path + "/gdrive_1.conf")
        #expect(paths.logFile(for: "gdrive_1").path == paths.logsDir.path + "/gdrive_1.log")
        #expect(paths.runFile(for: "gdrive_1").path == paths.runDir.path + "/gdrive_1.json")
    }

    @Test func homeWithSpacesStaysUnescaped() {
        let paths = AppPaths.standard(home: URL(fileURLWithPath: "/Users/Jo Doe", isDirectory: true))
        #expect(paths.appSupport.path == "/Users/Jo Doe/Library/Application Support/com.example.flashdrive")
    }
}
