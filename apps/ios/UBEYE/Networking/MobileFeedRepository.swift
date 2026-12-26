import Foundation

/// Shares only server feed snapshots. Each tab retains its own pagination and
/// presentation state, while session changes and mutations fence stale requests.
@MainActor
final class MobileFeedRepository {
    struct Snapshot {
        let response: MobileFeedResponse
        let receivedAt: Date
        let limit: Int

        func isFresh(at now: Date = Date()) -> Bool {
            now.timeIntervalSince(receivedAt) < 45
        }
    }

    private struct Fetch {
        let id: UUID
        let task: Task<MobileFeedResponse, Error>
    }

    private(set) var revision = UUID()
    private(set) var snapshot: Snapshot?
    private var fetches: [Int: Fetch] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func invalidate() {
        revision = UUID()
        snapshot = nil
        fetches.values.forEach { $0.task.cancel() }
        fetches.removeAll()
    }

    func load(
        limit: Int,
        forceRefresh: Bool,
        operation: @escaping @MainActor () async throws -> MobileFeedResponse
    ) async throws -> MobileFeedResponse {
        try Task.checkCancellation()
        if !forceRefresh, let snapshot, snapshot.limit == limit, snapshot.isFresh(at: now()) {
            return snapshot.response
        }
        let fetch: Fetch
        if let existing = fetches[limit] {
            fetch = existing
        } else {
            let id = UUID(), revision = revision
            let task = Task { @MainActor [weak self] in
                guard let self else { throw CancellationError() }
                defer {
                    if fetches[limit]?.id == id { fetches[limit] = nil }
                }
                let response = try await operation()
                try Task.checkCancellation()
                guard self.revision == revision else { throw CancellationError() }
                snapshot = Snapshot(response: response, receivedAt: now(), limit: limit)
                return response
            }
            fetch = Fetch(id: id, task: task)
            fetches[limit] = fetch
        }
        let response = try await fetch.task.value
        // A disappearing tab must not cancel another tab's shared request, or
        // apply its result after the tab's own task has been cancelled.
        try Task.checkCancellation()
        return response
    }
}
