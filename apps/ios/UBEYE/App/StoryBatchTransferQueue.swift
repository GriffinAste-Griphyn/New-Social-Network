import Foundation

@MainActor
struct StoryUploadTransferStages {
    let beforeTransfer: () async throws -> Void
    let didTransfer: () -> Void
}

/// Source-byte capacity and ordered publication are separate dependencies. A
/// video remains exclusive during its transfer, while its finalization may overlap
/// the next item's preparation/transfer. Failures always release both dependencies.
@MainActor
final class StoryBatchTransferQueue {
    private var completionTail: StoryBatchTransferGate?
    private var videoBarrier: StoryBatchTransferGate?
    private let maxConcurrentPhotos: Int
    private var photoSlots: [StoryBatchTransferGate] = []
    private var preparationFinished = false
    private var deferredRegistrations: [() -> Void] = []

    init(maxConcurrentPhotos: Int = 1) {
        self.maxConcurrentPhotos = min(max(maxConcurrentPhotos, 1), 2)
    }

    func registerAfterPreparation(_ action: @escaping () -> Void) {
        if preparationFinished { action() }
        else { deferredRegistrations.append(action) }
    }

    func finishPreparation() {
        preparationFinished = true
        let registrations = deferredRegistrations
        deferredRegistrations.removeAll()
        registrations.forEach { $0() }
    }

    func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        enqueue(assetKind: .video) { _ in await operation() }
    }

    func enqueue(assetKind: SocialAssetKind,
                 operation: @escaping @MainActor (@escaping () async throws -> Void) async -> Void) {
        enqueueStages(assetKind: assetKind) { stages, completion in
            do { try await stages.beforeTransfer() } catch { return }
            await operation { stages.didTransfer(); try await completion() }
        }
    }

    func enqueueStages(assetKind: SocialAssetKind,
                       operation: @escaping @MainActor (StoryUploadTransferStages, @escaping () async throws -> Void) async -> Void) {
        let predecessor = completionTail
        let completed = StoryBatchTransferGate()
        completionTail = completed
        let transferred = StoryBatchTransferGate()
        let dependencies: [StoryBatchTransferGate]
        if assetKind == .image {
            let previousSlot = photoSlots.count >= maxConcurrentPhotos ? photoSlots.removeFirst() : nil
            dependencies = [videoBarrier, previousSlot].compactMap { $0 }
            photoSlots.append(transferred)
        } else {
            dependencies = photoSlots + [videoBarrier].compactMap { $0 }
            photoSlots.removeAll()
            videoBarrier = transferred
        }
        Task { @MainActor in
            let stages = StoryUploadTransferStages(beforeTransfer: {
                for dependency in dependencies { try await dependency.waitCancellable() }
                try Task.checkCancellation()
            }, didTransfer: { transferred.finish(after: dependencies) })
            await operation(stages) {
                try await predecessor?.waitCancellable()
                try Task.checkCancellation()
            }
            // Also release when preparation or transfer fails before the commit gate.
            transferred.finish(after: dependencies)
            completed.finish(after: [predecessor].compactMap { $0 })
        }
    }

    func finish() async { await completionTail?.wait() }
}

@MainActor
private final class StoryBatchTransferGate {
    private var finished = false
    private var finishing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cancellableWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    func wait() async {
        guard !finished else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func waitCancellable() async throws {
        try Task.checkCancellation()
        guard !finished else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if finished { continuation.resume() }
                else { cancellableWaiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor in self.cancellableWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
        try Task.checkCancellation()
    }
    func finish(after dependencies: [StoryBatchTransferGate] = []) {
        guard !finished, !finishing else { return }
        if dependencies.contains(where: { !$0.finished }) {
            finishing = true
            Task { @MainActor in
                for dependency in dependencies { await dependency.wait() }
                self.resolve()
            }
        } else { resolve() }
    }
    private func resolve() {
        finished = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
        let cancellable = cancellableWaiters.values
        cancellableWaiters.removeAll()
        cancellable.forEach { $0.resume() }
    }
}
