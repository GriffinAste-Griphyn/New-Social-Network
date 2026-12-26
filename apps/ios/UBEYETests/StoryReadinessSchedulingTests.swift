import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import UBEYE

final class StoryReadinessSchedulingTests: XCTestCase {
    private let viewport = CGRect(x: 0, y: 0, width: 300, height: 600)
    private func candidate(_ id: String, group: String = "feed") -> StoryViewportCandidate {
        StoryViewportCandidate(key: id, storyId: id, group: group, imageURL: nil)
    }

    @MainActor
    func testRetainedInactiveViewportDoesNotEmitOrReleaseAfterLateFeedChange() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let model = ViewportOwnershipFixtureModel()
        var intents: [(tab: Int, owner: UUID, candidates: [StoryViewportCandidate])] = []
        var releases: [(tab: Int, owner: UUID)] = []
        let host = UIHostingController(rootView: ViewportOwnershipFixture(model: model,
            onIntent: { tab, owner, candidates in intents.append((tab, owner, candidates)) },
            onDeactivate: { tab, owner in releases.append((tab, owner)) }))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        for _ in 0..<200 where !intents.contains(where: { $0.tab == 0 && !$0.candidates.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let firstOwner = try XCTUnwrap(intents.first(where: { $0.tab == 0 && !$0.candidates.isEmpty })?.owner)
        XCTAssertTrue(releases.isEmpty, "A never-active mounted tab must not clear shared preparation")

        model.activeTab = 1
        for _ in 0..<200 where !intents.contains(where: { $0.tab == 1 && !$0.candidates.isEmpty }) || releases.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let secondOwner = try XCTUnwrap(intents.first(where: { $0.tab == 1 && !$0.candidates.isEmpty })?.owner)
        XCTAssertNotEqual(firstOwner, secondOwner)
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(releases.first?.owner, firstOwner)

        let intentCount = intents.count
        model.firstImageURL = URL(string: "https://media.invalid/late-following-image.jpg")!
        // The inactive tab remains mounted and receives the late pagination /
        // thumbnail update. Allow its layout and former dwell task to settle.
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(intents.count, intentCount, "A hidden tab must never publish an empty global intent")
        XCTAssertEqual(releases.count, 1, "A hidden tab must release once, not on each feed/layout change")

        model.secondImageURL = URL(string: "https://media.invalid/current-updated-image.jpg")!
        for _ in 0..<200 where !intents.contains(where: { $0.tab == 1 && $0.candidates.first?.imageURL == model.secondImageURL }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(intents.last?.owner, secondOwner)
        XCTAssertEqual(intents.last?.candidates.first?.imageURL, model.secondImageURL,
            "Updated media for the same story key must refresh the active intent")

        model.activeTab = 0
        for _ in 0..<200 where intents.last?.tab != 0 || intents.last?.candidates.first?.imageURL != model.firstImageURL {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(intents.last?.owner, firstOwner, "Retained view identity keeps its stable owner")
        XCTAssertEqual(intents.last?.candidates.first?.imageURL, model.firstImageURL)
        XCTAssertEqual(releases.count, 2)
        XCTAssertEqual(releases.last?.owner, secondOwner)
    }

    func testEagerOffscreenChildrenCannotBecomeVisibleCandidates() {
        var ranking = StoryViewportRanking()
        let frames = ["visible": CGRect(x: 0, y: 100, width: 300, height: 300),
                      "offscreen": CGRect(x: 310, y: 100, width: 300, height: 300)]
        let candidates = [candidate("offscreen", group: "other"), candidate("visible")]
        ranking.observe(frames: frames, viewport: viewport, now: 0)
        XCTAssertEqual(ranking.rank(candidates: candidates, frames: frames, viewport: viewport, now: 1).keys, ["visible"])
        XCTAssertNil(ranking.visibleSince["offscreen"])
    }

    func testVisibilityMustDwellAndLeavingViewportResetsDwell() {
        var ranking = StoryViewportRanking()
        let frames = ["a": CGRect(x: 0, y: 100, width: 300, height: 300)]
        ranking.observe(frames: frames, viewport: viewport, now: 0)
        XCTAssertTrue(ranking.rank(candidates: [candidate("a")], frames: frames, viewport: viewport, now: 0.1).keys.isEmpty)
        XCTAssertEqual(ranking.rank(candidates: [candidate("a")], frames: frames, viewport: viewport, now: 0.13).keys, ["a"])
        ranking.observe(frames: [:], viewport: viewport, now: 0.2)
        ranking.observe(frames: frames, viewport: viewport, now: 0.3)
        XCTAssertTrue(ranking.rank(candidates: [candidate("a")], frames: frames, viewport: viewport, now: 0.4).keys.isEmpty)
    }

    func testActualMovementReversesDirectionalNeighborAndFastMovementLimitsWork() {
        var ranking = StoryViewportRanking()
        let candidates = [candidate("before"), candidate("current"), candidate("after")]
        let initial = ["current": CGRect(x: 0, y: 100, width: 300, height: 300)]
        ranking.observe(frames: initial, viewport: viewport, now: 0)
        let forward = ["current": CGRect(x: 0, y: 70, width: 300, height: 300)]
        ranking.observe(frames: forward, viewport: viewport, now: 0.2)
        XCTAssertEqual(ranking.rank(candidates: candidates, frames: forward, viewport: viewport, now: 0.4).keys, ["current", "after"])
        ranking.observe(frames: initial, viewport: viewport, now: 0.4)
        XCTAssertEqual(ranking.rank(candidates: candidates, frames: initial, viewport: viewport, now: 0.6).keys, ["current", "before"])
        let fast = ["current": CGRect(x: 0, y: 70, width: 300, height: 300)]
        ranking.observe(frames: fast, viewport: viewport, now: 0.41)
        XCTAssertEqual(ranking.rank(candidates: candidates, frames: fast, viewport: viewport, now: 0.6).keys, ["current"])
    }

    func testVisibleAreaOutranksEventOrderAcrossFeedRegions() {
        var ranking = StoryViewportRanking()
        let frames = ["partial": CGRect(x: 0, y: 450, width: 300, height: 300),
                      "full": CGRect(x: 0, y: 50, width: 300, height: 300)]
        ranking.observe(frames: frames, viewport: viewport, now: 0)
        XCTAssertEqual(ranking.rank(candidates: [candidate("partial", group: "discover"), candidate("full")],
            frames: frames, viewport: viewport, now: 1).keys, ["full", "partial"])
    }

    func testThumbnailPriorityPromotesPartialVisibilityWithoutStoryDwellAndDefersDistantCards() {
        let frames = ["partial": CGRect(x: 299, y: 100, width: 120, height: 200),
                      "next": CGRect(x: 420, y: 100, width: 120, height: 200),
                      "distant": CGRect(x: 550, y: 100, width: 120, height: 200)]
        let purposes = StoryViewportImagePriorityPolicy.purposes(frames: frames, viewport: viewport,
            predictedKeys: ["partial", "next"], enabled: true)
        XCTAssertEqual(purposes["partial"], .visible, "A newly exposed card should start immediately, before story preparation dwell")
        XCTAssertEqual(purposes["next"], .next)
        XCTAssertEqual(purposes["distant"], .deferred)
        let scrolled = StoryViewportImagePriorityPolicy.purposes(frames: frames,
            viewport: CGRect(x: 420, y: 0, width: 300, height: 600), predictedKeys: [], enabled: true)
        XCTAssertEqual(scrolled["partial"], .deferred)
        XCTAssertEqual(scrolled["next"], .visible)
    }

    func testInactiveThumbnailViewportRemovesEveryVisibleAndPredictivePriority() {
        let frames = ["shown": CGRect(x: 0, y: 100, width: 120, height: 200),
                      "neighbor": CGRect(x: 420, y: 100, width: 120, height: 200)]
        XCTAssertTrue(StoryViewportImagePriorityPolicy.purposes(frames: frames, viewport: viewport,
            predictedKeys: ["neighbor"], enabled: false).isEmpty,
            "Hidden tabs and a presented viewer must defer feed leases even when their geometry is retained")
        let noGeometry = StoryViewportImagePriorityPolicy.purposes(frames: frames, viewport: .zero,
            predictedKeys: [], enabled: true)
        XCTAssertEqual(noGeometry["shown"], .deferred, "Construction must not stand in for visible geometry")
    }

    func testDirectDeliveryRequiresAdaptiveModeHTTPSAndFreshAuthorization() {
        let now = Date(timeIntervalSince1970: 100)
        let canonical = URL(string: "https://app.example/video.m3u8?selection=exact-v1")!
        let direct = URL(string: "https://provider.example/token/manifest/video.m3u8")!
        func selected(_ adaptive: Bool, seconds: Double, url: URL? = nil) -> URL {
            StoryPlaybackURLPolicy.deliveryURL(canonical: canonical, adaptive: url ?? direct,
                expiresAt: now.addingTimeInterval(seconds), usesAdaptiveStartup: adaptive, now: now)
        }
        XCTAssertEqual(selected(true, seconds: 15), direct)
        XCTAssertEqual(selected(false, seconds: 300), canonical)
        XCTAssertEqual(selected(true, seconds: 14.99), canonical)
        XCTAssertEqual(selected(true, seconds: -1), canonical)
        XCTAssertEqual(selected(true, seconds: 300, url: URL(string: "http://provider.example/video.m3u8")!), canonical)
    }

    func testTouchLeaseRejectsExpiredReplacedAccountAndOtherDestination() {
        let now = Date(timeIntervalSince1970: 100)
        let lease = StoryTouchPreparationLease(storyId: "selected", session: "account-a", now: now)
        XCTAssertTrue(lease.matches(storyId: "selected", session: "account-a", now: now.addingTimeInterval(0.69)))
        XCTAssertFalse(lease.matches(storyId: "selected", session: "account-a", now: now.addingTimeInterval(0.71)))
        XCTAssertFalse(lease.matches(storyId: "selected", session: "account-b", now: now))
        XCTAssertFalse(lease.matches(storyId: "neighbor", session: "account-a", now: now))
        XCTAssertNotEqual(lease.id, StoryTouchPreparationLease(storyId: "selected", session: "account-a", now: now).id)
    }

    func testTouchLaneProtectsVisiblePlaybackCriticalResourcesAndOfflineState() {
        XCTAssertTrue(StoryTouchPreparationLease.isAllowed(connected: true, viewerActive: false, resourceMode: .constrained))
        XCTAssertFalse(StoryTouchPreparationLease.isAllowed(connected: false, viewerActive: false, resourceMode: .standard))
        XCTAssertFalse(StoryTouchPreparationLease.isAllowed(connected: true, viewerActive: true, resourceMode: .standard))
        XCTAssertFalse(StoryTouchPreparationLease.isAllowed(connected: true, viewerActive: false, resourceMode: .critical))
    }

    @MainActor
    func testExpiredDirectPreparedPlayerIsDiscardedBeforeCheckout() async {
        let source = StoryVideoPlaybackSource(identity: "expired", url: URL(string: "https://app.example/video.m3u8")!)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1, playerBuilder: { _ in
            .init(player: player, playbackURL: URL(string: "https://provider.example/expired.m3u8")!,
                  cacheState: "miss", playbackExpiresAt: Date().addingTimeInterval(-1))
        })
        pool.prepare(sources: [source], activeIdentity: nil)
        for _ in 0..<20 { await Task.yield() }
        let prepared = await pool.takePreparedPlayer(for: source, waitUpTo: .milliseconds(10))
        XCTAssertNil(prepared)
        XCTAssertNil(player.currentItem)
        pool.removeAll()
    }

    func testCanonicalIdentitySurvivesDirectTokenRotation() {
        let url = URL(string: "https://app.example/video.m3u8")!
        let first = StoryVideoPlaybackSource(identity: "story:123", url: url,
            adaptiveURL: URL(string: "https://provider.example/token-a.m3u8"), playbackExpiresAt: Date())
        let second = StoryVideoPlaybackSource(identity: "story:123", url: url,
            adaptiveURL: URL(string: "https://provider.example/token-b.m3u8"), playbackExpiresAt: Date().addingTimeInterval(300))
        XCTAssertTrue(first.representsSameMedia(as: second))
        XCTAssertEqual(first.url, second.url)
    }
}

@MainActor
private final class ViewportOwnershipFixtureModel: ObservableObject {
    @Published var activeTab = 0
    @Published var firstImageURL = URL(string: "https://media.invalid/first.jpg")!
    @Published var secondImageURL = URL(string: "https://media.invalid/second.jpg")!
}

private struct ViewportOwnershipFixture: View {
    @ObservedObject var model: ViewportOwnershipFixtureModel
    let onIntent: (Int, UUID, [StoryViewportCandidate]) -> Void
    let onDeactivate: (Int, UUID) -> Void

    var body: some View {
        ZStack {
            ForEach(0..<2, id: \.self) { tab in
                let key = "tab-\(tab)"
                VStack {
                    Color.clear.frame(height: 140).storyViewportCandidate(key)
                    Spacer()
                }
                .frame(width: 240, height: 400)
                .storyViewportPreheating(enabled: model.activeTab == tab,
                    candidates: [StoryViewportCandidate(key: key, storyId: key, group: key,
                        imageURL: tab == 0 ? model.firstImageURL : model.secondImageURL)]) { owner, candidates, _, _ in
                    onIntent(tab, owner, candidates)
                } onDeactivate: { owner in
                    onDeactivate(tab, owner)
                }
                .opacity(model.activeTab == tab ? 1 : 0)
            }
        }
    }
}
