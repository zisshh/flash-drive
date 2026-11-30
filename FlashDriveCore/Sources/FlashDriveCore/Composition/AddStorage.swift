import Foundation

extension FlashDriveComposition {
    /// `RemoteStore.add`, after making sure the config password exists. The remote list is reloaded before
    /// `.finished` is passed on, so *Mount now* finds the new remote. Cancelling the consuming task cancels the add.
    public nonisolated func addRemote(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, any Error> {
        let services = services
        let (stream, sink) = AsyncThrowingStream.makeStream(of: AuthProgress.self)
        let task = Task { [weak self] in
            do {
                _ = try ConfigPasswordProvider(store: services.secrets).passwordCreatingIfNeeded()
            } catch {
                sink.finish(throwing: RemoteStoreError.configPasswordUnavailable)
                return
            }
            do {
                for try await step in services.remotes.add(new) {
                    if case .finished = step { await self?.reloadRemotes() }
                    sink.yield(step)
                }
                sink.finish()
            } catch {
                sink.finish(throwing: error)
            }
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }
}
