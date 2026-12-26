import AVKit
import XCTest
@testable import UBEYE

final class StoryPreviewHydrationTests: XCTestCase {
    @MainActor
    func testPreviewDisplaysBeforeFullResponseAndHydratesWithoutChangingPlaybackIdentity() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let gate = PreviewResponseGate()
        PreviewURLProtocol.handler = { _, loader in gate.set(loader) }
        let engine = makeEngine()
        defer { engine.removeAll() }
        let store = StoryStackStore()
        let load = Task { await store.load(storyId: "selected", api: api, mediaEngine: engine) }
        defer { load.cancel(); gate.cancel() }
        try await waitForRequest(gate)
        XCTAssertTrue(store.isPreviewStack)
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.stack?.items.map(\.id), ["first"])
        XCTAssertNil(api.memoryCachedStoryStack(storyId: "selected"), "A partial descriptor must not become the full-stack cache")
        let identity = store.stack?.items.first?.playbackIdentity
        store.replyText = "Preserve this draft"
        gate.finish(status: 200, body: Self.stackData)
        await load.value
        XCTAssertFalse(store.isPreviewStack)
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.stack?.items.map(\.id), ["first", "second"])
        XCTAssertEqual(store.stack?.items.first?.playbackIdentity, identity)
        XCTAssertEqual(store.replyText, "Preserve this draft")
        XCTAssertEqual(api.memoryCachedStoryStack(storyId: "selected")?.story.items.count, 2)
        store.replyText = ""
    }

    @MainActor
    func testFullMemoryCacheTakesPrecedenceOverOpeningDescriptor() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 200, body: Self.stackData) }
        _ = try await api.storyStack(storyId: "selected")
        let gate = PreviewResponseGate()
        PreviewURLProtocol.handler = { _, loader in gate.set(loader) }
        let engine = makeEngine()
        defer { engine.removeAll() }
        let store = StoryStackStore()
        let load = Task { await store.load(storyId: "selected", api: api, mediaEngine: engine) }
        defer { load.cancel(); gate.cancel() }
        try await waitForRequest(gate)
        XCTAssertFalse(store.isPreviewStack)
        XCTAssertEqual(store.stack?.items.count, 2)
        gate.finish(status: 200, body: Self.stackData)
        await load.value
    }

    @MainActor
    func testFailedHydrationRemainsPartialAndCanRetry() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let engine = makeEngine()
        defer { engine.removeAll() }
        let store = StoryStackStore()
        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 400, body: Data("{\"error\":\"Try again\"}".utf8)) }
        await store.load(storyId: "selected", api: api, mediaEngine: engine)
        XCTAssertTrue(store.isPreviewStack, "Failure must not declare the preview the final stack")
        XCTAssertFalse(store.isLoading)
        XCTAssertNotNil(store.error)
        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 200, body: Self.stackData) }
        await store.load(storyId: "selected", api: api, mediaEngine: engine)
        XCTAssertFalse(store.isPreviewStack)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.stack?.items.count, 2)
    }

    @MainActor
    func testFreshAuthorizationFailureDiscardsPreview() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let engine = makeEngine()
        defer { engine.removeAll() }
        let store = StoryStackStore()
        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 403, body: Data("{\"error\":\"Unavailable\"}".utf8)) }
        await store.load(storyId: "selected", api: api, mediaEngine: engine)
        XCTAssertNil(store.stack)
        XCTAssertFalse(store.isPreviewStack)
        XCTAssertNotNil(store.error)
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "selected"))
    }

    @MainActor
    func testMissingAndExpiredResponsesDiscardFullCachesAndRequestFeedRefresh() async throws {
        for status in [404, 410] {
            let (api, session) = try await makeAPI()
            defer { api.authToken = nil; session.invalidateAndCancel() }
            let engine = makeEngine()
            defer { engine.removeAll() }
            PreviewURLProtocol.handler = { _, loader in loader.finish(status: 200, body: Self.stackData) }
            _ = try await api.storyStack(storyId: "selected")
            XCTAssertNotNil(api.memoryCachedStoryStack(storyId: "selected"))
            XCTAssertNotNil(api.memoryCachedMobileFeed)
            let refreshed = expectation(forNotification: .storyAvailabilityDidChange, object: "selected")
            PreviewURLProtocol.handler = { _, loader in
                loader.finish(status: status, body: Data(#"{"error":"Story not found."}"#.utf8))
            }

            let store = StoryStackStore()
            await store.load(storyId: "selected", api: api, mediaEngine: engine)

            XCTAssertNil(store.stack, "A full cache must not keep a missing story on screen")
            XCTAssertFalse(store.isLoading)
            XCTAssertFalse(store.isPreviewStack)
            XCTAssertTrue(store.isStoryUnavailable)
            XCTAssertEqual(store.loadErrorStatusCode, status)
            XCTAssertNil(api.memoryCachedStoryStack(storyId: "selected"))
            XCTAssertNil(api.initialPlaybackDescriptor(storyId: "selected"))
            XCTAssertNil(api.memoryCachedMobileFeed)
            await fulfillment(of: [refreshed], timeout: 1)
        }
    }

    @MainActor
    func testMissingStoryWithoutCacheAndSuccessfulRetryResetUnavailableState() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let engine = makeEngine()
        defer { engine.removeAll() }
        PreviewURLProtocol.handler = { _, loader in
            loader.finish(status: 404, body: Data(#"{"error":"Story not found."}"#.utf8))
        }
        let store = StoryStackStore()
        await store.load(storyId: "missing", api: api, mediaEngine: engine)
        XCTAssertNil(store.stack)
        XCTAssertTrue(store.isStoryUnavailable)
        XCTAssertEqual(store.error, "Story not found.")

        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 200, body: Self.stackData) }
        await store.load(storyId: "missing", api: api, mediaEngine: engine)
        XCTAssertFalse(store.isStoryUnavailable)
        XCTAssertNil(store.loadErrorStatusCode)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.stack?.items.count, 2)
    }

    @MainActor
    func testRecoverableRequestFailureKeepsFullCachedStory() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let engine = makeEngine()
        defer { engine.removeAll() }
        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 200, body: Self.stackData) }
        _ = try await api.storyStack(storyId: "selected")
        PreviewURLProtocol.handler = { _, loader in
            loader.finish(status: 400, body: Data(#"{"error":"Try again"}"#.utf8))
        }
        let store = StoryStackStore()
        await store.load(storyId: "selected", api: api, mediaEngine: engine)
        XCTAssertEqual(store.stack?.items.count, 2)
        XCTAssertFalse(store.isStoryUnavailable)
        XCTAssertEqual(store.error, "Try again")
    }

    @MainActor
    func testAllSixFeedDescriptorsAreAvailableWithoutBecomingFullStacks() async throws {
        let ids = ["selected", "feed-2", "feed-3", "feed-4", "feed-5", "feed-6"]
        let (api, session) = try await makeAPI(descriptorIds: ids)
        defer { api.authToken = nil; session.invalidateAndCancel() }
        for id in ids {
            XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: id))
            XCTAssertNil(api.memoryCachedStoryStack(storyId: id))
        }
    }

    @MainActor
    func testCompactPaginationRetainsRecentValidDescriptorsWithABoundedCache() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        for page in 1...5 {
            let ids = (0..<6).map { "page-\(page)-\($0)" }
            let body = try Self.pageData(ids: ids)
            PreviewURLProtocol.handler = { request, loader in
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(query?.first(where: { $0.name == "startup" })?.value, "compact-v1")
                loader.finish(status: 200, body: body)
            }
            _ = try await api.mobileFeedPage(cursor: "page-\(page)")
            for id in ids { XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: id)) }
        }
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "selected"))
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "page-1-0"))
        XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: "page-2-0"))
        XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: "page-5-5"))
        XCTAssertNil(api.memoryCachedStoryStack(storyId: "page-5-5"))
    }

    @MainActor
    func testPaginationRejectsExpiredAndOtherViewerDescriptors() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let body = try JSONSerialization.data(withJSONObject: ["ok": true, "followingTimelineStories": [],
            "initialPlaybackDescriptors": [Self.descriptor("foreign", viewer: "other-account"),
                Self.descriptor("expired", expiry: Date().addingTimeInterval(-60)), Self.descriptor("valid")]])
        PreviewURLProtocol.handler = { _, loader in loader.finish(status: 200, body: body) }
        _ = try await api.mobileFeedPage(cursor: "page")
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "foreign"))
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "expired"))
        XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: "valid"))
        XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: "selected"))
    }

    @MainActor
    func testPaginationFinishingAfterAccountChangeCannotRestoreOldDescriptors() async throws {
        let (api, session) = try await makeAPI()
        defer { api.authToken = nil; session.invalidateAndCancel() }
        let gate = PreviewResponseGate()
        PreviewURLProtocol.handler = { _, loader in gate.set(loader) }
        let pending = Task { try await api.mobileFeedPage(cursor: "old-account-page") }
        defer { pending.cancel(); gate.cancel() }
        try await waitForRequest(gate)
        api.accountIdentifier = "another-viewer"
        api.authToken = "another-token"
        gate.finish(status: 200, body: try Self.pageData(ids: ["old-account-story"]))
        do {
            _ = try await pending.value
            XCTFail("The old account page must not be applied")
        } catch {}
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "old-account-story"))
        XCTAssertNil(api.initialPlaybackDescriptor(storyId: "selected"))
    }

    private static func descriptor(_ id: String, viewer: String = "viewer", expiry: Date = Date().addingTimeInterval(600)) -> [String: Any] {
        ["viewerId": viewer, "stackId": id, "owner": ["id": id == "selected" ? "creator" : "creator-\(id)", "name": "Creator", "handle": "creator"],
         "expiresAt": ISO8601DateFormatter().string(from: expiry), "item": item(id == "selected" ? "first" : "\(id)-first")]
    }

    private static func pageData(ids: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "followingTimelineStories": [],
            "initialPlaybackDescriptors": ids.map { descriptor($0) }, "mediaConfig": PreviewMediaFixture.media])
    }

    @MainActor
    private func makeAPI(descriptorIds: [String] = ["selected"]) async throws -> (APIClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PreviewURLProtocol.self]
        configuration.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: configuration)
        let api = APIClient(session: session)
        api.authToken = "preview-\(UUID())"
        api.accountIdentifier = "viewer"
        let feed: [String: Any] = ["ok": true, "session": ["displayName": "Viewer", "handle": "viewer"],
            "followingProfiles": [], "followingStories": [], "followingTimelineStories": [],
            "discoverTiles": [], "suggestedAccounts": [],
            "myStory": ["owner": ["id": "viewer", "name": "Viewer", "handle": "viewer"], "hasActiveStory": false, "liveCount": 0, "items": []],
            "initialPlaybackDescriptors": descriptorIds.map { Self.descriptor($0) }, "mediaConfig": PreviewMediaFixture.media]
        let feedData = try JSONSerialization.data(withJSONObject: feed)
        PreviewURLProtocol.handler = { request, loader in
            loader.finish(status: request.url?.path == "/api/mobile/feed" ? 200 : 404, body: feedData)
        }
        _ = try await api.mobileFeed(forceRefresh: true)
        XCTAssertNotNil(api.initialPlaybackDescriptor(storyId: "selected"))
        return (api, session)
    }

    @MainActor
    private func makeEngine() -> MediaEngine {
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1) { url in
            .init(player: AVPlayer(), playbackURL: url, cacheState: "test")
        }
        return MediaEngine(storyVideoPlaybackPool: pool)
    }

    private func waitForRequest(_ gate: PreviewResponseGate) async throws {
        for _ in 0..<200 where !gate.hasRequest { try await Task.sleep(for: .milliseconds(5)) }
        guard gate.hasRequest else {
            XCTFail("The expected mocked request never started")
            throw URLError(.timedOut)
        }
    }

    private static func item(_ id: String) -> [String: Any] {
        ["id": id, "assetKind": "video", "mediaUrl": "https://media.invalid/\(id).m3u8",
         "processingStatus": "ready", "title": "", "postedAt": "now", "durationSeconds": 8]
    }
    private static var stackData: Data {
        try! JSONSerialization.data(withJSONObject: ["ok": true, "story": ["id": "selected", "creatorId": "creator",
            "creator": "Creator", "handle": "creator", "items": [item("first"), item("second")]]])
    }

    override func tearDown() { PreviewURLProtocol.handler = nil; super.tearDown() }
}

private final class PreviewResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var loader: PreviewURLProtocol?
    var hasRequest: Bool { lock.lock(); defer { lock.unlock() }; return loader != nil }
    func set(_ value: PreviewURLProtocol) {
        lock.lock()
        let duplicate = loader != nil
        if !duplicate { loader = value }
        lock.unlock()
        if duplicate {
            XCTFail("Only one expected request may wait on this gate")
            value.fail(URLError(.badServerResponse))
        }
    }
    func cancel() {
        lock.lock(); let current = loader; loader = nil; lock.unlock()
        current?.fail(URLError(.cancelled))
    }
    func finish(status: Int, body: Data) {
        lock.lock(); let current = loader; loader = nil; lock.unlock()
        current?.finish(status: status, body: body)
    }
}
private final class PreviewURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest, PreviewURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private let lock = NSLock()
    private var completed = false
    override func startLoading() {
        switch request.url?.path {
        case "/api/mobile/media-config":
            finish(status: 200, body: PreviewMediaFixture.response)
        case "/api/mobile/performance-events":
            finish(status: 200, body: Data(#"{"ok":true}"#.utf8))
        default:
            guard let handler = Self.handler else {
                fail(URLError(.resourceUnavailable))
                return
            }
            handler(request, self)
        }
    }
    override func stopLoading() { lock.lock(); completed = true; lock.unlock() }
    private func beginCompletion() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }
    func fail(_ error: Error) {
        guard beginCompletion() else { return }
        client?.urlProtocol(self, didFailWithError: error)
    }
    func finish(status: Int, body: Data) {
        guard beginCompletion() else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

// All configuration requests terminate inside the mock; hydration gates only
// control the feed/stack request under test, never background policy refreshes.
private enum PreviewMediaFixture {
    static let media: [String: Any] = [
        "version": "preview-test", "startupMode": "adaptive", "imageDerivativeUploadEnabled": true,
        "qoeAccessLogSampleRate": 0, "uploadChunkBytes": 52_428_800, "mediaFileCacheMaxBytes": 1_073_741_824,
        "imagePreheatLimit": ["constrained": 2, "standard": 4],
        "stackPreheatLimit": ["constrained": 2, "standard": 2],
        "preparedPlayerLimit": ["constrained": 1, "standard": 3],
        "persistentVideoPreheatLimit": ["constrained": 0, "standard": 1],
        "offlineHLSPreheatLimit": ["constrained": 0, "standard": 0], "offlineHLSCacheMaxAssets": 2,
        "startupStreamingPeakBitRate": ["constrained": 3_000_000, "standard": 8_000_000],
        "startupStreamingMaximumResolution": [
            "constrained": ["width": 720, "height": 1280], "standard": ["width": 1080, "height": 1920]]
    ]
    static var response: Data { try! JSONSerialization.data(withJSONObject: ["ok": true, "media": media]) }
}
