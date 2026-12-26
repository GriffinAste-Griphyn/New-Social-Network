import AVFoundation
import Foundation
import XCTest
@testable import UBEYE

@MainActor
final class AdjacentCreatorPreparationTests: XCTestCase {
    func testTouchAndUnhealthyViewerDoNotFetchNeighborsThenHealthyViewerWarmsTwo() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        fixture.open(adjacent: ["next", "later", "excess"])
        await drain()
        XCTAssertEqual(requests.count, 0, "The touch lane is reserved for the selected creator")
        fixture.appear()
        await drain()
        XCTAssertEqual(requests.count, 0, "An unhealthy visible player must keep neighbor metadata suspended")

        fixture.budget.limit = 2
        fixture.prepare()
        try await waitUntil { requests.contains("next") }
        requests.finish("next", body: Self.stackData("next"))
        try await waitUntil { requests.contains("later") }
        requests.finish("later", body: Self.stackData("later"))
        try await waitUntil { fixture.recorder.built.contains("next.m3u8") && fixture.recorder.built.contains("later.m3u8") }
        XCTAssertEqual(requests.ids, ["next", "later"])
        XCTAssertFalse(fixture.recorder.built.contains("excess.m3u8"))
    }

    func testCompletedNextCreatorPlayerSurvivesDismissalAndIsReusedOnNextPress() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        AdjacentURLProtocol.handler = { request, loader in loader.finish(body: Self.stackData(request.url!.lastPathComponent)) }
        fixture.open(adjacent: ["next"])
        fixture.appear()
        fixture.budget.limit = 2
        fixture.prepare()
        try await waitUntil { fixture.recorder.built.contains("next.m3u8") }
        let next = try XCTUnwrap(fixture.api.memoryCachedStoryStack(storyId: "next")?.story.items.first?.playbackSource)
        try await waitUntil { fixture.pool.hasPreparation(for: next.identity) }
        fixture.engine.storyViewerDidDisappear()
        fixture.engine.warmStoryOpen(storyId: "next", adjacentIds: [], api: fixture.api)
        let prepared = await fixture.pool.takePreparedPlayer(for: next)
        XCTAssertNotNil(prepared)
        XCTAssertEqual(fixture.recorder.built.filter { $0 == "next.m3u8" }.count, 1,
            "Returning to the feed and pressing the warmed creator must adopt the completed player")
    }

    func testDismissalRejectsLateNeighborMetadata() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        fixture.open(adjacent: ["next"])
        fixture.budget.limit = 2
        fixture.appear()
        try await waitUntil { requests.contains("next") }
        fixture.engine.storyViewerDidDisappear()
        requests.finish("next", body: Self.stackData("next"))
        await drain()
        XCTAssertFalse(fixture.recorder.built.contains("next.m3u8"))
    }

    func testAccountAndOriginChangesRejectLateNeighborCompletion() async throws {
        for changesOrigin in [false, true] {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let requests = AdjacentRequestGate()
            AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
            fixture.open(adjacent: ["next"])
            fixture.budget.limit = 2
            fixture.appear()
            try await waitUntil { requests.contains("next") }
            if changesOrigin { fixture.api.baseURLString = "https://other-adjacent-test.invalid" }
            else { fixture.api.authToken = "new-account-\(UUID())" }
            requests.finish("next", body: Self.stackData("next"))
            fixture.prepare()
            await drain()
            XCTAssertFalse(fixture.recorder.built.contains("next.m3u8"))
        }
    }

    func testCancelledPressAndDifferentViewerCannotInheritAdjacentIntent() async throws {
        for cancelsPress in [false, true] {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            let requests = AdjacentRequestGate()
            AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
            fixture.open(adjacent: ["next"])
            if cancelsPress { fixture.engine.cancelTouchedStoryPreparation() }
            fixture.budget.limit = 2
            fixture.engine.storyViewerDidAppear(storyId: cancelsPress ? "selected" : "unrelated")
            fixture.prepare()
            await drain()
            XCTAssertEqual(requests.count, 0)
            XCTAssertFalse(fixture.recorder.built.contains("next.m3u8"))
        }
    }

    func testCachedMemoryAndOpeningDescriptorWarmWithoutNeighborRequests() async throws {
        for usesDescriptor in [false, true] {
            let fixture = try await makeFixture()
            defer { fixture.close() }
            if usesDescriptor {
                let body = try descriptorFeedData("next")
                AdjacentURLProtocol.handler = { _, loader in loader.finish(body: body) }
                _ = try await fixture.api.mobileFeed()
                XCTAssertNotNil(fixture.api.initialPlaybackDescriptor(storyId: "next"))
                XCTAssertNil(fixture.api.memoryCachedStoryStack(storyId: "next"))
            } else {
                AdjacentURLProtocol.handler = { request, loader in loader.finish(body: Self.stackData(request.url!.lastPathComponent)) }
                _ = try await fixture.api.storyStack(storyId: "next")
            }
            let requests = AdjacentRequestGate()
            AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
            fixture.open(adjacent: ["next"])
            fixture.budget.limit = 2
            fixture.appear()
            try await waitUntil { fixture.recorder.built.contains("next.m3u8") }
            XCTAssertEqual(requests.count, 0, "Authorized opening metadata already contains the first playable source")
        }
    }

    func testSameAccountInvalidationRemovesPreparedNeighborWhileReplacementIsPending() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let descriptorBody = try descriptorFeedData("next")
        AdjacentURLProtocol.handler = { _, loader in loader.finish(body: descriptorBody) }
        _ = try await fixture.api.mobileFeed()
        let oldSource = try XCTUnwrap(fixture.api.initialPlaybackDescriptor(storyId: "next")?.story.items.first?.playbackSource)
        fixture.open(adjacent: ["next"])
        fixture.budget.limit = 2
        fixture.appear()
        try await waitUntil { fixture.recorder.built.contains("next.m3u8") && fixture.pool.hasPreparation(for: oldSource.identity) }
        let oldPlayer = try XCTUnwrap(zip(fixture.recorder.built, fixture.recorder.players).first { $0.0 == "next.m3u8" }?.1)

        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        let account = fixture.api.feedSessionIdentity
        fixture.api.invalidateStoryStacks(ids: ["next"])
        fixture.budget.limit = 0
        fixture.prepare()
        XCTAssertEqual(fixture.api.feedSessionIdentity, account)
        XCTAssertFalse(fixture.pool.hasPreparation(for: oldSource.identity),
            "Invalidation must discard the copied neighbor even while new metadata work is suspended")

        fixture.budget.limit = 2
        fixture.prepare()
        try await waitUntil { requests.contains("next") }
        XCTAssertFalse(fixture.pool.hasPreparation(for: oldSource.identity),
            "An old source must not return while replacement metadata is still pending")
        requests.finish("next", body: Self.stackData("next", mediaID: "replacement"))
        try await waitUntil { fixture.recorder.built.contains("replacement.m3u8") }
        let replacementSource = try XCTUnwrap(fixture.api.memoryCachedStoryStack(storyId: "next")?.story.items.first?.playbackSource)
        let replacement = await fixture.pool.takePreparedPlayer(for: replacementSource)
        XCTAssertNil(oldPlayer.currentItem, "Invalidation must release the old player even when the story identity is unchanged")
        XCTAssertEqual(replacement?.playbackURL.lastPathComponent, "replacement.m3u8")
        XCTAssertFalse(replacement?.player === oldPlayer)
        XCTAssertEqual(fixture.recorder.built.filter { $0 == "next.m3u8" }.count, 1)
    }

    func testDeletionTombstoneRejectsLateNeighborMetadataInSameAccount() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let defaults = UserDefaults(suiteName: "adjacent-deletion-\(UUID())")!
        let deletions = StoryDeletionStore(api: fixture.api, defaults: defaults, undoInterval: 60, deleteRequest: { _ in })
        fixture.api.storyDeletions = deletions
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        fixture.open(adjacent: ["next"])
        fixture.budget.limit = 2
        fixture.appear()
        try await waitUntil { requests.contains("next") }
        XCTAssertTrue(deletions.begin("next-first"))
        defer { _ = deletions.undo("next-first") }
        requests.finish("next", body: Self.stackData("next"))
        try await waitUntil { fixture.api.memoryCachedStoryStack(storyId: "next") != nil }
        fixture.prepare()
        await drain()
        XCTAssertFalse(fixture.recorder.built.contains("next.m3u8"),
            "A locally deleted item must not warm when an earlier metadata request finishes")
    }

    func testNewerStackReturnedForOlderRequestReusesPlayerAndHonorsDeletion() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let defaults = UserDefaults(suiteName: "adjacent-alias-deletion-\(UUID())")!
        let deletions = StoryDeletionStore(api: fixture.api, defaults: defaults, undoInterval: 60, deleteRequest: { _ in })
        fixture.api.storyDeletions = deletions
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in
            requests.add(request.url!.lastPathComponent, loader)
            loader.finish(body: Self.stackData("newest"))
        }
        fixture.open(adjacent: ["next"])
        fixture.budget.limit = 2
        fixture.appear()
        try await waitUntil { fixture.recorder.built.contains("newest.m3u8") }
        let source = try XCTUnwrap(fixture.api.memoryCachedStoryStack(storyId: "next")?.story.items.first?.playbackSource)
        try await waitUntil { fixture.pool.hasPreparation(for: source.identity) }
        XCTAssertEqual(fixture.api.memoryCachedStoryStack(storyId: "next")?.story.id, "newest")
        for _ in 0..<5 { fixture.prepare(); await drain() }
        XCTAssertEqual(requests.ids, ["next"])
        XCTAssertEqual(fixture.recorder.built.filter { $0 == "newest.m3u8" }.count, 1)

        XCTAssertTrue(deletions.begin("newest-first"))
        defer { _ = deletions.undo("newest-first") }
        fixture.prepare()
        XCTAssertFalse(fixture.pool.hasPreparation(for: source.identity),
            "A request/response ID difference must not preserve a copied deleted neighbor")
        for _ in 0..<5 { fixture.prepare(); await drain() }
        XCTAssertEqual(requests.ids, ["next"])
        XCTAssertEqual(fixture.recorder.built.filter { $0 == "newest.m3u8" }.count, 1)
    }

    func testSelectiveInvalidationRejectsLateOrdinaryRequestWithoutAffectingOtherStack() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        let affected = Task { try await fixture.api.storyStack(storyId: "affected", refresh: true) }
        let unrelated = Task { try await fixture.api.storyStack(storyId: "unrelated", refresh: true) }
        defer { affected.cancel(); unrelated.cancel() }
        try await waitUntil { requests.contains("affected") && requests.contains("unrelated") }
        fixture.api.invalidateStoryStacks(ids: ["affected"])
        requests.finish("affected", body: Self.stackData("affected", mediaID: "stale"))
        requests.finish("unrelated", body: Self.stackData("unrelated"))
        do {
            _ = try await affected.value
            XCTFail("A same-account invalidation must fence an ordinary in-flight stack response")
        } catch { XCTAssertTrue(error is CancellationError) }
        let accepted = try await unrelated.value
        XCTAssertEqual(accepted.story.id, "unrelated")
        XCTAssertNotNil(fixture.api.memoryCachedStoryStack(storyId: "unrelated"))
        XCTAssertNil(fixture.api.memoryCachedStoryStack(storyId: "affected"))

        let fresh = Task { try await fixture.api.storyStack(storyId: "affected", refresh: true) }
        defer { fresh.cancel() }
        try await waitUntil { requests.ids.filter { $0 == "affected" }.count == 2 }
        requests.finish("affected", occurrence: 1, body: Self.stackData("affected", mediaID: "fresh"))
        let refreshed = try await fresh.value
        XCTAssertEqual(refreshed.story.items.first?.playbackSource.url.lastPathComponent, "fresh.m3u8")
        XCTAssertEqual(fixture.api.memoryCachedStoryStack(storyId: "affected")?.story.items.first?.playbackSource.url.lastPathComponent, "fresh.m3u8")
    }

    func testAllStackInvalidationRejectsEveryLateOrdinaryRequest() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        let first = Task { try await fixture.api.storyStack(storyId: "first", refresh: true) }
        let second = Task { try await fixture.api.storyStack(storyId: "second", refresh: true) }
        defer { first.cancel(); second.cancel() }
        try await waitUntil { requests.contains("first") && requests.contains("second") }
        fixture.api.invalidateStoryStacks()
        requests.finish("first", body: Self.stackData("first"))
        requests.finish("second", body: Self.stackData("second"))
        for task in [first, second] {
            do {
                _ = try await task.value
                XCTFail("Clearing all story stacks must reject every older response")
            } catch { XCTAssertTrue(error is CancellationError) }
        }
        XCTAssertNil(fixture.api.memoryCachedStoryStack(storyId: "first"))
        XCTAssertNil(fixture.api.memoryCachedStoryStack(storyId: "second"))
        XCTAssertNil(fixture.api.memoryCachedStoryStack(storyId: "selected"))
    }

    func testNewAPIClientForSameAccountPersistsFreshStackAfterInvalidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("adjacent-client-revision-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        let fixture = AdjacentFixture(responseCache: cache)
        defer { fixture.close() }
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in requests.add(request.url!.lastPathComponent, loader) }
        let old = Task { try await fixture.api.storyStack(storyId: "affected", refresh: true) }
        defer { old.cancel() }
        try await waitUntil { requests.contains("affected") }
        fixture.api.invalidateStoryStacks(ids: ["affected"])

        let replacementAPI = APIClient(session: fixture.session, responseCache: cache)
        replacementAPI.baseURLString = fixture.api.baseURLString
        replacementAPI.authToken = fixture.api.authToken
        defer { replacementAPI.authToken = nil }
        XCTAssertEqual(replacementAPI.feedSessionIdentity, fixture.api.feedSessionIdentity)
        let fresh = Task { try await replacementAPI.storyStack(storyId: "affected", refresh: true) }
        defer { fresh.cancel() }
        try await waitUntil { requests.ids.filter { $0 == "affected" }.count == 2 }
        requests.finish("affected", occurrence: 1, body: Self.stackData("affected", mediaID: "fresh"))
        _ = try await fresh.value
        requests.finish("affected", body: Self.stackData("affected", mediaID: "stale"))
        do {
            _ = try await old.value
            XCTFail("The older client must reject its response after invalidation")
        } catch { XCTAssertTrue(error is CancellationError) }

        let restoringAPI = APIClient(session: fixture.session, responseCache: cache)
        restoringAPI.baseURLString = replacementAPI.baseURLString
        restoringAPI.authToken = replacementAPI.authToken
        defer { restoringAPI.authToken = nil }
        XCTAssertNil(restoringAPI.memoryCachedStoryStack(storyId: "affected"))
        var restored: StoryStackResponse?
        for _ in 0..<600 {
            restored = await restoringAPI.cachedStoryStackForDisplay(storyId: "affected")
            if restored != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(restored?.story.items.first?.playbackSource.url.lastPathComponent, "fresh.m3u8",
            "A new client must continue the account's revision so a fresh disk write is not rejected as stale")
        XCTAssertEqual(requests.ids, ["affected", "affected"], "Restoring the accepted stack must not fetch again")
    }

    func testNewAPIClientForSameAccountPersistsFeedAbovePriorInvalidationFloor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("adjacent-feed-revision-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        let fixture = AdjacentFixture(responseCache: cache)
        defer { fixture.close() }
        for _ in 0..<5 { fixture.api.invalidateMobileFeedCache() }
        await drain()

        let body = try descriptorFeedData("fresh-feed-story")
        let requests = AdjacentRequestGate()
        AdjacentURLProtocol.handler = { request, loader in
            requests.add(request.url!.lastPathComponent, loader)
            loader.finish(body: body)
        }
        let replacementAPI = APIClient(session: fixture.session, responseCache: cache)
        replacementAPI.baseURLString = fixture.api.baseURLString
        replacementAPI.authToken = fixture.api.authToken
        defer { replacementAPI.authToken = nil }
        XCTAssertEqual(replacementAPI.feedSessionIdentity, fixture.api.feedSessionIdentity)
        let fresh = try await replacementAPI.mobileFeed()
        XCTAssertEqual(fresh.initialPlaybackDescriptors?.first?.stackId, "fresh-feed-story")

        let restoringAPI = APIClient(session: fixture.session, responseCache: cache)
        restoringAPI.baseURLString = replacementAPI.baseURLString
        restoringAPI.authToken = replacementAPI.authToken
        defer { restoringAPI.authToken = nil }
        XCTAssertNil(restoringAPI.memoryCachedMobileFeed)
        var restored: MobileFeedResponse?
        for _ in 0..<600 {
            restored = await restoringAPI.cachedMobileFeed()
            if restored != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(restored?.initialPlaybackDescriptors?.first?.stackId, "fresh-feed-story",
            "A replacement client's fresh feed must persist above an earlier client's invalidation floor")
        XCTAssertEqual(requests.ids, ["feed"], "The third client must restore from disk without another feed request")
    }

    private func makeFixture() async throws -> AdjacentFixture {
        let fixture = AdjacentFixture()
        AdjacentURLProtocol.handler = { request, loader in loader.finish(body: Self.stackData(request.url!.lastPathComponent)) }
        fixture.selected = try await fixture.api.storyStack(storyId: "selected").story
        return fixture
    }

    nonisolated private static func stackData(_ id: String, mediaID: String? = nil) -> Data {
        Data("""
        {"ok":true,"story":{"id":"\(id)","creatorId":"creator-\(id)","creator":"Creator","handle":"creator-\(id)","items":[
        {"id":"\(id)-first","assetKind":"video","mediaUrl":"https://adjacent-media.invalid/\(mediaID ?? id).m3u8","title":"","postedAt":"now","processingStatus":"ready","durationSeconds":8}]}}
        """.utf8)
    }

    private func descriptorFeedData(_ id: String) throws -> Data {
        let stack = try JSONDecoder().decode(StoryStackResponse.self, from: Self.stackData(id)).story
        let item = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stack.items[0]))
        return try JSONSerialization.data(withJSONObject: [
            "ok": true, "session": ["displayName": "Viewer", "handle": "viewer"],
            "followingProfiles": [], "followingStories": [], "followingTimelineStories": [], "discoverTiles": [], "suggestedAccounts": [],
            "myStory": ["owner": ["id": "viewer", "name": "Viewer", "handle": "viewer"], "hasActiveStory": false, "liveCount": 0, "items": []],
            "initialPlaybackDescriptors": [["viewerId": "viewer", "stackId": id,
                "owner": ["id": "creator-\(id)", "name": "Creator", "handle": "creator-\(id)"], "item": item,
                "expiresAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))]]
        ])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw AdjacentFixtureError.timedOut
    }
    private func drain() async { for _ in 0..<40 { await Task.yield() } }
}

private enum AdjacentFixtureError: Error { case timedOut }

@MainActor private final class AdjacentBudget { var limit = 0 }
@MainActor private final class AdjacentPlayerRecorder {
    var built: [String] = []
    var players: [AVPlayer] = []
}
@MainActor private final class AdjacentFixture {
    let api: APIClient
    let session: URLSession
    let pool: StoryVideoPlaybackPool
    let engine: MediaEngine
    let budget: AdjacentBudget
    let recorder: AdjacentPlayerRecorder
    var selected: StoryStack!
    private let previousBaseURL: String
    init(responseCache: MobileResponseDiskCache = MobileResponseDiskCache()) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdjacentURLProtocol.self]
        session = URLSession(configuration: config)
        api = APIClient(session: session, responseCache: responseCache)
        previousBaseURL = api.baseURLString
        api.baseURLString = "https://adjacent-api-test.invalid"
        api.authToken = "adjacent-test-\(UUID())"
        let recorder = AdjacentPlayerRecorder(), budget = AdjacentBudget()
        self.recorder = recorder
        self.budget = budget
        pool = StoryVideoPlaybackPool(maxPreparedPlayers: 2) { url in
            recorder.built.append(url.lastPathComponent)
            let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
            recorder.players.append(player)
            return .init(player: player, playbackURL: url, cacheState: "test", wasPrerolled: true)
        }
        engine = MediaEngine(storyVideoPlaybackPool: pool, adjacentStackLimit: { _ in budget.limit },
            playerPreparationMode: { .standard })
    }
    func open(adjacent: [String]) { engine.warmStoryOpen(storyId: "selected", adjacentIds: adjacent, api: api) }
    func appear() { engine.storyViewerDidAppear(storyId: "selected"); prepare() }
    func prepare() { engine.prepare(stack: selected, around: 0, activeIdentity: selected.items[0].playbackIdentity) }
    func close() {
        engine.removeAll()
        recorder.players.forEach { $0.replaceCurrentItem(with: nil) }
        api.authToken = nil
        api.baseURLString = previousBaseURL
        session.invalidateAndCancel()
        AdjacentURLProtocol.handler = nil
    }
}

private final class AdjacentRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(String, AdjacentURLProtocol)] = []
    var ids: [String] { lock.lock(); defer { lock.unlock() }; return requests.map(\.0) }
    var count: Int { ids.count }
    func contains(_ id: String) -> Bool { ids.contains(id) }
    func add(_ id: String, _ loader: AdjacentURLProtocol) { lock.lock(); requests.append((id, loader)); lock.unlock() }
    func finish(_ id: String, occurrence: Int = 0, body: Data) {
        lock.lock(); let loader = requests.filter { $0.0 == id }.dropFirst(occurrence).first?.1; lock.unlock()
        loader?.finish(body: body)
    }
}
private final class AdjacentURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest, AdjacentURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        guard path == "/api/mobile/feed" || path.hasPrefix("/api/mobile/stories/") else {
            finish(body: Data(), status: 404)
            return
        }
        guard let handler = Self.handler else { finish(body: Data("{}".utf8)); return }
        handler(request, self)
    }
    override func stopLoading() {}
    func finish(body: Data, status: Int = 200) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
