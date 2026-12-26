import Combine
import Foundation
import XCTest
@testable import UBEYE

@MainActor
final class StoryDeletionTests: XCTestCase {
    private func setup(interval: TimeInterval = 60, request: @escaping (String) async throws -> Void = { _ in }) -> (APIClient, StoryDeletionStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: "story-deletion-tests-\(UUID())")!
        let api = APIClient()
        api.accountIdentifier = "deletion-test"
        api.authToken = UUID().uuidString
        let store = StoryDeletionStore(api: api, defaults: defaults, undoInterval: interval, deleteRequest: request)
        api.storyDeletions = store
        store.activate()
        return (api, store, defaults)
    }

    private func stack() throws -> StoryStack {
        try JSONDecoder().decode(StoryStack.self, from: Data("""
        {"id":"my-story","creatorId":"owner","creator":"Owner","handle":"owner","items":[
        {"id":"a","assetKind":"image","mediaUrl":"https://example.com/a.jpg","title":"A","postedAt":"now"},
        {"id":"b","assetKind":"image","mediaUrl":"https://example.com/b.jpg","title":"B","postedAt":"now"},
        {"id":"c","assetKind":"image","mediaUrl":"https://example.com/c.jpg","title":"C","postedAt":"now"}]}
        """.utf8))
    }

    private func feed() throws -> MobileFeedResponse {
        try JSONDecoder().decode(MobileFeedResponse.self, from: Data("""
        {"ok":true,"session":{"id":"owner","displayName":"Owner","handle":"owner","email":"owner@example.com"},
        "followingProfiles":[],"followingStories":[],"discoverTiles":[],"suggestedAccounts":[],
        "myStory":{"owner":{"id":"owner","name":"Owner","handle":"owner"},"hasActiveStory":true,"liveCount":2,
        "latestThumbnailUrl":"https://example.com/b.jpg","latestAssetKind":"image","items":[
        {"id":"a","creator":"Owner","handle":"owner","assetKind":"image","mediaUrl":"https://example.com/a.jpg","title":"A"},
        {"id":"b","creator":"Owner","handle":"owner","assetKind":"image","mediaUrl":"https://example.com/b.jpg","title":"B"}]}}
        """.utf8))
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for deletion state")
    }

    func testRemovalIsSynchronousAndMultipleDeletesRemainIndependent() throws {
        let (api, deletions, _) = setup()
        defer { api.authToken = nil }
        let store = StoryStackStore()
        store.observeDeletions(deletions)
        store.stack = try stack()
        XCTAssertTrue(deletions.begin("b"))
        XCTAssertEqual(store.stack?.items.map(\.id), ["a", "c"])
        XCTAssertTrue(deletions.begin("c"))
        XCTAssertEqual(store.stack?.items.map(\.id), ["a"])
        XCTAssertTrue(deletions.undo("b"))
        XCTAssertEqual(store.stack?.items.map(\.id), ["a", "b"])
        XCTAssertTrue(deletions.hiddenIDs.contains("c"))
        XCTAssertFalse(deletions.begin("c"))
    }

    func testLateRefreshCannotResurrectDeletedItemsAndUndoPreservesNewItems() throws {
        let (api, deletions, _) = setup()
        defer { api.authToken = nil }
        let store = StoryStackStore()
        store.observeDeletions(deletions)
        let full = try stack()
        store.stack = StoryStack(id: full.id, creatorId: full.creatorId, creator: full.creator,
                                handle: full.handle, avatarUrl: nil, items: Array(full.items.prefix(2)))
        deletions.begin("b")
        store.stack = full // A refresh also brought in a newly uploaded story.
        XCTAssertEqual(store.stack?.items.map(\.id), ["a", "c"])
        deletions.undo("b")
        XCTAssertEqual(store.stack?.items.map(\.id), ["a", "b", "c"])
    }

    func testFeedThumbnailCountAndLastStoryUpdateImmediatelyAndUndoRestoresOnlyOne() throws {
        let (api, deletions, _) = setup()
        defer { api.authToken = nil }
        let store = FeedStore()
        store.observeDeletions(deletions)
        let original = try feed()
        store.feed = original
        deletions.begin("b")
        XCTAssertEqual(store.feed?.myStory.liveCount, 1)
        XCTAssertEqual(store.feed?.myStory.cardThumbnailUrl?.lastPathComponent, "a.jpg")
        store.feed = original // A late disk/network/deferred feed must remain filtered.
        XCTAssertEqual(store.feed?.myStory.items.map(\.id), ["a"])
        deletions.begin("a")
        XCTAssertEqual(store.feed?.myStory.hasActiveStory, false)
        XCTAssertNil(store.feed?.myStory.cardThumbnailUrl)
        deletions.undo("b")
        XCTAssertEqual(store.feed?.myStory.items.map(\.id), ["b"])
        XCTAssertEqual(store.feed?.myStory.liveCount, 1)
    }

    func testUndoBeforeDeadlinePreventsNetworkRequest() async {
        var requests = 0
        let (api, deletions, _) = setup(interval: 0.05) { _ in requests += 1 }
        defer { api.authToken = nil }
        deletions.begin("a")
        XCTAssertTrue(deletions.undo("a"))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(deletions.hiddenIDs.isEmpty)
    }

    func testUndoCannotRaceInFlightDeleteAndSuccessKeepsTombstone() async {
        var completion: CheckedContinuation<Void, Never>?
        let (api, deletions, _) = setup(interval: 0) { _ in
            await withCheckedContinuation { completion = $0 }
        }
        defer { api.authToken = nil }
        deletions.begin("a")
        await eventually { completion != nil }
        XCTAssertNil(deletions.undoableEntry)
        XCTAssertFalse(deletions.undo("a"))
        XCTAssertEqual(deletions.entries.first?.phase, .sending)
        completion?.resume()
        await eventually { deletions.entries.first?.phase == .committed }
        XCTAssertTrue(deletions.hiddenIDs.contains("a"))
    }

    func testFailureRestoresOnlyFailedItemAndRetryWorks() async throws {
        var attempts: [String] = []
        let (api, deletions, _) = setup(interval: 0) { id in
            attempts.append(id)
            if id == "a", attempts.filter({ $0 == "a" }).count == 1 { throw URLError(.notConnectedToInternet) }
        }
        defer { api.authToken = nil }
        let store = StoryStackStore()
        store.observeDeletions(deletions)
        store.stack = try stack()
        deletions.begin("a")
        deletions.begin("b")
        await eventually { deletions.failedEntry != nil && deletions.entries.contains { $0.id == "b" && $0.phase == .committed } }
        XCTAssertEqual(store.stack?.items.map(\.id), ["a", "c"])
        deletions.retry("a")
        XCTAssertEqual(store.stack?.items.map(\.id), ["c"])
        await eventually { deletions.entries.allSatisfy { $0.phase == .committed } }
    }

    func testPendingIntentSurvivesStoreRecreationAndRemainsAccountScoped() async {
        let (api, deletions, defaults) = setup()
        let token = api.authToken
        deletions.begin("a")
        api.authToken = nil
        XCTAssertTrue(deletions.hiddenIDs.isEmpty)
        api.accountIdentifier = "other-account"
        api.authToken = "other-token"
        XCTAssertTrue(deletions.hiddenIDs.isEmpty)
        api.authToken = nil
        api.accountIdentifier = "deletion-test"
        let restored = StoryDeletionStore(api: api, defaults: defaults, deleteRequest: { _ in XCTFail("Should remain undoable") })
        api.storyDeletions = restored
        api.authToken = token
        defer { api.authToken = nil }
        XCTAssertTrue(restored.hiddenIDs.contains("a"))
        XCTAssertEqual(restored.undoableEntry?.id, "a")
        XCTAssertTrue(restored.undo("a"))
    }

    func testResumedInFlightIntentCannotBeUndoneAndRetriesIdempotently() async {
        var firstCompletion: CheckedContinuation<Void, Never>?
        let (api, original, defaults) = setup(interval: 0) { _ in
            await withCheckedContinuation { firstCompletion = $0 }
        }
        let token = api.authToken
        original.begin("a")
        await eventually { firstCompletion != nil }
        api.authToken = nil
        var retries = 0
        let restored = StoryDeletionStore(api: api, defaults: defaults, deleteRequest: { _ in retries += 1 })
        api.storyDeletions = restored
        api.authToken = token
        defer { api.authToken = nil }
        XCTAssertFalse(restored.undo("a"))
        await eventually { restored.entries.first?.phase == .committed }
        XCTAssertEqual(retries, 1)
        firstCompletion?.resume()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(original.entries.isEmpty)
        XCTAssertTrue(restored.hiddenIDs.contains("a"))
    }

    func testSessionChangeDuringRequestCannotApplyCompletionToNewAccount() async {
        var completion: CheckedContinuation<Void, Never>?
        let (api, deletions, _) = setup(interval: 0) { _ in
            await withCheckedContinuation { completion = $0 }
        }
        deletions.begin("a")
        await eventually { completion != nil }
        api.accountIdentifier = "new-account"
        api.authToken = "new-token"
        completion?.resume()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(deletions.entries.isEmpty)
        XCTAssertTrue(deletions.hiddenIDs.isEmpty)
        api.authToken = nil
    }

    func testObserversAreNotifiedForImmediateRemovalAndUndo() {
        let (api, deletions, _) = setup()
        defer { api.authToken = nil }
        let store = FeedStore()
        store.observeDeletions(deletions)
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        deletions.begin("a")
        deletions.undo("a")
        XCTAssertGreaterThanOrEqual(changes, 2)
        withExtendedLifetime(observation) {}
    }
}
