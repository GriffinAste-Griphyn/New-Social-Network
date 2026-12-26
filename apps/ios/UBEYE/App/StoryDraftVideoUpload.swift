import Combine
import Foundation

enum StoryUploadWorkPriority: Equatable {
    case speculative, submitted
}

/// One live owner from private preparation through durable submission. Receipt
/// handles may move between views/stores; cancellation and transport policy do not.
/// Submitted jobs are recovered from the existing manifest after process exit.
@MainActor
final class StoryUploadJobOwnership {
    let jobID: String
    private(set) var isSubmitted = false
    private(set) var isCancelled = false
    var onProgress: ((Double) -> Void)?
    var priority: StoryUploadWorkPriority { isSubmitted ? .submitted : .speculative }

    private var cancelOperation: (() -> Void)?
    private var cancelTransfer: (() -> Void)?
    private var transferIsRestricted = false
    private var policyRestartRequested = false
    private var operationFinished = false
    private var limitedPath: Bool
    private var observers: [AnyCancellable] = []

    init(clientUploadId: String = UUID().uuidString.lowercased(), api: APIClient? = nil,
         observeNetwork: Bool = true, limitedPath: Bool = false) {
        jobID = "pending-story-\(clientUploadId)"
        self.limitedPath = limitedPath
        if observeNetwork {
            let network = NetworkQualityMonitor.shared
            self.limitedPath = network.isLimitedPath
            Publishers.CombineLatest3(network.$isCellular, network.$isExpensive, network.$isConstrained)
                .sink { [weak self] cellular, expensive, constrained in
                    MainActor.assumeIsolated { self?.networkChanged(limited: cellular || expensive || constrained) }
                }.store(in: &observers)
        }
        if let api {
            let account = api.authToken
            let origin = api.baseURLString
            NotificationCenter.default.publisher(for: APIClient.mediaUploadSessionDidChange, object: api)
                .sink { [weak self, weak api] _ in
                    MainActor.assumeIsolated {
                        guard let api, api.authToken == account, api.baseURLString == origin else {
                            self?.cancel(); return
                        }
                    }
                }.store(in: &observers)
        }
    }

    func own<Value>(_ task: Task<Value, Error>) {
        guard !operationFinished else { return }
        cancelOperation = { task.cancel() }
        if isCancelled { task.cancel() }
    }

    /// Call only after the submitted source and manifest have been committed.
    func promote() {
        guard !isCancelled else { return }
        isSubmitted = true
        restartRestrictedTransferIfNeeded()
    }

    func networkChanged(limited: Bool) {
        limitedPath = limited
        restartRestrictedTransferIfNeeded()
    }

    private func restartRestrictedTransferIfNeeded() {
        guard isSubmitted, limitedPath, transferIsRestricted, !isCancelled,
              !policyRestartRequested, let cancelTransfer else { return }
        policyRestartRequested = true
        cancelTransfer()
    }

    func cancel() {
        isCancelled = true
        onProgress = nil
        cancelTransfer?()
        cancelOperation?()
        observers.removeAll()
    }

    func finish() {
        operationFinished = true
        cancelOperation = nil
        cancelTransfer = nil
        observers.removeAll()
    }

    /// A policy promotion cancels only the current transport child, then waits for
    /// its settlement before re-entering the provider API with the same lease.
    /// TUS consumes its fresh hint on the first call and reconciles HEAD on replay.
    /// Cancellation of the job or caller is terminal and can never trigger replay.
    func transfer<Value>(operation: @escaping @MainActor (Bool) async throws -> Value) async throws -> Value {
        while true {
            try Task.checkCancellation()
            guard !isCancelled else { throw CancellationError() }
            let restricted = !isSubmitted
            transferIsRestricted = restricted
            policyRestartRequested = false
            let child = Task { @MainActor in try await operation(restricted) }
            cancelTransfer = { child.cancel() }
            restartRestrictedTransferIfNeeded()
            do {
                let value = try await withTaskCancellationHandler { try await child.value }
                    onCancel: { child.cancel() }
                cancelTransfer = nil
                transferIsRestricted = false
                try Task.checkCancellation()
                guard !isCancelled else { throw CancellationError() }
                return value
            } catch {
                let resumeSubmitted = policyRestartRequested && restricted && isSubmitted
                cancelTransfer = nil
                transferIsRestricted = false
                try Task.checkCancellation()
                guard !isCancelled else { throw CancellationError() }
                let interrupted = error is CancellationError || (error as? URLError)?.code == .cancelled ||
                    MediaUploadRetryPolicy.isRetryable(error)
                guard resumeSubmitted, interrupted else { throw error }
                MediaPerformance.mark("video_upload_phase attempt=\(jobID) phase=promote_network_policy")
            }
        }
    }
}

typealias StoryDraftVideoOwnership = StoryUploadJobOwnership

struct StoryVideoSourceTransferFailure: Error {
    let underlying: Error
}

/// Private bytes only. Story registration and moderation still happen after Post.
struct StoryDraftVideoUpload {
    let clientUploadId: String
    let video: PreparedStoryVideo
    let upload: VideoUploadResponse
    let blobUploadId: String?
    let checksum: String
    let fingerprint: StoryUploadFileFingerprint
    let originalFingerprint: StoryUploadFileFingerprint
}

@MainActor
struct StoryDraftVideoTransfer {
    let clientUploadId: String
    let account: String
    let origin: String
    let video: PreparedStoryVideo
    let fingerprint: StoryUploadFileFingerprint
    let originalFingerprint: StoryUploadFileFingerprint
    let ownership: StoryDraftVideoOwnership
    let task: Task<StoryDraftVideoUpload, Error>
}
