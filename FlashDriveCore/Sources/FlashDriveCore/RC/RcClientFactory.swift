import Foundation

/// Makes a real `RcClient` per endpoint (01-architecture.md §3.4). MountManager (S4) asks for one per mount.
public struct RcClientFactory: RcClientMaking {
    private let session: URLSession
    private let timeouts: RcTimeouts

    public init(session: URLSession = .shared, timeouts: RcTimeouts = .standard) {
        self.session = session
        self.timeouts = timeouts
    }

    public func client(for endpoint: RcEndpoint) -> any RcClienting {
        RcClient(endpoint: endpoint, session: session, timeouts: timeouts)
    }
}
