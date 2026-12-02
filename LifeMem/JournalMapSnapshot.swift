import MapKit

/// MapKit can discard its completion handler when cancelled. The caller owns the deadline.
@MainActor
final class JournalMapSnapshot {
    typealias Completion = @MainActor (MKMapSnapshotter.Snapshot?) -> Void
    private let start: (@escaping Completion) -> Void
    private let cancel: () -> Void
    private var continuation: CheckedContinuation<MKMapSnapshotter.Snapshot?, Never>?
    private var deadline: Task<Void, Never>?

    init(start: @escaping (@escaping Completion) -> Void, cancel: @escaping () -> Void) {
        self.start = start
        self.cancel = cancel
    }

    convenience init(options: MKMapSnapshotter.Options) {
        let snapshotter = MKMapSnapshotter(options: options)
        self.init(start: { complete in
            snapshotter.start(with: .main) { snapshot, _ in
                Task { @MainActor in complete(snapshot) }
            }
        }, cancel: snapshotter.cancel)
    }

    func load(timeout: Duration = .seconds(2)) async -> MKMapSnapshotter.Snapshot? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                self.continuation = continuation
                deadline = Task {
                    do { try await Task.sleep(for: timeout) }
                    catch { return }
                    finish(nil, cancelling: true)
                }
                start { [weak self] snapshot in self?.finish(snapshot, cancelling: false) }
            }
        } onCancel: { Task { @MainActor in self.finish(nil, cancelling: true) } }
    }

    private func finish(_ snapshot: MKMapSnapshotter.Snapshot?, cancelling: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.cancel()
        deadline = nil
        continuation.resume(returning: snapshot)
        if cancelling { cancel() }
    }
}
