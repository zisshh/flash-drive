import Foundation
import Testing
@testable import FlashDriveCore

/// `RcEndpoint.random` (implemented in S0's Interfaces/RC.swift) and S2's description of an endpoint.
@Suite("RcEndpoint")
struct RcEndpointTests {
    struct FixedPort: PortAllocating {
        var port: UInt16
        func freeLoopbackPort() throws -> UInt16 { port }
    }

    struct NoPort: PortAllocating {
        struct Exhausted: Error {}
        func freeLoopbackPort() throws -> UInt16 { throw Exhausted() }
    }

    @Test func lengthsAndPort() throws {
        let endpoint = try RcEndpoint.random(portAllocator: FixedPort(port: 50_123))
        #expect(endpoint.port == 50_123)
        #expect(endpoint.user.count == 16)
        #expect(endpoint.password.count == 32)
    }

    @Test func urlSafeCharsetOnly() throws {
        let alphabet = Set(RcEndpoint.urlSafeAlphabet)
        #expect(alphabet.count == 64)
        var seen = Set<Character>()
        for _ in 0..<400 {
            let endpoint = try RcEndpoint.random(portAllocator: FixedPort(port: 1))
            #expect(Set(endpoint.user).isSubset(of: alphabet))
            #expect(Set(endpoint.password).isSubset(of: alphabet))
            seen.formUnion(endpoint.user)
            seen.formUnion(endpoint.password)
        }
        // 400 × 48 draws from 64 symbols: every symbol shows up (a missing one has probability < 1e-100).
        #expect(seen == alphabet)
    }

    /// 32 chars × 6 bits = 192 bits of password; no collisions and no shared user/password.
    @Test func strength() throws {
        let endpoints = try (0..<1_000).map { _ in try RcEndpoint.random(portAllocator: FixedPort(port: 1)) }
        #expect(Set(endpoints.map(\.password)).count == 1_000)
        #expect(Set(endpoints.map(\.user)).count == 1_000)
        #expect(endpoints.allSatisfy { !$0.password.contains($0.user) })
        #expect(Double(32) * log2(Double(RcEndpoint.urlSafeAlphabet.count)) == 192)
    }

    @Test func allocatorFailurePropagates() {
        #expect(throws: NoPort.Exhausted.self) { try RcEndpoint.random(portAllocator: NoPort()) }
    }

    @Test func descriptionMasksPassword() {
        let endpoint = RcEndpoint(port: 5572, user: "abcdefghijklmnop", password: "FIXTURE-SECRET-7-0123456789abcdef")
        #expect(String(describing: endpoint) == "RcEndpoint(127.0.0.1:5572, user: abcdefghijklmnop, password: ***)")
        #expect(String(reflecting: endpoint) == String(describing: endpoint))
        var dumped = ""
        dump(endpoint, to: &dumped)
        #expect(!dumped.contains("FIXTURE-SECRET-7"))
    }
}
