import AVFoundation
import Foundation
import XCTest
import UIKit
@testable import UBEYE

final class FeedPerformanceTests: XCTestCase {
    @MainActor
    func testColdVisibleStackPrewarmsImmediatelyAfterItsPrefetchCompletes() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "network-warm-\(UUID())"
        let gate = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in gate.set(loader) }
        var built: [URL] = []
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1) { url in built.append(url); return .init(player: player, playbackURL: url, cacheState: "test") }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { engine.removeAll(); player.replaceCurrentItem(with: nil) }
        engine.prefetchStoryStacks(ids: ["cold-selected"], api: api, priority: .visible)
        for _ in 0..<100 where !gate.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gate.hasRequest)
        XCTAssertTrue(built.isEmpty)
        gate.finish(status: 200, body: Self.prefetchStackData(id: "cold-selected"))
        for _ in 0..<100 where built.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(built.count, 1, "New network metadata must start the visible candidate's player without another scroll/open event")
        XCTAssertEqual(built.first?.lastPathComponent, "cold-selected.m3u8")
    }

    @MainActor
    func testSupersededVisiblePrefetchCannotPrewarmItsLateResponse() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "intent-warm-\(UUID())"
        let old = FeedResponseGate(), current = FeedResponseGate()
        FeedURLProtocol.handler = { request, loader in
            if request.url?.lastPathComponent == "old" { old.set(loader) } else { current.set(loader) }
        }
        var built: [String] = []
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1) { url in built.append(url.lastPathComponent); return .init(player: AVPlayer(), playbackURL: url, cacheState: "test") }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { engine.removeAll() }
        engine.prefetchStoryStacks(ids: ["old"], api: api, priority: .visible)
        for _ in 0..<100 where !old.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        engine.prefetchStoryStacks(ids: ["current"], api: api, priority: .visible)
        for _ in 0..<100 where !current.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(old.hasRequest && current.hasRequest)
        current.finish(status: 200, body: Self.prefetchStackData(id: "current"))
        for _ in 0..<100 where built.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        old.finish(status: 200, body: Self.prefetchStackData(id: "old"))
        for _ in 0..<100 where api.memoryCachedStoryStack(storyId: "old") == nil { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(built, ["current.m3u8"], "Late metadata must respect the latest visible intent")
    }

    @MainActor
    func testVisiblePrefetchCompletionRechecksPlaybackBudget() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "budget-warm-\(UUID())"
        let gate = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in gate.set(loader) }
        var builds = 0
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1) { url in builds += 1; return .init(player: AVPlayer(), playbackURL: url, cacheState: "test") }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { NetworkQualityMonitor.shared.clearActivePlayback(identity: "prefetch-budget"); engine.removeAll() }
        engine.prefetchStoryStacks(ids: ["budget"], api: api, priority: .visible)
        for _ in 0..<100 where !gate.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gate.hasRequest)
        NetworkQualityMonitor.shared.setActivePlayback(identity: "prefetch-budget", buffering: true)
        gate.finish(status: 200, body: Self.prefetchStackData(id: "budget"))
        for _ in 0..<100 where api.memoryCachedStoryStack(storyId: "budget") == nil { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(builds, 0, "A request started with headroom must not spend bandwidth after visible playback starts buffering")
    }

    @MainActor
    func testInactiveViewportReleasePreservesCurrentOwnersPreparedPlayer() async throws {
        let fixture = try await predictiveFixture(ids: ["visible"])
        defer { fixture.close() }
        let owner = UUID()
        fixture.update(owner: owner, id: "visible")
        try await waitForPredictiveCondition { fixture.recorder.built == ["visible.m3u8"] }
        let identity = try XCTUnwrap(fixture.sources["visible"]?.identity)

        fixture.engine.releasePredictiveStoryIntent(owner: UUID())
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(fixture.pool.hasPreparation(for: identity), "An inactive tab's cleanup must leave the visible tab's player available")
        XCTAssertEqual(fixture.recorder.built, ["visible.m3u8"])

        fixture.engine.releasePredictiveStoryIntent(owner: owner)
        XCTAssertFalse(fixture.pool.hasPreparation(for: identity), "Only the owning viewport can relinquish its preparation")
    }

    @MainActor
    func testViewportHandoverRejectsOldOwnersReleaseAndLateMetadata() async throws {
        let fixture = try await predictiveFixture(ids: ["current"])
        defer { fixture.close() }
        let late = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in late.set(loader) }
        let oldOwner = UUID(), currentOwner = UUID()
        fixture.update(owner: oldOwner, id: "late-old")
        try await waitForPredictiveCondition { late.hasRequest }
        fixture.update(owner: currentOwner, id: "current")
        try await waitForPredictiveCondition { fixture.recorder.built == ["current.m3u8"] }
        fixture.engine.releasePredictiveStoryIntent(owner: oldOwner)

        late.finish(status: 200, body: Self.prefetchStackData(id: "late-old"))
        try await waitForPredictiveCondition { fixture.api.memoryCachedStoryStack(storyId: "late-old") != nil }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fixture.recorder.built, ["current.m3u8"], "Old metadata may be cached but must never reclaim the new viewport's player lane")
        XCTAssertTrue(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["current"]?.identity)))
    }

    @MainActor
    func testCancelledTouchRestoresUnchangedViewportWithoutAnotherIntent() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport", "pressed"])
        defer { fixture.close() }
        fixture.update(owner: UUID(), id: "viewport")
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        fixture.engine.warmStoryOpen(storyId: "pressed", adjacentIds: [], api: fixture.api)
        try await waitForPredictiveCondition { fixture.recorder.built.last == "pressed.m3u8" }
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))

        fixture.engine.cancelTouchedStoryPreparation()
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8", "pressed.m3u8", "viewport.m3u8"] }
        XCTAssertTrue(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["pressed"]?.identity)))
    }

    @MainActor
    func testViewportChangesDuringTouchRestoreLatestVideoAndImage() async throws {
        let fixture = try await predictiveFixture(ids: ["before", "after", "pressed"])
        defer { fixture.close() }
        let imageURL = try makePredictiveImage()
        defer { try? FileManager.default.removeItem(at: imageURL) }
        let owner = UUID()
        fixture.update(owner: owner, id: "before")
        try await waitForPredictiveCondition { fixture.recorder.built == ["before.m3u8"] }
        fixture.engine.warmStoryOpen(storyId: "pressed", adjacentIds: [], api: fixture.api)
        try await waitForPredictiveCondition { fixture.recorder.built.last == "pressed.m3u8" }

        fixture.update(owner: owner, id: "after", images: [imageURL])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fixture.recorder.built, ["before.m3u8", "pressed.m3u8"], "Viewport changes are retained while the touch owns required preparation")
        XCTAssertNil(MediaImageCache.shared.cachedImage(for: imageURL))
        fixture.engine.cancelTouchedStoryPreparation()
        try await waitForPredictiveCondition {
            fixture.recorder.built.last == "after.m3u8" && MediaImageCache.shared.cachedImage(for: imageURL) != nil
        }
        XCTAssertEqual(fixture.recorder.built, ["before.m3u8", "pressed.m3u8", "after.m3u8"])
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["before"]?.identity)))
    }

    @MainActor
    func testTouchExpiryRestoresUnchangedViewportWithoutScroll() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport", "pressed"])
        defer { fixture.close() }
        fixture.update(owner: UUID(), id: "viewport")
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        fixture.engine.warmStoryOpen(storyId: "pressed", adjacentIds: [], api: fixture.api)
        try await waitForPredictiveCondition { fixture.recorder.built.last == "pressed.m3u8" }

        // Exercise the real lease timer, rather than invoking cancellation on its behalf.
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8", "pressed.m3u8", "viewport.m3u8"] }
        XCTAssertTrue(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))
    }

    @MainActor
    func testViewerClaimPreventsTouchCleanupFromRestoringFeedPreparation() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport", "pressed"])
        defer { fixture.close() }
        let owner = UUID()
        fixture.update(owner: owner, id: "viewport")
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        fixture.engine.warmStoryOpen(storyId: "pressed", adjacentIds: [], api: fixture.api)
        try await waitForPredictiveCondition { fixture.recorder.built.last == "pressed.m3u8" }
        fixture.engine.storyViewerDidAppear(storyId: "pressed")
        fixture.engine.releasePredictiveStoryIntent(owner: owner)
        fixture.engine.cancelTouchedStoryPreparation()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(fixture.recorder.built, ["viewport.m3u8", "pressed.m3u8"])
        XCTAssertTrue(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["pressed"]?.identity)), "Feed disappearance must not discard the destination claimed by the viewer")
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))
    }

    @MainActor
    func testBudgetRecoveryReappliesRetainedViewportWithoutAnotherCallback() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport"])
        defer { fixture.close() }
        let token = StoryUploadPriority.shared.begin()
        var tokenActive = true
        defer { if tokenActive { StoryUploadPriority.shared.end(token) } }
        fixture.update(owner: UUID(), id: "viewport")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(fixture.recorder.built.isEmpty, "An upload retains intent but must not start speculative preparation")

        StoryUploadPriority.shared.end(token)
        tokenActive = false
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        XCTAssertTrue(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))
    }

    @MainActor
    func testAccountChangeWhileTouchHeldCannotRestorePreviousViewportsIntent() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport", "pressed"])
        defer { fixture.close() }
        fixture.update(owner: UUID(), id: "viewport")
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        fixture.engine.warmStoryOpen(storyId: "pressed", adjacentIds: [], api: fixture.api)
        try await waitForPredictiveCondition { fixture.recorder.built.last == "pressed.m3u8" }
        fixture.api.accountIdentifier = "new-account-\(UUID())"
        fixture.engine.cancelTouchedStoryPreparation()
        NotificationCenter.default.post(name: NetworkQualityMonitor.playbackBudgetChanged, object: nil)
        for _ in 0..<30 { await Task.yield() }

        XCTAssertEqual(fixture.recorder.built, ["viewport.m3u8", "pressed.m3u8"], "Account invalidation must fence both touch cancellation and later budget recovery")
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))
    }

    @MainActor
    func testReleasedViewportDoesNotReturnWhenTouchIsCancelled() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport", "pressed"])
        defer { fixture.close() }
        let owner = UUID()
        fixture.update(owner: owner, id: "viewport")
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        fixture.engine.warmStoryOpen(storyId: "pressed", adjacentIds: [], api: fixture.api)
        try await waitForPredictiveCondition { fixture.recorder.built.last == "pressed.m3u8" }
        fixture.engine.releasePredictiveStoryIntent(owner: owner)
        fixture.engine.cancelTouchedStoryPreparation()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(fixture.recorder.built, ["viewport.m3u8", "pressed.m3u8"])
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["viewport"]?.identity)))
        XCTAssertFalse(fixture.pool.hasPreparation(for: try XCTUnwrap(fixture.sources["pressed"]?.identity)))
    }

    @MainActor
    func testBootstrapWarmupsCannotReplaceOwnedViewportPreparation() async throws {
        let fixture = try await predictiveFixture(ids: ["viewport", "bootstrap"])
        defer { fixture.close() }
        let bootstrap = try XCTUnwrap(fixture.api.memoryCachedStoryStack(storyId: "bootstrap"))
        let viewportIdentity = try XCTUnwrap(fixture.sources["viewport"]?.identity)
        fixture.update(owner: UUID(), id: "viewport")
        try await waitForPredictiveCondition { fixture.recorder.built == ["viewport.m3u8"] }
        var feed = try Self.feed(name: "Bootstrap")
        feed.initialPlaybackDescriptors = [InitialPlaybackDescriptor(
            viewerId: feed.myStory.owner.id, stackId: bootstrap.story.id, owner: feed.myStory.owner,
            item: try XCTUnwrap(bootstrap.story.items.first),
            expiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(600)))]

        fixture.engine.preheat(feed: feed, priority: .visible)
        XCTAssertTrue(fixture.pool.hasPreparation(for: viewportIdentity), "A later feed snapshot must not replace the measured viewport")
        fixture.engine.prepareInitialStoryStacks(ids: ["bootstrap"], embeddedStacks: ["bootstrap": bootstrap])
        XCTAssertTrue(fixture.pool.hasPreparation(for: viewportIdentity), "Embedded startup stacks have lower priority than the owned viewport")
        fixture.engine.restoreAndPrefetchStoryStacks(ids: ["bootstrap"], api: fixture.api,
            priority: .visible, refresh: false, limit: 1)
        // Also exercise the notification path, where a stale initial source list
        // previously could reclaim the player after a resource-budget change.
        NotificationCenter.default.post(name: NetworkQualityMonitor.playbackBudgetChanged, object: nil)
        for _ in 0..<40 { await Task.yield() }
        XCTAssertTrue(fixture.pool.hasPreparation(for: viewportIdentity))
        XCTAssertEqual(fixture.recorder.built, ["viewport.m3u8"])
    }

    @MainActor
    func testNewBootstrapScopeCannotRebindPreviousAccountsWarmSources() async throws {
        let fixture = try await predictiveFixture(ids: ["previous-account"])
        defer { fixture.close() }
        let previousIdentity = try XCTUnwrap(fixture.sources["previous-account"]?.identity)
        fixture.engine.prefetchStoryStacks(ids: ["previous-account"], api: fixture.api, priority: .visible)
        try await waitForPredictiveCondition { fixture.recorder.built == ["previous-account.m3u8"] }
        XCTAssertTrue(fixture.pool.hasPreparation(for: previousIdentity))

        fixture.api.accountIdentifier = "next-bootstrap-account-\(UUID())"
        let response = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in response.set(loader) }
        fixture.engine.prefetchStoryStacks(ids: ["next-account"], api: fixture.api, priority: .visible)
        try await waitForPredictiveCondition { response.hasRequest }
        XCTAssertFalse(fixture.pool.hasPreparation(for: previousIdentity), "A new account's bootstrap must immediately relinquish old account preparation")

        // A pending request records its own scope before it has any replacement
        // sources. Budget recovery must not attach those credentials to the old list.
        NotificationCenter.default.post(name: NetworkQualityMonitor.playbackBudgetChanged, object: nil)
        for _ in 0..<30 { await Task.yield() }
        XCTAssertFalse(fixture.pool.hasPreparation(for: previousIdentity))
        XCTAssertEqual(fixture.recorder.built, ["previous-account.m3u8"])

        response.finish(status: 200, body: Self.prefetchStackData(id: "next-account"))
        try await waitForPredictiveCondition { fixture.recorder.built.last == "next-account.m3u8" }
        XCTAssertEqual(fixture.recorder.built, ["previous-account.m3u8", "next-account.m3u8"])
        XCTAssertFalse(fixture.pool.hasPreparation(for: previousIdentity))
    }

    @MainActor
    func testOwnedVisibleImageStackPreheatsFullImageWithoutThumbnail() async throws {
        let fixture = try await predictiveFixture(ids: [])
        defer { fixture.close() }
        let imageURL = try makePredictiveImage()
        defer { try? FileManager.default.removeItem(at: imageURL) }
        let body = try JSONSerialization.data(withJSONObject: ["ok": true, "story": [
            "id": "photo", "creatorId": "creator", "creator": "Creator", "handle": "creator",
            "items": [["id": "photo-item", "assetKind": "image", "mediaUrl": imageURL.absoluteString,
                       "title": "", "postedAt": "now"]]]])
        let response = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in response.set(loader) }
        fixture.update(owner: UUID(), id: "photo")
        try await waitForPredictiveCondition { response.hasRequest }
        XCTAssertNil(MediaImageCache.shared.cachedImage(for: imageURL))

        response.finish(status: 200, body: body)
        try await waitForPredictiveCondition { MediaImageCache.shared.cachedImage(for: imageURL) != nil }
        let item = try XCTUnwrap(fixture.api.memoryCachedStoryStack(storyId: "photo")?.story.items.first)
        XCTAssertNil(item.thumbnailUrl)
        XCTAssertEqual(item.playbackMediaUrl, imageURL)
        XCTAssertTrue(fixture.recorder.built.isEmpty, "Image preparation must not allocate a video player")
    }

    @MainActor
    private func makePredictiveImage() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("predictive-\(UUID()).png")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        try XCTUnwrap(image.pngData()).write(to: url)
        return url
    }

    @MainActor
    private func predictiveFixture(ids: [String]) async throws -> PredictiveEngineFixture {
        let session = session()
        let api = APIClient(session: session)
        api.authToken = "predictive-test-\(UUID())"
        api.accountIdentifier = "predictive-viewer-\(UUID())"
        FeedURLProtocol.handler = { request, loader in
            guard let id = request.url?.lastPathComponent, ids.contains(id) else { loader.finish(status: 404); return }
            loader.finish(status: 200, body: Self.prefetchStackData(id: id))
        }
        do {
            var sources: [String: StoryVideoPlaybackSource] = [:]
            for id in ids {
                let response = try await api.storyStack(storyId: id)
                sources[id] = try XCTUnwrap(response.story.items.first?.playbackSource)
            }
            let recorder = PredictiveBuildRecorder()
            let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1) { url in
                recorder.built.append(url.lastPathComponent)
                let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
                recorder.players.append(player)
                return .init(player: player, playbackURL: url, cacheState: "test")
            }
            return PredictiveEngineFixture(api: api, session: session, pool: pool,
                engine: MediaEngine(storyVideoPlaybackPool: pool), recorder: recorder, sources: sources)
        } catch {
            api.authToken = nil
            session.invalidateAndCancel()
            throw error
        }
    }

    @MainActor
    private func waitForPredictiveCondition(_ condition: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Timed out waiting for observable media preparation", file: file, line: line)
    }

    private static func prefetchStackData(id: String) -> Data {
        Data("""
        {"ok":true,"story":{"id":"\(id)","creatorId":"creator","creator":"Creator","handle":"creator","items":[
          {"id":"\(id)-video","assetKind":"video","mediaUrl":"https://media.invalid/\(id).m3u8","title":"","postedAt":"now","durationSeconds":8}
        ]}}
        """.utf8)
    }

    @MainActor
    func testLateStoryRefreshKeepsNavigatedVideoPriorityAndReplyDraft() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "refresh-priority-\(UUID())"
        let data = Data("""
        {"ok":true,"story":{"id":"selected","creatorId":"creator","creator":"Creator","handle":"creator","items":[
          {"id":"first-\(UUID())","assetKind":"video","mediaUrl":"https://media.invalid/first.m3u8","title":"","postedAt":"now"},
          {"id":"next-\(UUID())","assetKind":"video","mediaUrl":"https://media.invalid/next.m3u8","title":"","postedAt":"now"}
        ]}}
        """.utf8)
        FeedURLProtocol.handler = { _, loader in loader.finish(status: 200, body: data) }
        let response = try await api.storyStack(storyId: "selected")
        let pending = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in pending.set(loader) }
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 0) { url in
            .init(player: AVPlayer(), playbackURL: url, cacheState: "test")
        }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { engine.removeAll() }
        engine.storyViewerDidAppear(storyId: "selected")
        let store = StoryStackStore()
        let load = Task { await store.load(storyId: "selected", api: api, mediaEngine: engine) }
        for _ in 0..<100 where !pending.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(pending.hasRequest)
        let next = response.story.items[1]
        store.markActiveItem(next)
        store.replyText = "Keep this draft"
        engine.prepare(stack: response.story, around: 1, activeIdentity: next.playbackIdentity)
        pending.finish(status: 200, body: data)
        await load.value
        XCTAssertEqual(store.replyText, "Keep this draft")
        XCTAssertTrue(pool.hasPreparation(for: next.playbackIdentity))
        XCTAssertFalse(pool.hasPreparation(for: response.story.items[0].playbackIdentity))
        store.replyText = ""
    }

    @MainActor
    func testOpeningStoryPreparesVisibleVideoEvenWhenSpeculativeBudgetIsZero() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "visible-priority-\(UUID())"
        let data = Data("""
        {"ok":true,"story":{"id":"selected","creatorId":"creator","creator":"Creator","handle":"creator","items":[
          {"id":"selected-video","assetKind":"video","mediaUrl":"https://media.invalid/selected.m3u8","title":"","postedAt":"2026-09-18T00:00:00Z","durationSeconds":8},
          {"id":"next-video","assetKind":"video","mediaUrl":"https://media.invalid/next.m3u8","title":"","postedAt":"2026-09-18T00:00:00Z","durationSeconds":8}
        ]}}
        """.utf8)
        FeedURLProtocol.handler = { _, loader in loader.finish(status: 200, body: data) }
        let response = try await api.storyStack(storyId: "selected")
        let source = try XCTUnwrap(response.story.items.first?.playbackSource)
        let neighbor = try XCTUnwrap(response.story.items.last?.playbackSource)
        var builds = 0
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 0) { url in
            builds += 1
            return .init(player: player, playbackURL: url, cacheState: "test")
        }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { engine.removeAll(); player.replaceCurrentItem(with: nil) }
        engine.storyViewerDidAppear(storyId: "selected")
        let store = StoryStackStore()
        await store.load(storyId: "selected", api: api, mediaEngine: engine)
        let prepared = await pool.takePreparedPlayer(for: source)
        XCTAssertTrue(prepared?.player === player, "The visible destination must survive a zero speculative budget")
        XCTAssertFalse(pool.hasPreparation(for: neighbor.identity))
        XCTAssertEqual(builds, 1, "Cache display and network refresh must share the visible preparation")
    }

    @MainActor
    func testTouchDownPreparesCachedStoryBeforeNeighborRestorationOrViewerPresentation() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "touch-warm-\(UUID())"
        let data = Data("""
        {"ok":true,"story":{"id":"selected","creatorId":"creator","creator":"Creator","handle":"creator","items":[
          {"id":"selected-video","assetKind":"video","mediaUrl":"https://media.invalid/selected.m3u8","title":"","postedAt":"2026-09-16T00:00:00Z","durationSeconds":8}
        ]}}
        """.utf8)
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/stories/selected" { loader.finish(status: 200, body: data) }
            else { loader.finish(status: 404) }
        }
        let stack = try await api.storyStack(storyId: "selected")
        let source = try XCTUnwrap(stack.story.items.first?.playbackSource)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1) { url in
            .init(player: player, playbackURL: url, cacheState: "test", wasPrerolled: true)
        }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { engine.removeAll(); player.replaceCurrentItem(with: nil) }
        engine.warmStoryOpen(storyId: "selected", adjacentIds: ["uncached-neighbor"], api: api)
        // No yield: this must be scheduled during touch-down, before a viewer can
        // cancel the asynchronous disk warm task or wait for an adjacent stack.
        XCTAssertTrue(pool.hasPreparation(for: source.identity))
        engine.storyViewerDidAppear(storyId: "selected")
        let prepared = await pool.takePreparedPlayer(for: source)
        XCTAssertTrue(prepared?.player === player)
        api.authToken = "different-account"
        XCTAssertNil(api.memoryCachedStoryStack(storyId: "selected"))
    }

    @MainActor
    func testTouchedDestinationCanPrepareWithZeroSpeculativePlayerBudgetAndCancelsOnScroll() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "touch-zero-\(UUID())"
        FeedURLProtocol.handler = { _, loader in loader.finish(status: 200, body: Self.prefetchStackData(id: "selected")) }
        let response = try await api.storyStack(storyId: "selected")
        var built: [String] = []
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 0) { url in
            built.append(url.lastPathComponent)
            return .init(player: AVPlayer(), playbackURL: url, cacheState: "test")
        }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        let upload = StoryUploadPriority.shared.begin()
        defer { StoryUploadPriority.shared.end(upload); engine.removeAll() }
        engine.warmStoryOpen(storyId: "selected", adjacentIds: ["neighbor"], api: api)
        for _ in 0..<30 { await Task.yield() }
        XCTAssertEqual(built, ["selected.m3u8"])
        XCTAssertTrue(pool.hasPreparation(for: response.story.items[0].playbackIdentity))
        engine.cancelTouchedStoryPreparation()
        XCTAssertFalse(pool.hasPreparation(for: response.story.items[0].playbackIdentity))
    }

    @MainActor
    func testAbandonedTouchCannotInstallLateSharedMetadata() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "touch-late-\(UUID())"
        let gate = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in gate.set(loader) }
        api.prefetchStoryStacks(ids: ["abandoned"], limit: 1, required: true)
        for _ in 0..<100 where !gate.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gate.hasRequest)
        var built = 0
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 0) { url in
            built += 1
            return .init(player: AVPlayer(), playbackURL: url, cacheState: "test")
        }
        let engine = MediaEngine(storyVideoPlaybackPool: pool)
        defer { engine.removeAll() }
        engine.warmStoryOpen(storyId: "abandoned", adjacentIds: [], api: api)
        for _ in 0..<10 { await Task.yield() }
        engine.cancelTouchedStoryPreparation()
        gate.finish(status: 200, body: Self.prefetchStackData(id: "abandoned"))
        for _ in 0..<100 where api.memoryCachedStoryStack(storyId: "abandoned") == nil { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(api.memoryCachedStoryStack(storyId: "abandoned"), "Unrelated shared prefetch remains reusable")
        XCTAssertEqual(built, 0, "Cancelled touch cannot promote late metadata to required player work")
    }

    @MainActor
    func testReadinessInvalidationDropsConditionalFeedBodyBeforeNextWarm() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "readiness-invalidation"
        var requests = 0
        FeedURLProtocol.handler = { request, loader in
            requests += 1
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            loader.finish(status: 200, headers: ["ETag": "old"], body: Data("{\"ok\":true}".utf8))
        }
        let _: BasicOkResponse = try await api.get("/api/mobile/feed")
        api.invalidateMobileFeedCache()
        let _: BasicOkResponse = try await api.get("/api/mobile/feed")
        XCTAssertEqual(requests, 2)
    }

    @MainActor
    func testViewerClaimsTouchedMetadataWithoutRestartingRequest() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "touch-claim-\(UUID())"
        let gate = FeedResponseGate()
        var requests = 0
        FeedURLProtocol.handler = { _, loader in requests += 1; gate.set(loader) }
        let engine = MediaEngine(storyVideoPlaybackPool: StoryVideoPlaybackPool(maxPreparedPlayers: 0) { _ in nil })
        defer { engine.removeAll() }
        engine.warmStoryOpen(storyId: "claimed", adjacentIds: [], api: api)
        for _ in 0..<100 where !gate.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gate.hasRequest)
        engine.storyViewerDidAppear(storyId: "claimed")
        let visible = Task { try await api.storyStack(storyId: "claimed", refresh: true) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(requests, 1, "Presentation must adopt the press's in-flight metadata request")
        gate.finish(status: 200, body: Self.prefetchStackData(id: "claimed"))
        let response = try await visible.value
        XCTAssertEqual(response.story.id, "claimed")
        XCTAssertEqual(requests, 1)
    }

    @MainActor
    func testAbandonedOwnedTouchCannotPopulateStackCache() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "touch-owned-\(UUID())"
        let gate = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in gate.set(loader) }
        let engine = MediaEngine(storyVideoPlaybackPool: StoryVideoPlaybackPool(maxPreparedPlayers: 0) { _ in nil })
        defer { engine.removeAll() }
        engine.warmStoryOpen(storyId: "abandoned-owned", adjacentIds: [], api: api)
        for _ in 0..<100 where !gate.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gate.hasRequest)
        engine.cancelTouchedStoryPreparation()
        gate.finish(status: 200, body: Self.prefetchStackData(id: "abandoned-owned"))
        for _ in 0..<30 { await Task.yield() }
        XCTAssertNil(api.memoryCachedStoryStack(storyId: "abandoned-owned"))
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeedURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func tearDown() {
        FeedURLProtocol.handler = nil
        super.tearDown()
    }

    @MainActor
    func testResponseDecodingRunsOffMainThread() async throws {
        struct Probe: Decodable {
            let onMainThread: Bool
            init(from decoder: Decoder) throws { onMainThread = Thread.isMainThread }
        }
        let transport = APITransport(session: session())
        let value = try await transport.decode(Probe.self, from: Data("{}".utf8))
        XCTAssertFalse(value.onMainThread)
    }

    @MainActor
    func testCancelledTransportDoesNotCreateSessionTask() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let transport = APITransport(session: session)
        FeedURLProtocol.handler = { _, loader in
            XCTFail("A cancelled transport call must not create a URLSession task")
            loader.finish(status: 200)
        }
        let request = URLRequest(url: URL(string: "https://feed.invalid/cancelled")!)
        let task = Task { try await transport.data(for: request) }
        // This main-actor child cannot enter the transport before cancellation.
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled transport calls must finish with cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testConditionalFeedReusesBodyAndIsolatesAccountsAndMutations() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "account-a"
        var requests = 0
        FeedURLProtocol.handler = { request, loader in
            requests += 1
            if requests == 2 {
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"feed-a\"")
                loader.finish(status: 304)
            } else {
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
                loader.finish(status: 200, headers: ["ETag": "\"feed-a\""], body: Data("{\"ok\":true}".utf8))
            }
        }
        let first: BasicOkResponse = try await api.get("/api/mobile/feed")
        let second: BasicOkResponse = try await api.get("/api/mobile/feed")
        XCTAssertTrue(first.ok && second.ok)
        let _: BasicOkResponse = try await api.postEmpty("/api/mobile/test-mutation")
        let _: BasicOkResponse = try await api.get("/api/mobile/feed")
        api.authToken = "account-b"
        let _: BasicOkResponse = try await api.get("/api/mobile/feed")
        XCTAssertEqual(requests, 5)
    }

    @MainActor
    func testUnsolicited304RetriesWithoutValidator() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "retry-account"
        var requests = 0
        FeedURLProtocol.handler = { request, loader in
            requests += 1
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            loader.finish(status: requests == 1 ? 304 : 200, body: Data("{\"ok\":true}".utf8))
        }
        let result: BasicOkResponse = try await api.get("/api/mobile/feed")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(requests, 2)
    }

    @MainActor
    func testFreshFeedWinsWithoutWaitingForDiskOrThumbnails() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "startup-\(UUID())"
        let diskGate = FeedTestGate()
        let networkFeed = try Self.feed(name: "network")
        let cachedFeed = try Self.feed(name: "disk")
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" {
                loader.finish(status: 200, body: try! JSONEncoder().encode(networkFeed))
            } else { loader.finish(status: 404) }
        }
        let store = FeedStore(readCachedFeed: { _ in await diskGate.wait(); return cachedFeed })
        let engine = MediaEngine()
        let start = ContinuousClock.now
        await store.load(api: api, mediaEngine: engine)
        XCTAssertEqual(store.feed?.session.displayName, "network")
        // A generous regression ceiling, not a physical-device launch claim.
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        diskGate.release()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(store.feed?.session.displayName, "network")
        XCTAssertFalse(store.isLoading)
        engine.removeAll()
    }

    @MainActor
    func testDiskContentPresentsBeforeSlowNetworkCompletes() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "disk-first-\(UUID())"
        let cached = try Self.feed(name: "disk")
        let pending = FeedResponseGate()
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { pending.set(loader) }
            else { loader.finish(status: 404) }
        }
        let store = FeedStore(readCachedFeed: { _ in cached })
        let engine = MediaEngine()
        let task = Task { await store.load(api: api, mediaEngine: engine) }
        for _ in 0..<100 where store.feed == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.feed?.session.displayName, "disk")
        XCTAssertFalse(store.isLoading)
        pending.finish(status: 200, body: try JSONEncoder().encode(Self.feed(name: "network")))
        await task.value
        engine.removeAll()
    }

    @MainActor
    func testAccountChangeDiscardsInFlightFeed() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "old-account"
        let pending = FeedResponseGate()
        FeedURLProtocol.handler = { _, loader in pending.set(loader) }
        let task = Task { () -> BasicOkResponse in try await api.get("/api/mobile/feed") }
        for _ in 0..<100 where !pending.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(pending.hasRequest)
        api.authToken = "new-account"
        pending.finish(status: 200, body: Data("{\"ok\":true}".utf8))
        do { _ = try await task.value; XCTFail("A previous account response must be discarded") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    @MainActor
    func testCompactPaginationCannotOverwriteConcurrentRefresh() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "pagination"
        let pending = FeedResponseGate()
        FeedURLProtocol.handler = { request, loader in
            XCTAssertTrue(request.url!.absoluteString.contains("format=timeline-v1"))
            pending.set(loader)
        }
        let store = FeedStore()
        store.feed = try Self.feed(name: "old", cursor: "page-a")
        let engine = MediaEngine()
        let task = Task { await store.loadNextPage(api: api, mediaEngine: engine) }
        for _ in 0..<100 where !pending.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        store.feed = try Self.feed(name: "refreshed", cursor: "page-b")
        pending.finish(status: 200, body: Data("{\"ok\":true,\"followingTimelineStories\":[],\"nextCursor\":null}".utf8))
        await task.value
        XCTAssertEqual(store.feed?.session.displayName, "refreshed")
        XCTAssertEqual(store.feed?.nextCursor, "page-b")
        engine.removeAll()
    }

    @MainActor
    func testRepresentativeFeedDecodeBudget() async throws {
        let base = try Self.feed(name: "benchmark")
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
        let cards: [[String: Any]] = (0..<50).map { i in [
            "id": "story-\(i)", "creator": "Creator \(i)", "handle": "creator\(i)",
            "assetKind": "image", "mediaUrl": "https://media.invalid/\(i).jpg", "title": "Story \(i)",
            "textOverlays": [["id": "text-\(i)", "label": String(repeating: "A caption. ", count: 20), "positionX": 50, "positionY": 74]],
        ] }
        object["followingTimelineStories"] = cards
        let data = try JSONSerialization.data(withJSONObject: object)
        let session = session()
        defer { session.invalidateAndCancel() }
        let transport = APITransport(session: session)
        var samples: [Double] = []
        for i in 0..<55 {
            let start = ContinuousClock.now
            let decoded = try await transport.decode(MobileFeedResponse.self, from: data)
            XCTAssertEqual(decoded.followingTimelineStories?.count, 50)
            let elapsed = start.duration(to: .now).components
            if i >= 5 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
        }
        samples.sort()
        let p95 = samples[Int(ceil(Double(samples.count) * 0.95)) - 1]
        XCTAssertLessThan(p95, 50, "Representative feed decoding exceeded the simulator regression budget")
        let report: [String: Any] = ["scenario": "feed_decode_50_creators", "environment": "simulator",
            "samples": samples.count, "payloadBytes": data.count, "p50Ms": samples[samples.count / 2], "p95Ms": p95, "budgetMs": 50]
        let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print("FEED_PERFORMANCE_BENCHMARK \(String(decoding: json, as: UTF8.self))")
    }

    @MainActor
    func testSecondTabUsesSharedFeedWithoutDiskOrAnotherNetworkRequest() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "shared-tabs-\(UUID())"
        let response = try Self.feed(name: "shared", cursor: "second-page")
        var requests = 0
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" {
                requests += 1
                XCTAssertTrue(request.url!.absoluteString.contains("startup=compact-v1"))
                loader.finish(status: 200, body: try! JSONEncoder().encode(response))
            } else { loader.finish(status: 404) }
        }
        let home = FeedStore(readCachedFeed: { _ in nil })
        let following = FeedStore(readCachedFeed: { _ in XCTFail("Fresh shared memory must bypass disk"); return nil })
        let engine = MediaEngine()
        defer { engine.removeAll() }
        await home.load(api: api, mediaEngine: engine)
        await following.load(api: api, mediaEngine: engine)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(following.feed?.session.displayName, "shared")
        XCTAssertFalse(following.isLoading)
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" {
                XCTAssertTrue(request.url!.absoluteString.contains("format=timeline-v1"))
                loader.finish(status: 200, body: Data("{\"ok\":true,\"followingTimelineStories\":[],\"nextCursor\":null}".utf8))
            } else { loader.finish(status: 404) }
        }
        await following.loadNextPage(api: api, mediaEngine: engine)
        XCTAssertNil(following.feed?.nextCursor)
        XCTAssertEqual(home.feed?.nextCursor, "second-page", "Pagination belongs to each tab")
        XCTAssertEqual(api.memoryCachedMobileFeed?.response.nextCursor, "second-page")
    }

    @MainActor
    func testSharedFeedIsInvalidatedByAccountIdentityChanges() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "shared-account-\(UUID())"
        api.accountIdentifier = "first"
        let response = try Self.feed(name: "first")
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" {
                loader.finish(status: 200, body: try! JSONEncoder().encode(response))
            } else { loader.finish(status: 404) }
        }
        _ = try await api.mobileFeed(forceRefresh: false)
        XCTAssertNotNil(api.memoryCachedMobileFeed)
        let previousIdentity = api.feedSessionIdentity
        api.accountIdentifier = "second"
        XCTAssertNil(api.memoryCachedMobileFeed)
        XCTAssertNotEqual(api.feedSessionIdentity, previousIdentity)
    }

    @MainActor
    func testFeedMutationInvalidatesSnapshotButTelemetryDoesNot() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "shared-mutations-\(UUID())"
        let response = try Self.feed(name: "snapshot")
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" {
                loader.finish(status: 200, body: try! JSONEncoder().encode(response))
            } else if request.url?.path == "/api/mobile/media-config" { loader.finish(status: 404) }
            else { loader.finish(status: 200, body: Data("{\"ok\":true}".utf8)) }
        }
        _ = try await api.mobileFeed(forceRefresh: false)
        let _: BasicOkResponse = try await api.postEmpty("/api/mobile/performance-events")
        XCTAssertNotNil(api.memoryCachedMobileFeed)
        let _: BasicOkResponse = try await api.postEmpty("/api/mobile/follows")
        XCTAssertNil(api.memoryCachedMobileFeed)
        _ = try await api.mobileFeed(forceRefresh: false)
        api.invalidateMobileFeedCache()
        XCTAssertNil(api.memoryCachedMobileFeed)
    }

    @MainActor
    func testCompactFeedResolvesOlderUploadOverrideAgainstFullOwnStack() async throws {
        let session = session()
        let api = APIClient(session: session)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        api.authToken = "compact-overrides-\(UUID())"
        let imageURL = FileManager.default.temporaryDirectory.appendingPathComponent("feed-preview-\(UUID()).png")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        try XCTUnwrap(image.pngData()).write(to: imageURL)
        defer { try? FileManager.default.removeItem(at: imageURL) }
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.feed(name: "compact"))) as! [String: Any]
        object["myStory"] = ["owner": ["id": "owner", "name": "Owner", "handle": "owner"],
            "hasActiveStory": true, "liveCount": 2, "hasMoreItems": true,
            "items": [["id": "latest", "creator": "Owner", "handle": "owner", "assetKind": "image",
                       "mediaUrl": imageURL.absoluteString, "title": "Story"]]]
        let compactData = try JSONSerialization.data(withJSONObject: object)
        let stackData = try JSONSerialization.data(withJSONObject: ["ok": true, "story": [
            "id": "my-story", "creatorId": "owner", "creator": "Owner", "handle": "owner",
            "items": ["older-upload", "latest"].map { id in ["id": id, "assetKind": "image",
                "mediaUrl": imageURL.absoluteString, "title": "Story", "postedAt": "now"] }]])
        FeedURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { loader.finish(status: 200, body: compactData) }
            else if request.url?.path == "/api/mobile/stories/my-story" { loader.finish(status: 200, body: stackData) }
            else { loader.finish(status: 404) }
        }
        let upload = try JSONDecoder().decode(StoryUploadResponse.self, from: JSONSerialization.data(withJSONObject: [
            "ok": true, "storyId": "older-upload", "processingStatus": "ready",
            "asset": ["assetKind": "image", "mediaUrl": imageURL.absoluteString]]))
        let engine = MediaEngine()
        defer { engine.removeAll() }
        for _ in 0..<2 {
            // Covers both the first network commit and another store reusing memory.
            let store = FeedStore(readCachedFeed: { _ in nil })
            store.registerUploadedStory(upload)
            await store.load(api: api, mediaEngine: engine)
            for _ in 0..<200 where store.feed?.myStory.items.last?.id != "latest" {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(store.feed?.myStory.items.last?.id, "latest")
            XCTAssertEqual(store.feed?.myStory.liveCount, 2)
            XCTAssertEqual(store.feed?.myStory.hasMoreItems, true)
        }
    }

    private static func feed(name: String, cursor: String? = nil) throws -> MobileFeedResponse {
        let object: [String: Any] = ["ok": true, "session": ["displayName": name, "handle": "test"],
            "followingProfiles": [], "followingStories": [], "followingTimelineStories": [],
            "nextCursor": cursor as Any? ?? NSNull(), "discoverTiles": [], "suggestedAccounts": [],
            "myStory": ["owner": ["id": "owner", "name": "Owner", "handle": "owner"],
                        "hasActiveStory": false, "liveCount": 0, "items": []]]
        return try JSONDecoder().decode(MobileFeedResponse.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

@MainActor private final class PredictiveBuildRecorder {
    var built: [String] = []
    var players: [AVPlayer] = []
}

@MainActor private struct PredictiveEngineFixture {
    let api: APIClient
    let session: URLSession
    let pool: StoryVideoPlaybackPool
    let engine: MediaEngine
    let recorder: PredictiveBuildRecorder
    let sources: [String: StoryVideoPlaybackSource]

    func update(owner: UUID, id: String, images: [URL] = []) {
        engine.updatePredictiveStoryIntent(owner: owner, ids: [id], imageURLs: images,
            api: api, direction: .forward, velocityItemsPerSecond: 0)
    }

    func close() {
        engine.removeAll()
        for player in recorder.players { player.replaceCurrentItem(with: nil) }
        api.authToken = nil
        session.invalidateAndCancel()
    }
}

@MainActor private final class FeedTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private final class FeedResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var loader: FeedURLProtocol?
    var hasRequest: Bool { lock.lock(); defer { lock.unlock() }; return loader != nil }
    func set(_ loader: FeedURLProtocol) { lock.lock(); self.loader = loader; lock.unlock() }
    func finish(status: Int, body: Data) {
        lock.lock(); let current = loader; loader = nil; lock.unlock()
        current?.finish(status: status, body: body)
    }
}

private final class FeedURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest, FeedURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { finish(status: 500); return }
        handler(request, self)
    }
    override func stopLoading() {}
    func finish(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
