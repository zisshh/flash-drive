import AppKit
import FlashDriveCore

/// Process entry point. Modes, in this order (01-architecture.md §2, §5.2, §7 F19):
/// 1. `--rclone-config-password`: helper mode for rclone's `--password-command`. Handled BEFORE any SwiftUI or
///    AppKit startup and before the single-instance check (rclone calls it while the app runs): prints the config
///    password on stdout with no newline and exits 0, or exits 1 with the fixed message on stderr.
/// 2. `--render-snapshots`: the snapshot renderer.
///    `--self-test-shell` (DEBUG builds only): checks the menu bar item, its panel and the windows, then exits
///    (`ShellSelfTest`). It refuses to run unless `FLASHDRIVE_HOME` is inside a temporary folder.
/// 3. Single instance: an exclusive per-user lock (`InstanceLock`), taken before anything can start rclone. If
///    another FlashDrive holds it, this process asks that one to show itself as if reopened (`handOver`: the
///    checklist or the menu panel, shell review F6), brings it to the front and exits 0. The lock is held until exit.
/// 4. The menu-bar app.
@main
enum Entry {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains(PasswordHelperFlag.argument) {
            let launch = LaunchConfiguration.resolve(environment: ProcessInfo.processInfo.environment,
                                                     arguments: arguments, helperMode: true)
            let status = PasswordHelper.run(arguments: arguments, store: launch.secrets) { text in
                FileHandle.standardOutput.write(Data(text.utf8))
            }
            exit(status)
        }
        if arguments.contains(SnapshotRenderer.argument) {
            exit(SnapshotRenderer.run(arguments: arguments))
        }
        #if DEBUG
        if arguments.contains(ShellSelfTest.argument) {
            exit(ShellSelfTest.run(environment: ProcessInfo.processInfo.environment, arguments: arguments))
        }
        #endif
        switch InstanceLock.acquire(at: InstanceLock.defaultFile(bundleID: Bundle.main.bundleIdentifier ?? "com.example.flashdrive")) {
        case .acquired(let lock):
            withExtendedLifetime(lock) { FlashDriveApp.main() }
        case .heldByAnother(let pid):
            handOver(to: pid)
            bringForward(pid)
            exit(0)
        case .unavailable(let reason):
            // No lock file at all (a broken per-user folder): fall back to the bundle-ID check, as before.
            SystemDiagnosticLog(category: "app").error("single-instance lock unavailable: \(reason)")
            if let other = otherInstance() {
                other.activate()
                exit(0)
            }
            FlashDriveApp.main()
        }
    }

    /// The hand-over from a second copy to the running one: a distributed notification naming the holder's process,
    /// which the holder answers like a reopen (`AppDelegate.applicationShouldHandleReopen`).
    static let handOverName = Notification.Name("com.example.flashdrive.reopen")

    /// Second copy: asks the copy holding the lock to show itself. `pid` nil (the lock file named no process) asks
    /// whichever copy is running.
    static func handOver(to pid: Int32?) {
        DistributedNotificationCenter.default().postNotificationName(handOverName, object: pid.map { String($0) },
                                                                     userInfo: nil, deliverImmediately: true)
    }

    /// First copy: runs `reopen` when a second copy hands over to this process.
    @MainActor
    static func observeHandOver(_ reopen: @escaping @MainActor @Sendable () -> Void) {
        let me = String(ProcessInfo.processInfo.processIdentifier)
        DistributedNotificationCenter.default().addObserver(forName: handOverName, object: nil, queue: .main) { note in
            let target = note.object as? String
            guard target == nil || target == me else { return }
            MainActor.assumeIsolated { reopen() }
        }
    }

    /// The holder may have only just started, before AppKit registered it, so this looks for up to 2 s.
    static func bringForward(_ pid: Int32?) {
        for _ in 0..<20 {
            if let pid, let holder = NSRunningApplication(processIdentifier: pid) {
                holder.activate()
                return
            }
            if let other = otherInstance() {
                other.activate()
                return
            }
            usleep(100_000)
        }
    }

    /// Two instances would each adopt or clean the other's mounts (F15), so a second launch only brings the first
    /// one forward.
    static func otherInstance() -> NSRunningApplication? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { $0.processIdentifier != me && !$0.isTerminated }
    }
}
