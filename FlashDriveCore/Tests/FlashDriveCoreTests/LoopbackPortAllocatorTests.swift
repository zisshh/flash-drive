import Darwin
import Foundation
import Testing
@testable import FlashDriveCore

@Suite("LoopbackPortAllocator")
struct LoopbackPortAllocatorTests {
    @Test func returnsAnEphemeralPort() throws {
        let port = try LoopbackPortAllocator().freeLoopbackPort()
        #expect(port >= 1024)
    }

    /// The probe socket is closed again, so the port can be bound on 127.0.0.1 straight away.
    @Test func portIsFreeAfterwards() throws {
        let port = try LoopbackPortAllocator().freeLoopbackPort()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(bound == 0, "errno \(errno)")
    }

    @Test func successiveCallsSpreadOverPorts() throws {
        let allocator = LoopbackPortAllocator()
        let ports = try Set((0..<20).map { _ in try allocator.freeLoopbackPort() })
        #expect(ports.count > 1)
    }

    @Test func feedsRandomEndpoints() throws {
        let endpoint = try RcEndpoint.random(portAllocator: LoopbackPortAllocator())
        #expect(endpoint.port >= 1024)
    }
}
