import Foundation
import UIKit
import XCTest
@testable import UBEYE

@MainActor
final class FeedRefreshLatencyTests: XCTestCase {
    func testRefreshCommitsWhileItsVisibleThumbnailIsStillLoading() async throws {
        let fixture = FeedRefreshFixture()
        defer { fixture.close() }
        let fresh = try feed("fresh", poster: "slow")
        let imageURL = try XCTUnwrap(fresh.followingStories.first?.cardThumbnailUrl)
        let images = FeedRefreshRequestGate()
        let data = try JSONEncoder().encode(fresh)
        FeedRefreshURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { loader.finish(status: 200, body: data) }
            else if request.url?.path.hasPrefix("/posters/") == true { images.add(loader) }
            else { loader.finish(status: 404) }
        }
        fixture.store.feed = try feed("previous")
        let pendingImage = Task { await MediaImageCache.shared.loadImage(for: imageURL) }
        defer { images.finishAll(status: 403); pendingImage.cancel() }
        try await waitUntil { images.count > 0 }

        await fixture.store.load(api: fixture.api, mediaEngine: fixture.engine, useDiskCache: false)

        XCTAssertEqual(fixture.store.feed?.session.displayName, "fresh",
            "A completed metadata refresh must publish while image bytes remain blocked")
        XCTAssertEqual(fixture.store.feed?.followingStories.first?.id, "card")
        XCTAssertNil(MediaImageCache.shared.cachedImage(for: imageURL))
        XCTAssertFalse(fixture.store.isLoading)
        images.finishAll(status: 403)
        let image = await pendingImage.value
        XCTAssertNil(image)
        XCTAssertEqual(fixture.store.feed?.session.displayName, "fresh")
    }

    func testFailedVisibleThumbnailCannotKeepThePreviousFeedOnScreen() async throws {
        let fixture = FeedRefreshFixture()
        defer { fixture.close() }
        let fresh = try feed("fresh-after-image-failure", poster: "failed")
        let imageURL = try XCTUnwrap(fresh.followingStories.first?.cardThumbnailUrl)
        let data = try JSONEncoder().encode(fresh)
        FeedRefreshURLProtocol.handler = { request, loader in
            loader.finish(status: request.url?.path == "/api/mobile/feed" ? 200 : 403,
                body: request.url?.path == "/api/mobile/feed" ? data : Data())
        }
        let image = await MediaImageCache.shared.loadImage(for: imageURL)
        XCTAssertNil(image, "The image fixture is deliberately unavailable")
        fixture.store.feed = try feed("previous")

        await fixture.store.load(api: fixture.api, mediaEngine: fixture.engine, useDiskCache: false)

        XCTAssertEqual(fixture.store.feed?.session.displayName, "fresh-after-image-failure")
        XCTAssertNil(fixture.store.refreshError)
        XCTAssertNil(MediaImageCache.shared.cachedImage(for: imageURL))
    }

    func testOlderRefreshResponseCannotOverwriteANewerAcceptedFeed() async throws {
        try await verifySupersededRefresh(changesAccount: false)
    }

    func testAccountSwitchClearsPreviousPresentationAndRejectsItsLateResponse() async throws {
        try await verifySupersededRefresh(changesAccount: true)
    }

    func testImmediateRefreshStillFiltersLocallyDeletedStories() async throws {
        let fixture = FeedRefreshFixture()
        defer { fixture.close() }
        let defaults = UserDefaults(suiteName: "feed-refresh-deletions-\(UUID())")!
        let deletions = StoryDeletionStore(api: fixture.api, defaults: defaults, undoInterval: 60, deleteRequest: { _ in })
        fixture.api.storyDeletions = deletions
        deletions.activate()
        fixture.store.observeDeletions(deletions)
        fixture.store.feed = try feed("previous", poster: "deleted")
        XCTAssertTrue(deletions.begin("card"))
        let data = try JSONEncoder().encode(feed("fresh", poster: "deleted"))
        FeedRefreshURLProtocol.handler = { request, loader in
            loader.finish(status: request.url?.path == "/api/mobile/feed" ? 200 : 404,
                body: request.url?.path == "/api/mobile/feed" ? data : Data())
        }

        await fixture.store.load(api: fixture.api, mediaEngine: fixture.engine, useDiskCache: false)

        XCTAssertEqual(fixture.store.feed?.session.displayName, "fresh")
        XCTAssertEqual(fixture.store.feed?.followingStories.count, 0,
            "Publishing metadata immediately must not resurrect a deletion tombstone")
        XCTAssertTrue(deletions.undo("card"))
        XCTAssertEqual(fixture.store.feed?.followingStories.map(\.id), ["card"])
    }

    func testImageGenerationNeverPairsRetainedPixelsWithReplacementOverlays() async throws {
        let loader = StableImageLoader()
        let oldURL = URL(string: "https://feed-refresh-test.invalid/posters/old.jpg")!
        let newURL = URL(string: "https://feed-refresh-test.invalid/posters/new.jpg")!
        let oldImage = UIImage(), newImage = UIImage()
        await loader.load(url: oldURL, retryDelays: []) { _ in oldImage }
        XCTAssertTrue(loader.image(for: oldURL) === oldImage, "An unchanged card keeps its rendered image")
        XCTAssertNil(loader.image(for: newURL), "The refreshed SwiftUI body must not draw old pixels beneath its new overlays")
        var completion: CheckedContinuation<UIImage?, Never>?
        let replacing = Task { await loader.load(url: newURL, retryDelays: []) { _ in
            await withCheckedContinuation { completion = $0 }
        } }
        try await waitUntil { completion != nil }
        XCTAssertNil(loader.image(for: newURL))
        completion?.resume(returning: newImage)
        await replacing.value
        XCTAssertTrue(loader.image(for: newURL) === newImage)
        XCTAssertNil(loader.image(for: oldURL))
    }

    private func verifySupersededRefresh(changesAccount: Bool) async throws {
        let fixture = FeedRefreshFixture()
        defer { fixture.close() }
        let secondAPI = APIClient(session: fixture.session)
        let previousBaseURL = secondAPI.baseURLString
        secondAPI.baseURLString = fixture.api.baseURLString
        secondAPI.authToken = changesAccount ? "other-\(UUID())" : fixture.api.authToken
        defer { secondAPI.authToken = nil; secondAPI.baseURLString = previousBaseURL }
        let requests = FeedRefreshRequestGate()
        FeedRefreshURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { requests.add(loader) }
            else { loader.finish(status: 404) }
        }
        fixture.store.feed = try feed("previous")
        let oldLoad = Task { await fixture.store.load(api: fixture.api, mediaEngine: fixture.engine, useDiskCache: false) }
        try await waitUntil { requests.count == 1 }
        let newLoad = Task { await fixture.store.load(api: secondAPI, mediaEngine: fixture.engine, useDiskCache: false) }
        try await waitUntil { requests.count == 2 }
        if changesAccount { XCTAssertNil(fixture.store.feed, "Do not retain the previous account while its replacement loads") }
        requests.at(1)?.finish(status: 200, body: try JSONEncoder().encode(feed("newer")))
        await newLoad.value
        XCTAssertEqual(fixture.store.feed?.session.displayName, "newer")
        requests.at(0)?.finish(status: 200, body: try JSONEncoder().encode(feed("older")))
        await oldLoad.value
        XCTAssertEqual(fixture.store.feed?.session.displayName, "newer")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for deterministic feed fixture")
    }

    private func feed(_ name: String, poster: String? = nil) throws -> MobileFeedResponse {
        let cards: [[String: Any]] = poster.map { value in [[
            "id": "card", "creator": "Creator", "handle": "creator", "assetKind": "image",
            "mediaUrl": "https://feed-refresh-test.invalid/posters/\(value).jpg",
            "thumbnailUrl": "https://feed-refresh-test.invalid/posters/\(value).jpg",
            "title": "\(name) overlay"
        ]] } ?? []
        return try JSONDecoder().decode(MobileFeedResponse.self, from: JSONSerialization.data(withJSONObject: [
            "ok": true, "session": ["displayName": name, "handle": "viewer"],
            "followingProfiles": [], "followingStories": cards, "followingTimelineStories": [],
            "discoverTiles": [], "suggestedAccounts": [],
            "myStory": ["owner": ["id": "owner", "name": "Owner", "handle": "owner"],
                        "hasActiveStory": false, "liveCount": 0, "items": []]
        ]))
    }
}

@MainActor
private final class FeedRefreshFixture {
    let api: APIClient
    let session: URLSession
    let store = FeedStore(readCachedFeed: { _ in nil })
    let engine = MediaEngine(storyVideoPlaybackPool: StoryVideoPlaybackPool(maxPreparedPlayers: 0) { _ in nil })
    private let previousBaseURL: String

    init() {
        URLProtocol.registerClass(FeedRefreshURLProtocol.self)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedRefreshURLProtocol.self]
        session = URLSession(configuration: configuration)
        api = APIClient(session: session)
        previousBaseURL = api.baseURLString
        api.baseURLString = "https://feed-refresh-test.invalid"
        api.authToken = "feed-refresh-\(UUID())"
    }

    func close() {
        engine.removeAll()
        MediaImageCache.shared.removeAll()
        api.authToken = nil
        api.baseURLString = previousBaseURL
        session.invalidateAndCancel()
        FeedRefreshURLProtocol.handler = nil
        URLProtocol.unregisterClass(FeedRefreshURLProtocol.self)
    }
}

private final class FeedRefreshRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var loaders: [FeedRefreshURLProtocol] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return loaders.count }
    func add(_ loader: FeedRefreshURLProtocol) { lock.lock(); loaders.append(loader); lock.unlock() }
    func at(_ index: Int) -> FeedRefreshURLProtocol? {
        lock.lock(); defer { lock.unlock() }
        return loaders.indices.contains(index) ? loaders[index] : nil
    }
    func finishAll(status: Int) {
        lock.lock(); let values = loaders; lock.unlock()
        values.forEach { $0.finish(status: status) }
    }
}

private final class FeedRefreshURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerLock = NSLock()
    private static var storedHandler: ((URLRequest, FeedRefreshURLProtocol) -> Void)?
    static var handler: ((URLRequest, FeedRefreshURLProtocol) -> Void)? {
        get { handlerLock.lock(); defer { handlerLock.unlock() }; return storedHandler }
        set { handlerLock.lock(); storedHandler = newValue; handlerLock.unlock() }
    }
    private let lock = NSLock()
    private var finished = false
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "feed-refresh-test.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { finish(status: 500); return }
        handler(request, self)
    }
    override func stopLoading() { lock.lock(); finished = true; lock.unlock() }
    func finish(status: Int, body: Data = Data()) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
