import Foundation
import os

/// Where Core reports a failure that has no screen of its own (a run record that could not be written, a quarantine
/// fix that failed). Messages name paths, remote IDs and exit codes only, never a secret.
public protocol DiagnosticLogging: Sendable {
    func error(_ message: String)
}

/// The unified log, subsystem `com.example.flashdrive`.
public struct SystemDiagnosticLog: DiagnosticLogging {
    let logger: Logger

    public init(category: String = "core") {
        logger = Logger(subsystem: "com.example.flashdrive", category: category)
    }

    public func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}
