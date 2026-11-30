import Foundation
import Testing
@testable import FlashDriveCore

@Suite("ByteCount")
struct ByteCountTests {
    @Test func constructorsAreBase1024() {
        #expect(ByteCount.gib(1).bytes == 1_073_741_824)
        #expect(ByteCount.mib(1).bytes == 1_048_576)
        #expect(ByteCount.gib(10).bytes == 10 * 1_073_741_824)
    }

    @Test("rclone suffix", arguments: [
        (ByteCount.gib(10), "10G"),
        (ByteCount.gib(5), "5G"),
        (ByteCount.mib(64), "64M"),
        (ByteCount.mib(16), "16M"),
        (ByteCount.mib(1536), "1536M"),
        (ByteCount.mib(2048), "2G"),
        (ByteCount.gib(1024), "1T"),
        (ByteCount(bytes: 1024), "1K"),
        (ByteCount(bytes: 1536), "1536B"),
        (ByteCount(bytes: 1), "1B"),
        (ByteCount(bytes: 0), "0"),
        (ByteCount(bytes: -1), "off")
    ])
    func suffix(_ count: ByteCount, _ expected: String) {
        #expect(count.rcloneSuffix == expected)
    }

    @Test func ordering() {
        #expect(ByteCount.mib(1023) < ByteCount.gib(1))
        #expect(!(ByteCount.gib(1) < ByteCount.mib(1024)))
        #expect(ByteCount.gib(1) == ByteCount.mib(1024))
    }

    @Test func codableRoundTrip() throws {
        let data = try JSONEncoder().encode(ByteCount.gib(3))
        #expect(try JSONDecoder().decode(ByteCount.self, from: data) == .gib(3))
    }
}
