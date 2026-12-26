import Foundation
import XCTest
@testable import UBEYE

final class MediaStartupConfigTests: XCTestCase {
    @MainActor private var fixtures: [ConfigFixture] = []

    func testColdFallbackKeepsAdaptiveLadderAndExistingQualityPreferences() {
        let suite = "media-startup-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = MediaControlConfig(defaults: defaults)
        XCTAssertTrue(config.usesAdaptiveStartup)
        XCTAssertEqual(config.startupExperiment, "adaptive-fallback")
        XCTAssertEqual(config.startupStreamingPeakBitRate(isLimited: false), 8_000_000)
        XCTAssertEqual(config.startupStreamingMaximumResolution(isLimited: false).width, 1080)
        let source = URL(string: "https://media.invalid/api/story-media/cloudflare-stream/a/video.m3u8?token=signed&selection=exact-v1")!
        let selected = MediaPlaybackQuality.startupPlaybackURL(for: source, policy: .init(
            usesAdaptiveStartup: config.usesAdaptiveStartup, isRestricted: false, preparedPeakBitRate: 8_000_000))
        XCTAssertEqual(selected, source)
        XCTAssertNil(ExactVideoQualityPolicy.target(in: selected))
    }

    func testLastKnownConfigIsScopedBoundedAndExpiresWithoutExtendingOnReads() throws {
        let suite = "media-startup-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let original = scope()
        let config = MediaControlConfig(defaults: defaults, now: { now })
        config.activate(scope: original)
        XCTAssertTrue(config.apply(try Self.media(mode: "focused"), for: original))
        let restored = MediaControlConfig(defaults: defaults, now: { now })
        restored.activate(scope: original)
        XCTAssertFalse(restored.usesAdaptiveStartup)
        for changed in [scope(origin: "https://another.invalid"), scope(account: "another-account"),
                        scope(build: "472"), scope(device: "another-device")] {
            restored.activate(scope: changed)
            XCTAssertTrue(restored.usesAdaptiveStartup)
            XCTAssertFalse(restored.apply(try Self.media(mode: "focused"), for: original))
        }
        restored.activate(scope: original)
        XCTAssertFalse(restored.usesAdaptiveStartup)
        let stored = defaults.persistentDomain(forName: suite) ?? [:]
        XCTAssertEqual(stored.count, 1)
        let bytes = try XCTUnwrap(stored.values.first as? Data)
        XCTAssertLessThan(bytes.count, 32 * 1024)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private-account"))
        now.addTimeInterval(MediaControlConfig.maximumAge + 1)
        XCTAssertTrue(restored.usesAdaptiveStartup, "Reading a config never renews its freshness")
        let expired = MediaControlConfig(defaults: defaults, now: { now })
        expired.activate(scope: original)
        XCTAssertTrue(expired.usesAdaptiveStartup)
    }

    @MainActor
    func testFeedAppliesPolicyBeforeReturningAndDoesNotFetchSeparateConfig() async throws {
        let fixture = makeFixture()
        let feed = try Self.feed(mode: "focused")
        let requests = ConfigRequests()
        StartupConfigURLProtocol.handler = { request, loader in
            requests.add(request)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-UBEYE-App-Build"), "471")
            loader.finish(status: 200, body: feed)
        }
        let response = try await fixture.api.mobileFeed()
        XCTAssertEqual(response.mediaConfig?.startupMode, "focused")
        XCTAssertFalse(fixture.config.usesAdaptiveStartup, "An explicit server rollback wins before feed consumers prepare players")
        await fixture.api.refreshMediaConfigIfNeeded()
        XCTAssertEqual(requests.count, 1, "Feed policy starts the success cooldown without a second request")
    }

    @MainActor
    func testPaginationAlsoAppliesOptionalFeedPolicy() async throws {
        let fixture = makeFixture()
        let media = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.media(mode: "focused")))
        let page = try JSONSerialization.data(withJSONObject: ["ok": true, "followingTimelineStories": [], "mediaConfig": media])
        StartupConfigURLProtocol.handler = { _, loader in loader.finish(status: 200, body: page) }
        let result = try await fixture.api.mobileFeedPage(cursor: "page-two")
        XCTAssertEqual(result.mediaConfig?.startupMode, "focused")
        XCTAssertFalse(fixture.config.usesAdaptiveStartup)
    }

    @MainActor
    func testLegacyFeedReturnsImmediatelyWhileConfigRefreshIsPending() async throws {
        let fixture = makeFixture()
        let legacy = try Self.feed(mode: nil)
        let gate = ConfigResponseGate()
        StartupConfigURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { loader.finish(status: 200, body: legacy) }
            else { gate.add(loader) }
        }
        let result = try await fixture.api.mobileFeed()
        XCTAssertNil(result.mediaConfig)
        XCTAssertTrue(fixture.config.usesAdaptiveStartup)
        try await waitUntil { gate.count == 1 }
        gate.finish(status: 200, body: try Self.configResponse(mode: "focused"))
        try await waitUntil { !fixture.config.usesAdaptiveStartup }
    }

    @MainActor
    func testConcurrentRefreshCoalescesAndFailureRetriesPromptly() async throws {
        let fixture = makeFixture()
        let gate = ConfigResponseGate(), requests = ConfigRequests()
        let recovered = try Self.configResponse(mode: "focused")
        StartupConfigURLProtocol.handler = { request, loader in
            let count = requests.add(request)
            if count == 1 { gate.add(loader) }
            else { loader.finish(status: 200, body: recovered) }
        }
        let tasks = (0..<12).map { _ in Task { await fixture.api.refreshMediaConfigIfNeeded() } }
        try await waitUntil { gate.count == 1 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(requests.count, 1)
        gate.finish(status: 503)
        for task in tasks { await task.value }
        XCTAssertTrue(fixture.config.usesAdaptiveStartup)
        await fixture.api.refreshMediaConfigIfNeeded()
        XCTAssertEqual(requests.count, 1, "Failure backoff prevents a request stampede")
        try await waitUntil(timeout: 3) { requests.count == 2 && !fixture.config.usesAdaptiveStartup }
        await fixture.api.refreshMediaConfigIfNeeded()
        XCTAssertEqual(requests.count, 2, "Only success starts the five-minute cooldown")
    }

    @MainActor
    func testFreshFeedPolicySupersedesAnOlderSeparateRefresh() async throws {
        let fixture = makeFixture()
        let gate = ConfigResponseGate()
        let feed = try Self.feed(mode: "adaptive")
        StartupConfigURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { loader.finish(status: 200, body: feed) }
            else { gate.add(loader) }
        }
        let refresh = Task { await fixture.api.refreshMediaConfigIfNeeded() }
        try await waitUntil { gate.count == 1 }
        _ = try await fixture.api.mobileFeed()
        gate.finish(status: 200, body: try Self.configResponse(mode: "focused"))
        await refresh.value
        XCTAssertTrue(fixture.config.usesAdaptiveStartup)
        XCTAssertEqual(fixture.config.startupExperiment, "adaptive-test")
    }

    @MainActor
    func testNewerRefreshPolicyWinsOverSlowFeed() async throws {
        let fixture = makeFixture()
        let gate = ConfigResponseGate()
        let rollback = try Self.configResponse(mode: "focused")
        StartupConfigURLProtocol.handler = { request, loader in
            if request.url?.path == "/api/mobile/feed" { gate.add(loader) }
            else { loader.finish(status: 200, body: rollback) }
        }
        let feed = Task { try await fixture.api.mobileFeed() }
        try await waitUntil { gate.count == 1 }
        await fixture.api.refreshMediaConfigIfNeeded(force: true)
        XCTAssertFalse(fixture.config.usesAdaptiveStartup)
        gate.finish(status: 200, body: try Self.feed(mode: "adaptive"))
        _ = try await feed.value
        XCTAssertFalse(fixture.config.usesAdaptiveStartup, "A feed started before the accepted rollback must not overwrite it")
    }

    @MainActor
    func testReturningToSameAccountCannotApplyAnOldInFlightFeed() async throws {
        let fixture = makeFixture()
        let originalToken = fixture.api.authToken
        let gate = ConfigResponseGate()
        StartupConfigURLProtocol.handler = { _, loader in gate.add(loader) }
        let old = Task { try await fixture.api.mobileFeed() }
        try await waitUntil { gate.count == 1 }
        fixture.api.authToken = "different-account"
        fixture.api.authToken = originalToken
        gate.finish(status: 200, body: try Self.feed(mode: "focused"))
        do { _ = try await old.value; XCTFail("An old account generation must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertTrue(fixture.config.usesAdaptiveStartup)
    }

    @MainActor
    func testAccountAndOriginChangesRejectOldResponsesAndResetCooldown() async throws {
        let originKey = "ubeye.ios.apiBaseUrl"
        let storedOrigin = UserDefaults.standard.object(forKey: originKey)
        defer {
            if let storedOrigin { UserDefaults.standard.set(storedOrigin, forKey: originKey) }
            else { UserDefaults.standard.removeObject(forKey: originKey) }
        }
        for changeOrigin in [false, true] {
            let fixture = makeFixture()
            let gate = ConfigResponseGate(), requests = ConfigRequests()
            let current = try Self.configResponse(mode: "adaptive")
            StartupConfigURLProtocol.handler = { request, loader in
                if requests.add(request) == 1 { gate.add(loader) }
                else { loader.finish(status: 200, body: current) }
            }
            let old = Task { await fixture.api.refreshMediaConfigIfNeeded() }
            try await waitUntil { gate.count == 1 }
            if changeOrigin { fixture.api.baseURLString = "https://other-\(UUID()).invalid" }
            else { fixture.api.accountIdentifier = "new-account"; fixture.api.authToken = "new-token" }
            await fixture.api.refreshMediaConfigIfNeeded()
            gate.finish(status: 200, body: try Self.configResponse(mode: "focused"))
            await old.value
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(fixture.config.usesAdaptiveStartup)
            XCTAssertEqual(fixture.config.startupExperiment, "adaptive-test")
        }
    }

    @MainActor
    func testColdDiskFeedUsesScopedLastKnownConfigAndNeverRevivesExpiredPolicy() async throws {
        var now = Date()
        let fixture = makeFixture(now: { now })
        let feed = try Self.feed(mode: "focused")
        StartupConfigURLProtocol.handler = { _, loader in loader.finish(status: 200, body: feed) }
        _ = try await fixture.api.mobileFeed()
        var cached: MobileFeedResponse?
        for _ in 0..<100 {
            cached = await fixture.api.cachedMobileFeed(allowExpired: true)
            if cached != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(cached)
        let restoredConfig = MediaControlConfig(defaults: fixture.defaults, now: { now })
        let restored = APIClient(session: fixture.session, mediaControlConfig: restoredConfig,
            mediaConfigBuild: "471", responseCache: fixture.cache)
        restored.authToken = fixture.api.authToken
        defer { restored.authToken = nil }
        XCTAssertFalse(restoredConfig.usesAdaptiveStartup, "Policy must restore synchronously before cached metadata is exposed")
        let disk = await restored.cachedMobileFeed(allowExpired: true)
        XCTAssertEqual(disk?.mediaConfig?.startupMode, "focused")
        now.addTimeInterval(MediaControlConfig.maximumAge + 1)
        _ = await restored.cachedMobileFeed(allowExpired: true)
        XCTAssertTrue(restoredConfig.usesAdaptiveStartup, "An old embedded feed policy must not reset its own age")
        let newBuildConfig = MediaControlConfig(defaults: fixture.defaults)
        let newBuild = APIClient(session: fixture.session, mediaControlConfig: newBuildConfig,
            mediaConfigBuild: "472", responseCache: fixture.cache)
        newBuild.authToken = fixture.api.authToken
        defer { newBuild.authToken = nil }
        let olderBuildFeed = await newBuild.cachedMobileFeed(allowExpired: true)
        XCTAssertNotNil(olderBuildFeed)
        XCTAssertTrue(newBuildConfig.usesAdaptiveStartup, "A feed cached by another build cannot select its old rollout")
    }

    private func scope(origin: String = "https://one.invalid", account: String = "private-account",
                       build: String = "471", device: String = "device") -> MediaControlConfig.Scope {
        .init(origin: origin, account: account, build: build, deviceID: device)
    }

    @MainActor
    private func makeFixture(now: @escaping () -> Date = Date.init) -> ConfigFixture {
        let suite = "media-startup-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let config = MediaControlConfig(defaults: defaults, now: now)
        let setup = URLSessionConfiguration.ephemeral
        setup.protocolClasses = [StartupConfigURLProtocol.self]
        let session = URLSession(configuration: setup)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let cache = MobileResponseDiskCache(rootURL: directory)
        let api = APIClient(session: session, mediaControlConfig: config, mediaConfigBuild: "471", responseCache: cache)
        api.authToken = "fixture-\(UUID())"
        let result = ConfigFixture(api: api, config: config, defaults: defaults, suite: suite,
                                   session: session, directory: directory, cache: cache)
        fixtures.append(result)
        return result
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    override func tearDown() async throws {
        await MainActor.run {
            for fixture in fixtures {
                fixture.api.authToken = nil
                fixture.session.invalidateAndCancel()
                fixture.defaults.removePersistentDomain(forName: fixture.suite)
                try? FileManager.default.removeItem(at: fixture.directory)
            }
            fixtures.removeAll()
            StartupConfigURLProtocol.handler = nil
        }
        try await super.tearDown()
    }

    private static func media(mode: String) throws -> MobileMediaConfigResponse.Media {
        let data = Data(#"{"version":"test","startupMode":"MODE","startupExperiment":"MODE-test","imageDerivativeUploadEnabled":true,"qoeAccessLogSampleRate":0.1,"uploadChunkBytes":52428800,"mediaFileCacheMaxBytes":1073741824,"imagePreheatLimit":{"constrained":2,"standard":4},"stackPreheatLimit":{"constrained":2,"standard":2},"preparedPlayerLimit":{"constrained":1,"standard":3},"persistentVideoPreheatLimit":{"constrained":0,"standard":1},"offlineHLSPreheatLimit":{"constrained":0,"standard":0},"offlineHLSCacheMaxAssets":2,"startupStreamingPeakBitRate":{"constrained":3000000,"standard":8000000},"startupStreamingMaximumResolution":{"constrained":{"width":720,"height":1280},"standard":{"width":1080,"height":1920}}}"#.replacingOccurrences(of: "MODE", with: mode).utf8)
        return try JSONDecoder().decode(MobileMediaConfigResponse.Media.self, from: data)
    }

    private static func configResponse(mode: String) throws -> Data {
        try JSONEncoder().encode(MobileMediaConfigResponse(ok: true, media: media(mode: mode)))
    }

    private static func feed(mode: String?) throws -> Data {
        var object: [String: Any] = ["ok": true, "session": ["displayName": "Test", "handle": "test"],
            "followingProfiles": [], "followingStories": [], "followingTimelineStories": [],
            "discoverTiles": [], "suggestedAccounts": [],
            "myStory": ["owner": ["id": "owner", "name": "Owner", "handle": "owner"],
                        "hasActiveStory": false, "liveCount": 0, "items": []]]
        if let mode { object["mediaConfig"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(media(mode: mode))) }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

@MainActor private struct ConfigFixture {
    let api: APIClient
    let config: MediaControlConfig
    let defaults: UserDefaults
    let suite: String
    let session: URLSession
    let directory: URL
    let cache: MobileResponseDiskCache
}

private final class ConfigRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return requests.count }
    @discardableResult func add(_ request: URLRequest) -> Int {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        return requests.count
    }
}

private final class ConfigResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var loaders: [StartupConfigURLProtocol] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return loaders.count }
    func add(_ loader: StartupConfigURLProtocol) { lock.lock(); loaders.append(loader); lock.unlock() }
    func finish(status: Int, body: Data = Data()) {
        lock.lock(); let pending = loaders; loaders.removeAll(); lock.unlock()
        pending.forEach { $0.finish(status: status, body: body) }
    }
}

private final class StartupConfigURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest, StartupConfigURLProtocol) -> Void)?
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let handler = Self.handler { handler(request, self) } else { finish(status: 500) }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
    func finish(status: Int, body: Data = Data()) {
        lock.lock(); let shouldFinish = !stopped; stopped = true; lock.unlock()
        guard shouldFinish else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
