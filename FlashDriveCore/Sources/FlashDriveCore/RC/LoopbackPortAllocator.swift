import Darwin
import Foundation

/// Picks a free TCP port for an rc server: bind 127.0.0.1:0, read the port the kernel chose, close
/// (01-architecture.md §3.4). The port is free when this returns, but another process could take it before
/// rclone binds it; S4 handles that race as `.portInUse` and relaunches on a new endpoint.
public struct LoopbackPortAllocator: PortAllocating {
    public struct AllocationError: Error, Equatable, Sendable {
        /// The failing call: `socket`, `bind` or `getsockname`.
        public var call: String
        public var errno: Int32
    }

    public init() {}

    public func freeLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw AllocationError(call: "socket", errno: errno) }
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else { throw AllocationError(call: "bind", errno: errno) }

        var chosen = sockaddr_in()
        var chosenLength = length
        let named = withUnsafeMutablePointer(to: &chosen) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &chosenLength) }
        }
        guard named == 0 else { throw AllocationError(call: "getsockname", errno: errno) }
        return UInt16(bigEndian: chosen.sin_port)
    }
}
