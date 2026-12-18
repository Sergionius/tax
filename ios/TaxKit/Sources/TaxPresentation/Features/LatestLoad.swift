import Foundation
import Observation

/// One replaceable read. Cancellation alone is not enough: a repository may
/// still return a value or throw a non-cancellation error after being replaced.
@MainActor
@Observable
final class LatestLoad<Value: Sendable> {
    private(set) var isLoading = false
    private(set) var error: String?
    @ObservationIgnored private var current: Task<Value, Error>?

    func clearError() { error = nil }

    func cancel() {
        current?.cancel()
        current = nil
        isLoading = false
        error = nil
    }

    func run(_ read: @escaping @Sendable () async throws -> Value, apply: (Value) -> Void) async {
        guard !Task.isCancelled else { return }
        current?.cancel()
        let task = Task { try await read() }
        current = task
        isLoading = true
        error = nil
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard current == task else { return }
        current = nil
        isLoading = false
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let value): apply(value)
        case .failure(let failure) where !(failure is CancellationError): error = failure.localizedDescription
        case .failure: break
        }
    }
}
