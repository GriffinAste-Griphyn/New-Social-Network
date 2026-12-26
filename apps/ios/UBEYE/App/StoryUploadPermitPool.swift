import Foundation

/// Submitted work goes first, with a speculative grant after three submitted
/// grants when both are waiting. FIFO is preserved within each priority.
@MainActor
final class StoryUploadPermitPool {
    static let videoPreparation = StoryUploadPermitPool(limit: 1)
    static let videoTransfer = StoryUploadPermitPool(limit: 1)
    static let photoTransfer = StoryUploadPermitPool(limit: 2)
    private let limit: Int
    private var active = 0
    @MainActor private struct Waiter {
        let id: UUID
        let priority: StoryUploadWorkPriority
        let owner: StoryUploadJobOwnership?
        let continuation: CheckedContinuation<Void, Error>
        var effectivePriority: StoryUploadWorkPriority { owner?.priority ?? priority }
    }
    private var waiters: [Waiter] = []
    private var submittedGrants = 0

    init(limit: Int) { self.limit = max(limit, 1) }

    func acquire(priority: StoryUploadWorkPriority = .submitted, owner: StoryUploadJobOwnership? = nil) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if active < limit { active += 1; continuation.resume() }
                else { waiters.append(Waiter(id: id, priority: priority, owner: owner, continuation: continuation)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
        if Task.isCancelled { release(); throw CancellationError() }
    }

    func release() {
        guard !waiters.isEmpty else { active = max(active - 1, 0); submittedGrants = 0; return }
        let submitted = waiters.firstIndex { $0.effectivePriority == .submitted }
        let speculative = waiters.firstIndex { $0.effectivePriority == .speculative }
        let index = submittedGrants >= 3 ? (speculative ?? submitted ?? 0) : (submitted ?? speculative ?? 0)
        let waiter = waiters.remove(at: index)
        submittedGrants = waiter.effectivePriority == .submitted ? submittedGrants + 1 : 0
        waiter.continuation.resume()
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
