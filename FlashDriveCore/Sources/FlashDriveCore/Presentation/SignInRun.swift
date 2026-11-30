import Foundation

/// One window's sign-in (Add storage, Sign in again; §5.5, §6.3). Each `start` is a run of its own: it cancels the
/// run before and follows the new stream with `AddRemoteFlow.follow`. Only the current run may change the window's
/// state, so a cancelled run that ends late (its rclone child is still stopping) cannot overwrite the new run's.
@MainActor
public final class SignInRun {
    private var current: UInt64 = 0
    private var task: Task<Void, Never>?

    public init() {}

    /// Cancels the run before and, once that run's task has ended, follows the stream `open` returns; `apply` gets
    /// each change of this run. The stream is opened only then because the old run's flight counts as stopping
    /// only once its task has let go of its stream: opened earlier, `RemoteStore` could still see the old flight as
    /// running and turn the new one down. The old task ends at once; it does not wait for rclone.
    @discardableResult
    public func start(_ open: @escaping @MainActor () -> AsyncThrowingStream<AuthProgress, any Error>,
                      apply: @escaping @MainActor (AddRemoteFlow.Change) -> Void) -> Task<Void, Never> {
        let previous = task
        previous?.cancel()
        current &+= 1
        let run = current
        let task = Task { [weak self] in
            await previous?.value
            let isCurrent = { self?.current == run }   // false once a later `start` has replaced this run
            guard !Task.isCancelled else {   // cancelled before it began: nothing was started
                if isCurrent() { apply { AddRemoteFlow.reduce($0, error: CancellationError()) } }
                return
            }
            await AddRemoteFlow.follow(open()) { change in
                if isCurrent() { apply(change) }
            }
        }
        self.task = task
        return task
    }

    /// *Cancel* (or closing the window) while the window shows `state`. The run then ends as a cancel, which
    /// `follow` reports as the form. Not while saving (`AddRemoteFlow.canCancel`): the save cannot be stopped, so
    /// the run goes on to done. Returns whether the run was cancelled.
    @discardableResult
    public func cancel(in state: AddRemoteFlowState) -> Bool {
        guard AddRemoteFlow.canCancel(state) else { return false }
        task?.cancel()
        return true
    }
}
