import Foundation
import XCTest
@testable import UBEYE

@MainActor
final class MobileFeedRepositoryTests: XCTestCase {
    func testConcurrentTabsJoinOneRequestAndReuseFreshSnapshot() async throws {
        let repository = MobileFeedRepository(), gate = FeedRepositoryGate()
        let feed = try fixture("shared")
        var requests = 0
        let operation = { @MainActor in requests += 1; await gate.wait(); return feed }
        let home = Task { try await repository.load(limit: 20, forceRefresh: false, operation: operation) }
        let following = Task { try await repository.load(limit: 20, forceRefresh: false, operation: operation) }
        await waitFor { gate.waiting }
        XCTAssertEqual(requests, 1)
        gate.release()
        let (homeFeed, followingFeed) = try await (home.value, following.value)
        XCTAssertEqual(homeFeed.session.displayName, followingFeed.session.displayName)
        _ = try await repository.load(limit: 20, forceRefresh: false, operation: operation)
        XCTAssertEqual(requests, 1)
    }

    func testForcedAndExpiredRefreshStillCoalesce() async throws {
        var now = Date()
        let repository = MobileFeedRepository(now: { now })
        let feed = try fixture("fresh")
        var requests = 0
        let operation = { @MainActor in requests += 1; return feed }
        _ = try await repository.load(limit: 20, forceRefresh: false, operation: operation)
        _ = try await repository.load(limit: 20, forceRefresh: true, operation: operation)
        XCTAssertEqual(requests, 2)
        now.addTimeInterval(46)
        let gate = FeedRepositoryGate()
        let refresh = { @MainActor in requests += 1; await gate.wait(); return feed }
        var firstStarted = false, secondStarted = false
        let first = Task { firstStarted = true; return try await repository.load(limit: 20, forceRefresh: false, operation: refresh) }
        let second = Task { secondStarted = true; return try await repository.load(limit: 20, forceRefresh: true, operation: refresh) }
        await waitFor { gate.waiting && firstStarted && secondStarted }
        XCTAssertEqual(requests, 3)
        gate.release()
        _ = try await (first.value, second.value)
    }

    func testDifferentLimitsNeverShareWrongPageShape() async throws {
        let repository = MobileFeedRepository()
        var requests = 0
        let feed = try fixture("shape")
        let operation = { @MainActor in requests += 1; return feed }
        _ = try await repository.load(limit: 20, forceRefresh: false, operation: operation)
        _ = try await repository.load(limit: 50, forceRefresh: false, operation: operation)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(repository.snapshot?.limit, 50)
    }

    func testInvalidationFencesLateResponseAndDoesNotEraseNewFetch() async throws {
        let repository = MobileFeedRepository(), oldGate = FeedRepositoryGate(), newGate = FeedRepositoryGate()
        let old = try fixture("old"), current = try fixture("current")
        let first = Task { try await repository.load(limit: 20, forceRefresh: false) { await oldGate.wait(); return old } }
        await waitFor { oldGate.waiting }
        repository.invalidate()
        let second = Task { try await repository.load(limit: 20, forceRefresh: false) { await newGate.wait(); return current } }
        await waitFor { newGate.waiting }
        oldGate.release()
        do { _ = try await first.value; XCTFail("Invalidated response must be discarded") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(repository.snapshot)
        newGate.release()
        let currentResponse = try await second.value
        XCTAssertEqual(currentResponse.session.displayName, "current")
        XCTAssertEqual(repository.snapshot?.response.session.displayName, "current")
    }

    func testCancellingOneTabDoesNotCancelSharedRequest() async throws {
        let repository = MobileFeedRepository(), gate = FeedRepositoryGate()
        let feed = try fixture("shared")
        var requests = 0
        let operation = { @MainActor in requests += 1; await gate.wait(); return feed }
        let first = Task { try await repository.load(limit: 20, forceRefresh: false, operation: operation) }
        let second = Task { try await repository.load(limit: 20, forceRefresh: false, operation: operation) }
        await waitFor { gate.waiting }
        first.cancel()
        gate.release()
        do { _ = try await first.value; XCTFail("Cancelled tab must discard its result") }
        catch { XCTAssertTrue(error is CancellationError) }
        let result = try await second.value
        XCTAssertEqual(result.session.displayName, "shared")
        XCTAssertEqual(requests, 1)
        XCTAssertNotNil(repository.snapshot)
    }

    func testFailedRefreshRetainsPreviousSnapshotAndCanRetry() async throws {
        let repository = MobileFeedRepository()
        let feed = try fixture("previous")
        _ = try await repository.load(limit: 20, forceRefresh: false) { feed }
        do {
            _ = try await repository.load(limit: 20, forceRefresh: true) { throw URLError(.notConnectedToInternet) }
            XCTFail("Expected offline error")
        } catch {}
        XCTAssertEqual(repository.snapshot?.response.session.displayName, "previous")
        let next = try fixture("next")
        let response = try await repository.load(limit: 20, forceRefresh: true) { next }
        XCTAssertEqual(response.session.displayName, "next")
    }

    func testCompactOwnStoryDeletionPreservesTotalAndLegacyDecoding() throws {
        let legacy = try fixture("legacy")
        XCTAssertNil(legacy.myStory.hasMoreItems)
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        object["myStory"] = ["owner": ["id": "owner", "name": "Owner", "handle": "owner"],
            "hasActiveStory": true, "liveCount": 40, "hasMoreItems": true,
            "latestUploadedAt": "2026-09-30T00:00:00.000Z",
            "items": [["id": "latest", "creator": "Owner", "handle": "owner", "assetKind": "image",
                       "mediaUrl": "https://media.invalid/latest.jpg", "title": "Story"]]]
        let compact = try JSONDecoder().decode(MobileFeedResponse.self, from: JSONSerialization.data(withJSONObject: object))
        let summary = compact.myStory.removingStories(ids: ["latest"])
        XCTAssertEqual(summary.liveCount, 39)
        XCTAssertTrue(summary.hasActiveStory)
        XCTAssertTrue(summary.hasMoreItems == true)
        XCTAssertTrue(summary.items.isEmpty)
        XCTAssertNil(summary.cardThumbnailUrl)
        let roundTrip = try JSONDecoder().decode(MobileFeedResponse.self, from: JSONEncoder().encode(compact))
        XCTAssertEqual(roundTrip.myStory.hasMoreItems, true)
        XCTAssertEqual(roundTrip.myStory.latestUploadedAt, "2026-09-30T00:00:00.000Z")
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    private func fixture(_ name: String) throws -> MobileFeedResponse {
        let object: [String: Any] = ["ok": true, "session": ["displayName": name, "handle": "test"],
            "followingProfiles": [], "followingStories": [], "followingTimelineStories": [],
            "discoverTiles": [], "suggestedAccounts": [],
            "myStory": ["owner": ["id": "owner", "name": "Owner", "handle": "owner"],
                        "hasActiveStory": false, "liveCount": 0, "items": []]]
        return try JSONDecoder().decode(MobileFeedResponse.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

@MainActor private final class FeedRepositoryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var waiting = false
    private var released = false
    func wait() async {
        waiting = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
