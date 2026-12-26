import CryptoKit
import Foundation
import ImageIO
import UIKit

enum APIClientError: LocalizedError {
    case invalidBaseURL
    case invalidResponse
    case server(String, Int)
    case uploadResponse(String, Int, TimeInterval?)
    case missingAuth

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "The API URL is invalid."
        case .invalidResponse:
            return "The server did not return a valid response."
        case .server(let message, _), .uploadResponse(let message, _, _):
            return message
        case .missingAuth:
            return "Sign in before continuing."
        }
    }

    var statusCode: Int? {
        switch self {
        case .server(_, let statusCode), .uploadResponse(_, let statusCode, _):
            return statusCode
        default:
            return nil
        }
    }
}

enum MediaUploadRetryPolicy {
    static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let code = (error as? APIClientError)?.statusCode, code > 0 {
            return [408, 409, 412, 423, 425, 429].contains(code) || (500...599).contains(code)
        }
        if let urlError = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                    .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(urlError.code)
        }
        return false
    }

    static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    static func delay(attempt: Int, error: Error, jitter: Double = Double.random(in: 0...1)) -> TimeInterval {
        let backoff = min(30, pow(2, Double(max(0, min(attempt - 1, 5))))) * (0.5 + min(1, max(0, jitter)) * 0.5)
        if case .uploadResponse(_, _, let retryAfter) = error as? APIClientError {
            return max(backoff, retryAfter ?? 0)
        }
        return backoff
    }
}

private struct BlobUploadErrorEnvelope: Decodable {
    struct BlobError: Decodable {
        let code: String?
        let message: String?
    }

    let error: BlobError?
}

private struct BlobMultipartPart: Codable, Hashable {
    let partNumber: Int
    let etag: String
}

private struct BlobMultipartUploadState: Codable {
    let pathname: String
    let sourceByteSize: Int64
    let partByteSize: Int64?
    let uploadId: String
    let key: String
    var completedParts: [BlobMultipartPart]
}

private struct BlobMultipartCreateResponse: Decodable {
    let uploadId: String
    let key: String
}

private struct BlobMultipartPartResponse: Decodable {
    let etag: String
}

private struct BlobMultipartCompleteResponse: Decodable {}

@MainActor
final class APIClient: ObservableObject {
    private(set) var mediaUploadSessionGeneration = UUID()
    static let mediaUploadSessionDidChange = Notification.Name("UBEYE.mediaUploadSessionDidChange")
    lazy var storyDeletions = StoryDeletionStore(api: self)

    private var freshTusStarts = Set<URL>()
    typealias TusChunkUploader = (URLRequest, URL) async throws -> (Data, URLResponse)
    typealias BlobDataUploader = (URLRequest, Data) async throws -> (Data, URLResponse)

    @Published var baseURLString: String {
        didSet {
            UserDefaults.standard.set(baseURLString, forKey: Self.baseURLKey)
            if oldValue != baseURLString {
                mediaUploadSessionGeneration = UUID()
                NotificationCenter.default.post(name: Self.mediaUploadSessionDidChange, object: self)
                invalidateStoryStackScope(); activateMediaCacheScope(); activateMediaConfigScope()
            }
        }
    }

    // Set by AuthStore from the authenticated account; never persisted as plaintext here.
    var accountIdentifier: String? {
        didSet {
            if oldValue != accountIdentifier {
                mediaUploadSessionGeneration = UUID()
                NotificationCenter.default.post(name: Self.mediaUploadSessionDidChange, object: self)
                invalidateStoryStackScope(); activateMediaCacheScope(); activateMediaConfigScope()
            }
        }
    }
    var accountScope: String? {
        guard let authToken, !authToken.isEmpty else { return nil }
        let identity = accountIdentifier ?? authToken
        return SHA256.hash(data: Data("\(baseURLString)|\(identity)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    var authToken: String? {
        didSet {
            guard oldValue != authToken else {
                return
            }
            mediaUploadSessionGeneration = UUID()
            NotificationCenter.default.post(name: Self.mediaUploadSessionDidChange, object: self)
            invalidateStoryStackScope()
            activateMediaCacheScope()
            activateMediaConfigScope()
            storyDeletions.activate()
        }
    }

    private static let baseURLKey = "ubeye.ios.apiBaseUrl"
    private static let deviceIdKey = "ubeye.ios.deviceId"
    private static let productionBaseURL = "https://www.ubeye.ai"
    private static let vercelBlobApiVersion = "12"
    private static let mediaPipelineVersion = "hls-v4"
    private static let largeVideoUploadTimeout: TimeInterval = 10 * 60
    private let blobMultipartThresholdOverride: Int64?
    private let blobMultipartPartSizeOverride: Int64?
    private let blobMultipartConcurrencyOverride: Int?
    private let session: URLSession
    private let transport: APITransport
    private let tusChunkUploader: TusChunkUploader?
    private let backgroundTusTransport: BackgroundTusUploadTransport
    private let foregroundBlobFileUploader: (URLRequest, URL, (@Sendable () -> Void)?) async throws -> (Data, URLResponse)
    private let foregroundBlobDataUploader: (URLRequest, Data, (@Sendable () -> Void)?) async throws -> (Data, URLResponse)
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private let responseCache: MobileResponseDiskCache
    private let feedRepository = MobileFeedRepository()
    private static var feedDiskRevisionSerial: UInt64 = 0
    private var feedDiskRevision: UInt64 = 0
    private var feedTransportRevision: UInt64 = 0
    private var openingDescriptors: [String: InitialPlaybackDescriptor] = [:]
    private var openingDescriptorOrder: [String] = []
    private var openingDescriptorViewerId: String?
    private static let maximumOpeningDescriptorsPerResponse = 6
    private static let maximumRetainedOpeningDescriptors = 24
    private var storyStackCache: [String: StoryStackResponse] = [:]
    private var storyStackFetches: [String: Task<StoryStackResponse, Error>] = [:]
    private var storyStackFetchIDs: [String: UUID] = [:]
    private var touchStackOwners: [String: UUID] = [:]

    struct TouchedStoryStackRequest {
        let storyId: String
        let owner: UUID?
        let task: Task<StoryStackResponse, Error>
    }
    private var storyStackRefreshedAt: [String: Date] = [:]
    private var storyStackScopeGeneration = UUID()
    private struct StoryStackRequestRevision: Equatable {
        let scope: UUID
        let value: UInt64
    }
    private struct StoryStackInvalidations {
        var minimum: UInt64 = 0
        var stories: [String: UInt64] = [:]
    }
    private static var storyStackInvalidationSerial: UInt64 = 0
    // Share invalidation epochs across API instances and account reactivation.
    // The process begins at zero, preserving valid persisted launch caches.
    private static var storyStackInvalidations: [String: StoryStackInvalidations] = [:]
    private let feedDiskCacheMaxAge: TimeInterval = 30 * 60
    private let storyStackDiskCacheMaxAge: TimeInterval = 30 * 60
    private let storyStackRefreshCooldown: TimeInterval = 60
    private let mediaConfigRefreshCooldown: TimeInterval = 5 * 60
    private var mediaConfigRefreshedAt: Date?
    private let mediaControlConfig: MediaControlConfig
    private let mediaConfigBuild: String
    private var mediaConfigScopeGeneration = UUID()
    private var mediaConfigRevision: UInt64 = 0
    private var mediaConfigFetch: (id: UUID, task: Task<Void, Never>)?
    private var mediaConfigRetryTask: Task<Void, Never>?
    private var mediaConfigRetryAt: Date?
    private var mediaConfigFailures = 0

    init(
        session: URLSession = .shared,
        tusChunkUploader: TusChunkUploader? = nil,
        backgroundTusTransport: BackgroundTusUploadTransport = .shared,
        blobMultipartThresholdBytes: Int64? = nil,
        blobMultipartPartBytes: Int64? = nil,
        blobMultipartConcurrency: Int? = nil,
        mediaControlConfig: MediaControlConfig = .shared,
        mediaConfigBuild: String? = nil,
        responseCache: MobileResponseDiskCache = .shared
    ) {
        MediaPreheater.configureURLCache()
        self.session = session
        self.transport = APITransport(session: session)
        self.mediaControlConfig = mediaControlConfig
        self.responseCache = responseCache
        self.mediaConfigBuild = mediaConfigBuild ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "unknown"
        blobMultipartThresholdOverride = blobMultipartThresholdBytes
        blobMultipartPartSizeOverride = blobMultipartPartBytes
        blobMultipartConcurrencyOverride = blobMultipartConcurrency
        self.tusChunkUploader = tusChunkUploader
        self.backgroundTusTransport = backgroundTusTransport
        if let tusChunkUploader {
            // Tests and specialized callers can keep injecting a deterministic
            // transport. Production Blob uploads use the foreground session below.
            self.foregroundBlobFileUploader = { request, sourceURL, _ in
                let stagedURL = try await Self.stageBlobUploadFile(sourceURL)
                defer { try? FileManager.default.removeItem(at: stagedURL) }
                return try await tusChunkUploader(request, stagedURL)
            }
            self.foregroundBlobDataUploader = { request, data, _ in
                let stagedURL = try await Self.stageTusChunk(
                    data,
                    uploadURL: request.url ?? URL(fileURLWithPath: "/"),
                    offset: Int64(
                        request.value(forHTTPHeaderField: "x-mpu-part-number") ?? "0"
                    ) ?? 0
                )
                defer { try? FileManager.default.removeItem(at: stagedURL) }
                return try await tusChunkUploader(request, stagedURL)
            }
        } else {
            self.foregroundBlobFileUploader = { request, bodyFileURL, onFirstBytesSent in
                let stagedURL = try await Self.stageBlobUploadFile(bodyFileURL)
                do {
                    return try await BackgroundTusUploadTransport.shared.upload(
                        request: request,
                        bodyFileURL: stagedURL,
                        onFirstBytesSent: onFirstBytesSent
                    )
                } catch {
                    try? FileManager.default.removeItem(at: stagedURL)
                    throw error
                }
            }
            self.foregroundBlobDataUploader = { request, data, onFirstBytesSent in
                let stagedURL = try await Self.stageTusChunk(
                    data,
                    uploadURL: request.url ?? URL(fileURLWithPath: "/"),
                    offset: Int64(
                        request.value(forHTTPHeaderField: "x-mpu-part-number") ?? "0"
                    ) ?? 0
                )
                do {
                    return try await BackgroundTusUploadTransport.shared.upload(
                        request: request,
                        bodyFileURL: stagedURL,
                        onFirstBytesSent: onFirstBytesSent
                    )
                } catch {
                    try? FileManager.default.removeItem(at: stagedURL)
                    throw error
                }
            }
        }
        #if DEBUG
        let storedBaseURL = UserDefaults.standard.string(forKey: Self.baseURLKey)
        baseURLString = Self.usableBaseURL(from: storedBaseURL)
        #else
        UserDefaults.standard.removeObject(forKey: Self.baseURLKey)
        baseURLString = Self.productionBaseURL
        #endif
        decoder = JSONDecoder()
        encoder = JSONEncoder()
        activateMediaCacheScope()
        activateMediaConfigScope()
        MediaPerformance.configureUpload { [weak self] events in
            guard let self else {
                return
            }

            try await self.uploadPerformanceEvents(events)
        }
    }

    private static func nextFeedDiskRevision() -> UInt64 {
        feedDiskRevisionSerial &+= 1
        return feedDiskRevisionSerial
    }

    private func invalidateSharedFeed() {
        feedDiskRevision = Self.nextFeedDiskRevision()
        feedTransportRevision &+= 1
        feedRepository.invalidate()
        openingDescriptors.removeAll()
        openingDescriptorOrder.removeAll()
        openingDescriptorViewerId = nil
    }

    private func invalidateStoryStackScope() {
        invalidateSharedFeed()
        storyStackScopeGeneration = UUID()
        for task in storyStackFetches.values { task.cancel() }
        storyStackCache.removeAll()
        storyStackFetches.removeAll()
        storyStackFetchIDs.removeAll()
        touchStackOwners.removeAll()
        storyStackRefreshedAt.removeAll()
    }

    private func storyStackRequestRevision(for id: String) -> StoryStackRequestRevision {
        let state = Self.storyStackInvalidations[cacheNamespace ?? ""] ?? StoryStackInvalidations()
        return StoryStackRequestRevision(scope: storyStackScopeGeneration,
            value: max(state.minimum, state.stories[id] ?? 0))
    }

    @discardableResult
    private func advanceStoryStackInvalidation(ids: [String]) -> UInt64 {
        Self.storyStackInvalidationSerial &+= 1
        let revision = Self.storyStackInvalidationSerial
        let namespace = cacheNamespace ?? ""
        var state = Self.storyStackInvalidations[namespace] ?? StoryStackInvalidations()
        if ids.isEmpty {
            state.minimum = revision
            state.stories.removeAll()
        } else {
            for id in ids { state.stories[id] = revision }
        }
        Self.storyStackInvalidations[namespace] = state
        return revision
    }

    private var mediaCacheNamespace: String {
        let identity = accountIdentifier ?? authToken ?? "anonymous"
        return SHA256.hash(data: Data("\(baseURLString)|\(identity)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func activateMediaCacheScope() {
        let namespace = mediaCacheNamespace
        if MediaCacheScope.shared.activate(namespace) {
            MediaImageCache.shared.activate(namespace: namespace)
        }
    }

    var baseURL: URL? {
        #if DEBUG
        URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines))
        #else
        URL(string: Self.productionBaseURL)
        #endif
    }

    func get<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = []) async throws -> T {
        try await request(path, method: "GET", queryItems: queryItems, body: Optional<Data>.none)
    }

    func post<T: Decodable, Body: Encodable>(_ path: String, body: Body) async throws -> T {
        let data = try encoder.encode(body)
        return try await request(path, method: "POST", body: data)
    }

    func delete<T: Decodable, Body: Encodable>(_ path: String, body: Body) async throws -> T {
        let data = try encoder.encode(body)
        return try await request(path, method: "DELETE", body: data)
    }

    func deleteEmpty<T: Decodable>(_ path: String) async throws -> T {
        try await request(path, method: "DELETE", body: Optional<Data>.none)
    }

    func postEmpty<T: Decodable>(_ path: String) async throws -> T {
        try await request(path, method: "POST", body: Data("{}".utf8))
    }

    func cachedMobileFeed(allowExpired: Bool = false) async -> MobileFeedResponse? {
        let revision = feedRepository.revision
        guard let cacheNamespace else {
            return nil
        }

        guard let response = await responseCache.read(
            MobileFeedResponse.self,
            namespace: cacheNamespace,
            key: "feed",
            maxAge: feedDiskCacheMaxAge,
            allowExpired: allowExpired
        ) else {
            MediaPerformance.mark("feed_disk_cache_miss")
            return nil
        }

        guard self.cacheNamespace == cacheNamespace, feedRepository.revision == revision else { return nil }
        MediaImageCache.shared.registerPosterDeliveries(from: response, namespace: mediaCacheNamespace)
        MediaPerformance.mark(allowExpired ? "feed_disk_cache_restore" : "feed_disk_cache_hit")
        cacheOpeningDescriptors(response)
        cacheInitialStoryStacks(response.initialStoryStacks, source: allowExpired ? "feed_disk_restore" : "feed_disk")
        return response
    }

    var feedSessionIdentity: String { "\(baseURL?.absoluteString ?? "")|\(accountIdentifier ?? "")|\(authToken ?? "")" }

    func mobileFeedPage(cursor: String, limit: Int = 20) async throws -> MobileFeedPageResponse {
        let sessionIdentity = feedSessionIdentity
        let revision = feedRepository.revision
        let response: MobileFeedPageResponse = try await get("/api/mobile/feed", queryItems: [
            URLQueryItem(name: "cursor", value: cursor),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 50))),
            URLQueryItem(name: "format", value: "timeline-v1"),
            URLQueryItem(name: "startup", value: "compact-v1"),
        ])
        try Task.checkCancellation()
        guard sessionIdentity == feedSessionIdentity, revision == feedRepository.revision else { throw CancellationError() }
        if let viewerId = openingDescriptorViewerId ?? accountIdentifier {
            cacheOpeningDescriptors(response.initialPlaybackDescriptors ?? [], viewerId: viewerId, replacing: false)
        }
        return response
    }

    var memoryCachedMobileFeed: MobileFeedRepository.Snapshot? { feedRepository.snapshot }

    func mobileFeed(cursor: String? = nil, limit: Int = 20, forceRefresh: Bool = true) async throws -> MobileFeedResponse {
        let limit = min(max(limit, 1), 50)
        if let cursor, !cursor.isEmpty {
            return try await get("/api/mobile/feed", queryItems: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "cursor", value: cursor),
            ])
        }
        return try await feedRepository.load(limit: limit, forceRefresh: forceRefresh) { [weak self] in
            guard let self else { throw CancellationError() }
            let namespace = cacheNamespace, revision = feedRepository.revision
            feedDiskRevision = Self.nextFeedDiskRevision()
            let diskRevision = feedDiskRevision
            let response: MobileFeedResponse = try await get("/api/mobile/feed", queryItems: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "startup", value: "compact-v1"),
            ])
            try Task.checkCancellation()
            guard feedRepository.revision == revision else { throw CancellationError() }
            cacheOpeningDescriptors(response)
            cacheInitialStoryStacks(response.initialStoryStacks, source: "feed_network")
            let requestedStackRevisions = Dictionary(uniqueKeysWithValues:
                (response.initialStoryStacks ?? [:]).keys.map { ($0, self.storyStackRequestRevision(for: $0)) })
            Task { @MainActor [weak self] in
                guard let self, let namespace, self.cacheNamespace == namespace,
                      feedRepository.revision == revision else { return }
                await saveFeedToDisk(response, namespace: namespace, revision: diskRevision)
                guard feedRepository.revision == revision else { return }
                await saveInitialStoryStacksToDisk(response.initialStoryStacks, namespace: namespace,
                    revisions: requestedStackRevisions)
            }
            return response
        }
    }

    private func cacheOpeningDescriptors(_ response: MobileFeedResponse) {
        cacheOpeningDescriptors(response.initialPlaybackDescriptors ?? [], viewerId: response.myStory.owner.id, replacing: true)
    }

    private func cacheOpeningDescriptors(_ descriptors: [InitialPlaybackDescriptor], viewerId: String, replacing: Bool) {
        if replacing || openingDescriptorViewerId != viewerId {
            openingDescriptors.removeAll()
            openingDescriptorOrder.removeAll()
        }
        openingDescriptorViewerId = viewerId
        openingDescriptors = openingDescriptors.filter {
            $0.value.isValid(viewerId: viewerId) && !storyDeletions.hiddenIDs.contains($0.value.item.id)
        }
        openingDescriptorOrder.removeAll { openingDescriptors[$0] == nil }
        let valid = descriptors.prefix(Self.maximumOpeningDescriptorsPerResponse).filter {
            $0.isValid(viewerId: viewerId) && !storyDeletions.hiddenIDs.contains($0.item.id)
        }
        // A bounded recent-page cache keeps next-page previews ready without
        // allowing every pagination response to grow session memory forever.
        for descriptor in valid.reversed() {
            openingDescriptors[descriptor.stackId] = descriptor
            openingDescriptorOrder.removeAll { $0 == descriptor.stackId }
            openingDescriptorOrder.insert(descriptor.stackId, at: 0)
        }
        for id in openingDescriptorOrder.dropFirst(Self.maximumRetainedOpeningDescriptors) {
            openingDescriptors[id] = nil
        }
        openingDescriptorOrder = Array(openingDescriptorOrder.prefix(Self.maximumRetainedOpeningDescriptors))
    }

    func initialPlaybackDescriptor(storyId: String) -> InitialPlaybackDescriptor? {
        guard authToken != nil, let viewerId = openingDescriptorViewerId,
              let descriptor = openingDescriptors[storyId],
              descriptor.isValid(viewerId: viewerId),
              !storyDeletions.hiddenIDs.contains(descriptor.item.id) else { return nil }
        return descriptor
    }

    func prepareDraftImage(upload: ImageUploadResponse, source: PreparedImageDerivativeUpload,
                           contentMode: StoryImageContentMode) async throws {
        guard let uploadSessionId = upload.uploadSessionId else { return }
        struct Body: Encodable {
            let uploadSessionId: String
            let basePathname: String
            let storageProvider: String
            let sourceUpload: PreparedImageDerivativeUpload
            let contentMode: String
        }
        let _: BasicOkResponse = try await post("/api/mobile/stories/image-prepare", body: Body(
            uploadSessionId: uploadSessionId, basePathname: upload.basePathname,
            storageProvider: upload.storageProvider ?? "vercel-blob", sourceUpload: source,
            contentMode: contentMode.rawValue))
    }

    private var mediaConfigScope: MediaControlConfig.Scope? {
        guard let authToken, !authToken.isEmpty, let baseURL else { return nil }
        return .init(origin: baseURL.absoluteString, account: accountIdentifier ?? authToken,
                     build: mediaConfigBuild, deviceID: deviceId())
    }

    private func activateMediaConfigScope() {
        mediaConfigScopeGeneration = UUID()
        mediaConfigRevision &+= 1
        mediaConfigFetch?.task.cancel()
        mediaConfigFetch = nil
        mediaConfigRetryTask?.cancel()
        mediaConfigRetryTask = nil
        mediaConfigRefreshedAt = nil
        mediaConfigRetryAt = nil
        mediaConfigFailures = 0
        mediaControlConfig.activate(scope: mediaConfigScope)
    }

    /// Called while decoding an authenticated network feed, before descriptors,
    /// stack caches, or callers can start media preparation. Cached feed bodies
    /// must not extend the separately persisted configuration's lifetime.
    private func acceptFeedMediaConfig(_ config: MobileMediaConfigResponse.Media?) {
        guard let config, let scope = mediaConfigScope else {
            Task { @MainActor [weak self] in await self?.refreshMediaConfigIfNeeded() }
            return
        }
        guard mediaControlConfig.apply(config, for: scope) else { return }
        mediaConfigRevision &+= 1
        mediaConfigRefreshedAt = Date()
        mediaConfigFailures = 0
        mediaConfigRetryAt = nil
        mediaConfigRetryTask?.cancel()
        mediaConfigRetryTask = nil
    }

    func refreshMediaConfigIfNeeded(force: Bool = false) async {
        guard let scope = mediaConfigScope else { return }
        if let pending = mediaConfigFetch {
            await pending.task.value
            return
        }
        let now = Date()
        if !force {
            if let mediaConfigRefreshedAt,
               now.timeIntervalSince(mediaConfigRefreshedAt) < mediaConfigRefreshCooldown { return }
            if let mediaConfigRetryAt, now < mediaConfigRetryAt { return }
        }
        let id = UUID(), generation = mediaConfigScopeGeneration, revision = mediaConfigRevision
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.fetchMediaConfig(id: id, scope: scope, generation: generation, revision: revision)
        }
        mediaConfigFetch = (id, task)
        await task.value
    }

    private func fetchMediaConfig(id: UUID, scope: MediaControlConfig.Scope, generation: UUID, revision: UInt64) async {
        var retryDelay: TimeInterval?
        do {
            let response: MobileMediaConfigResponse = try await get("/api/mobile/media-config")
            try Task.checkCancellation()
            guard response.ok else { throw APIClientError.invalidResponse }
            guard generation == mediaConfigScopeGeneration, revision == mediaConfigRevision,
                  mediaControlConfig.apply(response.media, for: scope) else {
                if mediaConfigFetch?.id == id { mediaConfigFetch = nil }
                return
            }
            mediaConfigRevision &+= 1
            mediaConfigRefreshedAt = Date()
            mediaConfigFailures = 0
            mediaConfigRetryAt = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled,
                  generation == mediaConfigScopeGeneration, revision == mediaConfigRevision else {
                if mediaConfigFetch?.id == id { mediaConfigFetch = nil }
                return
            }
            mediaConfigFailures += 1
            let delay = min(30.0, pow(2, Double(min(mediaConfigFailures - 1, 5))))
            mediaConfigRetryAt = Date().addingTimeInterval(delay)
            // Bound automatic retries; a later feed/foreground refresh can retry
            // after backoff. A failed request never starts the success cooldown.
            if mediaConfigFailures <= 5 { retryDelay = delay }
        }
        if mediaConfigFetch?.id == id { mediaConfigFetch = nil }
        if let retryDelay {
            mediaConfigRetryTask?.cancel()
            mediaConfigRetryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(retryDelay)) } catch { return }
                guard let self, !Task.isCancelled, generation == self.mediaConfigScopeGeneration,
                      revision == self.mediaConfigRevision else { return }
                self.mediaConfigRetryTask = nil
                await self.refreshMediaConfigIfNeeded(force: true)
            }
        }
    }

    func deleteStoryInteraction(id: String) async throws {
        let _: BasicOkResponse = try await deleteEmpty("/api/mobile/stories/interactions/\(id)")
    }

    func storyViewers(
        storyId: String,
        cursor: String? = nil,
        limit: Int = 50
    ) async throws -> StoryViewersResponse {
        var queryItems = [
            URLQueryItem(
                name: "limit",
                value: String(min(max(limit, 1), 100))
            ),
        ]
        if let cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }

        return try await get(
            "/api/mobile/stories/\(storyId)/viewers",
            queryItems: queryItems
        )
    }

    func invalidateMobileFeedCache() {
        invalidateSharedFeed()
        guard let cacheNamespace else {
            return
        }

        let revision = feedDiskRevision
        Task {
            await responseCache.invalidateFeed(namespace: cacheNamespace, revision: revision)
        }
        MediaPerformance.mark("feed_disk_cache_clear")
    }

    func storyStack(storyId: String, refresh: Bool = false) async throws -> StoryStackResponse {
        let revision = storyStackRequestRevision(for: storyId)
        if !refresh, let cached = storyStackCache[storyId] {
            MediaPerformance.mark("story_stack_cache_hit id=\(storyId)")
            return cached
        }

        if !refresh, let diskCached = await cachedStoryStack(storyId: storyId) {
            guard revision == storyStackRequestRevision(for: storyId) else { throw CancellationError() }
            storyStackCache[storyId] = diskCached
            return diskCached
        }

        try Task.checkCancellation()
        guard revision == storyStackRequestRevision(for: storyId) else { throw CancellationError() }
        if let fetch = storyStackFetches[storyId] {
            // A visible consumer takes ownership from the bounded touch lease.
            touchStackOwners.removeValue(forKey: storyId)
            MediaPerformance.mark("story_stack_fetch_join id=\(storyId)")
            let response = try await fetch.value
            guard !Task.isCancelled, revision == storyStackRequestRevision(for: storyId) else { throw CancellationError() }
            return response
        }

        MediaPerformance.mark("story_stack_cache_miss id=\(storyId)")
        let response = try await fetchStoryStackFromNetwork(storyId: storyId)
        guard !Task.isCancelled, revision == storyStackRequestRevision(for: storyId) else { throw CancellationError() }
        return response
    }

    func beginTouchedStoryStackRequest(storyId: String) -> TouchedStoryStackRequest {
        let revision = storyStackRequestRevision(for: storyId)
        if let cached = storyStackCache[storyId] {
            return TouchedStoryStackRequest(storyId: storyId, owner: nil, task: Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, revision == self.storyStackRequestRevision(for: storyId) else { throw CancellationError() }
                return cached
            })
        }
        if let shared = storyStackFetches[storyId] {
            return TouchedStoryStackRequest(storyId: storyId, owner: nil, task: shared)
        }
        let owner = UUID(), fetchID = UUID()
        let task = Task { @MainActor [weak self] () throws -> StoryStackResponse in
            guard let self else { throw CancellationError() }
            defer {
                if self.storyStackFetchIDs[storyId] == fetchID {
                    self.storyStackFetches[storyId] = nil
                    self.storyStackFetchIDs[storyId] = nil
                    self.touchStackOwners[storyId] = nil
                }
            }
            guard !Task.isCancelled, revision == self.storyStackRequestRevision(for: storyId) else { throw CancellationError() }
            let response = try await self.fetchStoryStackFromNetwork(storyId: storyId)
            guard !Task.isCancelled, revision == self.storyStackRequestRevision(for: storyId) else { throw CancellationError() }
            return response
        }
        storyStackFetches[storyId] = task
        storyStackFetchIDs[storyId] = fetchID
        touchStackOwners[storyId] = owner
        return TouchedStoryStackRequest(storyId: storyId, owner: owner, task: task)
    }

    func releaseTouchedStoryStackRequest(_ request: TouchedStoryStackRequest, claimedByViewer: Bool) {
        guard let owner = request.owner, touchStackOwners[request.storyId] == owner else { return }
        touchStackOwners[request.storyId] = nil
        guard !claimedByViewer else { return }
        // Never cancel work that existed before this press or has gained a
        // visible/shared consumer while the press was held.
        storyStackFetchIDs[request.storyId] = nil
        storyStackFetches.removeValue(forKey: request.storyId)?.cancel()
    }

    func memoryCachedStoryStack(storyId: String) -> StoryStackResponse? {
        storyStackCache[storyId]
    }

    func cachedStoryStackForDisplay(storyId: String) async -> StoryStackResponse? {
        let revision = storyStackRequestRevision(for: storyId)
        if let cached = storyStackCache[storyId] {
            MediaPerformance.mark("story_stack_display_cache_hit id=\(storyId)")
            return cached
        }

        guard let diskCached = await cachedStoryStack(storyId: storyId),
              !Task.isCancelled, revision == storyStackRequestRevision(for: storyId) else { return nil }

        storyStackCache[storyId] = diskCached
        return diskCached
    }

    func warmStoryOpening(storyId: String, adjacentIds: [String] = []) {
        var seen = Set<String>()
        let ids = ([storyId] + adjacentIds)
            .filter { !$0.isEmpty }
            .filter { seen.insert($0).inserted }

        guard !ids.isEmpty else {
            return
        }

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            let restoredCount = await self.restoreCachedStoryStacks(ids: ids, limit: 4)
            MediaPerformance.mark("story_open_warm id=\(storyId) restored=\(restoredCount) candidates=\(ids.count)")
            self.prefetchStoryStacks(ids: ids, refresh: false, limit: 4)
        }
    }

    func prefetchStoryStacks(ids: [String], refresh: Bool = false, limit: Int = 6, required: Bool = false,
                             onStackReady: (@MainActor (StoryStackResponse) -> Void)? = nil) {
        let resolvedLimit = required ? limit : min(limit, NetworkQualityMonitor.shared.stackPreheatLimit)
        let generation = storyStackScopeGeneration
        var seen = Set<String>()
        let uniqueIds = ids.filter { !$0.isEmpty }.filter { seen.insert($0).inserted }.prefix(resolvedLimit)
        for id in uniqueIds {
            let revision = storyStackRequestRevision(for: id)
            if !refresh, let cached = storyStackCache[id] {
                onStackReady?(cached)
                continue
            }
            if refresh, let refreshedAt = storyStackRefreshedAt[id],
               Date().timeIntervalSince(refreshedAt) < storyStackRefreshCooldown,
               let cached = storyStackCache[id] {
                onStackReady?(cached)
                continue
            }
            let fetch: Task<StoryStackResponse, Error>
            if let existing = storyStackFetches[id] {
                touchStackOwners[id] = nil
                fetch = existing
            } else {
                let fetchID = UUID()
                fetch = Task { @MainActor [weak self] in
                    guard let self else { throw APIClientError.invalidResponse }
                    let interval = MediaPerformance.beginInterval("story_stack_prefetch_end id=\(id)")
                    MediaPerformance.mark("story_stack_prefetch_start id=\(id)")
                    defer {
                        MediaPerformance.endInterval(interval, event: "story_stack_prefetch_end id=\(id)")
                        if generation == self.storyStackScopeGeneration, self.storyStackFetchIDs[id] == fetchID {
                            self.storyStackFetches[id] = nil
                            self.storyStackFetchIDs[id] = nil
                            self.touchStackOwners[id] = nil
                        }
                    }
                    guard !Task.isCancelled, revision == self.storyStackRequestRevision(for: id) else { throw CancellationError() }
                    let response = try await self.fetchStoryStackFromNetwork(storyId: id)
                    guard !Task.isCancelled, revision == self.storyStackRequestRevision(for: id) else { throw CancellationError() }
                    return response
                }
                storyStackFetches[id] = fetch
                storyStackFetchIDs[id] = fetchID
            }
            if let onStackReady {
                Task { @MainActor [weak self] in
                    guard let response = try? await fetch.value, !Task.isCancelled,
                          let self, revision == self.storyStackRequestRevision(for: id) else { return }
                    onStackReady(response)
                }
            }
        }
    }

    func restoreCachedStoryStacks(ids: [String], limit: Int = 6) async -> Int {
        let resolvedLimit = min(limit, NetworkQualityMonitor.shared.stackPreheatLimit)
        var seen = Set<String>()
        let uniqueIds = ids
            .filter { !$0.isEmpty }
            .filter { seen.insert($0).inserted }
            .prefix(resolvedLimit)
        var restoredCount = 0

        for id in uniqueIds where storyStackCache[id] == nil {
            let revision = storyStackRequestRevision(for: id)
            if let cached = await cachedStoryStack(storyId: id),
               !Task.isCancelled, revision == storyStackRequestRevision(for: id) {
                storyStackCache[id] = cached
                restoredCount += 1
            }
        }

        if restoredCount > 0 {
            MediaPerformance.mark("story_stack_disk_restore count=\(restoredCount)")
        }

        return restoredCount
    }

    func invalidateStoryStacks(ids: [String] = []) {
        let storyRevision = advanceStoryStackInvalidation(ids: ids)
        if ids.isEmpty {
            invalidateStoryStackScope()
            if let cacheNamespace {
                let revision = feedDiskRevision
                Task {
                    await responseCache.removeNamespace(cacheNamespace, feedRevision: revision, storyRevision: storyRevision)
                }
            }
            MediaPerformance.mark("story_stack_cache_clear all")
            return
        }

        ids.forEach { id in
            openingDescriptors = openingDescriptors.filter { $0.key != id && $0.value.item.id != id }
            storyStackCache.removeValue(forKey: id)
            storyStackFetches.removeValue(forKey: id)?.cancel()
            storyStackFetchIDs.removeValue(forKey: id)
            touchStackOwners.removeValue(forKey: id)
            storyStackRefreshedAt.removeValue(forKey: id)
            if let cacheNamespace {
                Task {
                    await responseCache.invalidateStoryStack(namespace: cacheNamespace,
                        key: storyStackCacheKey(id), revision: storyRevision)
                }
            }
            MediaPerformance.mark("story_stack_cache_clear id=\(id)")
        }
    }

    func clearCurrentUserMediaCache() {
        let storyRevision = advanceStoryStackInvalidation(ids: [])
        invalidateStoryStackScope()
        guard let cacheNamespace else { return }
        let revision = feedDiskRevision
        Task {
            await responseCache.removeNamespace(cacheNamespace, feedRevision: revision, storyRevision: storyRevision)
        }
        MediaPerformance.mark("media_disk_cache_clear current_user")
    }

    func registerAPNsDeviceToken(_ token: String, environment: String) async throws {
        struct Body: Encodable {
            let apnsDeviceToken: String
            let apnsEnvironment: String
            let platform: String
        }

        let _: BasicOkResponse = try await post(
            "/api/mobile/push-tokens",
            body: Body(
                apnsDeviceToken: token,
                apnsEnvironment: environment,
                platform: "ios"
            )
        )
    }

    func notificationPreferences() async throws -> NotificationPreferencesResponse {
        try await get("/api/mobile/notification-preferences")
    }

    func updateNotificationPreferences(_ preferences: [NotificationPreference]) async throws -> NotificationPreferencesResponse {
        struct PreferenceUpdate: Encodable {
            let type: NotificationPreferenceType
            let enabled: Bool
        }

        struct Body: Encodable {
            let preferences: [PreferenceUpdate]
        }

        return try await post(
            "/api/mobile/notification-preferences",
            body: Body(
                preferences: preferences.map { preference in
                    PreferenceUpdate(type: preference.type, enabled: preference.enabled)
                }
            )
        )
    }

    func uploadImageStory(
        upload: StoryImageUpload,
        caption: String,
        brandTags: String,
        textOverlay: String,
        textOverlayPositionX: Double,
        textOverlayPositionY: Double,
        linkLabel: String,
        linkUrl: String,
        linkOverlayPositionX: Double,
        linkOverlayPositionY: Double,
        quoteReplyId: String,
        quoteReplyPositionX: Double,
        quoteReplyPositionY: Double
    ) async throws -> StoryUploadResponse {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        appendField("caption", caption, boundary: boundary, to: &body)
        appendField("brandTags", brandTags, boundary: boundary, to: &body)
        appendField("stickers", "", boundary: boundary, to: &body)
        appendField("textOverlays", textOverlay, boundary: boundary, to: &body)
        appendField("textOverlayPositionX", String(format: "%.2f", textOverlayPositionX), boundary: boundary, to: &body)
        appendField("textOverlayPositionY", String(format: "%.2f", textOverlayPositionY), boundary: boundary, to: &body)
        appendField("linkLabel", linkLabel, boundary: boundary, to: &body)
        appendField("linkUrl", linkUrl, boundary: boundary, to: &body)
        appendField("linkOverlayPositionX", String(format: "%.2f", linkOverlayPositionX), boundary: boundary, to: &body)
        appendField("linkOverlayPositionY", String(format: "%.2f", linkOverlayPositionY), boundary: boundary, to: &body)
        appendField("quoteReplyId", quoteReplyId, boundary: boundary, to: &body)
        appendField("quoteReplyPositionX", String(format: "%.2f", quoteReplyPositionX), boundary: boundary, to: &body)
        appendField("quoteReplyPositionY", String(format: "%.2f", quoteReplyPositionY), boundary: boundary, to: &body)
        appendFile(
            fieldName: "media",
            fileName: upload.fileName,
            mimeType: upload.mimeType,
            data: upload.data,
            boundary: boundary,
            to: &body
        )
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        var request = try makeRequest(path: "/api/mobile/stories", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await send(request)
    }

    func prepareImageStoryUpload(fileName: String, contentType: String, byteSize: Int64, displayContentType: String, clientUploadId: String? = nil) async throws -> ImageUploadResponse {
        struct Body: Encodable {
            let fileName: String
            let contentType: String
            let byteSize: Int64
            let displayContentType: String
            let clientUploadId: String?
        }

        return try await post(
            "/api/mobile/stories/image-upload",
            body: Body(fileName: fileName, contentType: contentType, byteSize: byteSize, displayContentType: displayContentType, clientUploadId: clientUploadId)
        )
    }

    func cancelPrivateImageUpload(clientUploadId: String, uploadSessionId: String) async throws {
        struct Body: Encodable { let clientUploadId: String; let uploadSessionId: String }
        let _: BasicOkResponse = try await delete("/api/mobile/stories/image-upload",
            body: Body(clientUploadId: clientUploadId, uploadSessionId: uploadSessionId))
    }

    @discardableResult
    func uploadImageData(_ data: Data, part: ImageUploadPart) async throws -> BlobUploadResult {
        var request = URLRequest(url: part.uploadUrl)
        request.httpMethod = "PUT"
        if part.provider == "cloudflare-r2" {
            request.setValue(part.contentType, forHTTPHeaderField: "Content-Type")
            request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
            let (responseData, response) = try await session.upload(for: request, from: data)
            guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                let detail = String(data: responseData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw APIClientError.server(
                    detail?.isEmpty == false ? detail! : "Cloudflare image upload failed.",
                    statusCode
                )
            }

            return BlobUploadResult(
                url: part.uploadUrl,
                downloadUrl: nil,
                pathname: part.pathname,
                contentType: part.contentType,
                contentDisposition: nil,
                etag: http.value(forHTTPHeaderField: "ETag")
            )
        }

        request.setValue("Bearer \(part.clientToken)", forHTTPHeaderField: "Authorization")
        request.setValue(part.access ?? "private", forHTTPHeaderField: "x-vercel-blob-access")
        request.setValue(part.contentType, forHTTPHeaderField: "x-content-type")
        request.setValue(Self.vercelBlobApiVersion, forHTTPHeaderField: "x-api-version")
        request.setValue(blobRequestId(clientToken: part.clientToken), forHTTPHeaderField: "x-api-blob-request-id")
        request.setValue("0", forHTTPHeaderField: "x-api-blob-request-attempt")
        request.setValue(String(data.count), forHTTPHeaderField: "x-content-length")

        let (responseData, response) = try await session.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let envelope = try? decoder.decode(BlobUploadErrorEnvelope.self, from: responseData)
            let detail = envelope?.error?.message ?? envelope?.error?.code
            throw APIClientError.server(detail ?? "Image derivative upload failed.", statusCode)
        }

        return try decoder.decode(BlobUploadResult.self, from: responseData)
    }

    @discardableResult
    func uploadImageFile(
        _ fileURL: URL,
        byteSize: Int64,
        part: ImageUploadPart,
        unmeteredOnly: Bool = false,
        onFirstBytesSent: (@Sendable () -> Void)? = nil
    ) async throws -> BlobUploadResult {
        guard byteSize > 0, byteSize <= part.maxSizeBytes else {
            throw APIClientError.invalidResponse
        }

        var request = URLRequest(url: part.uploadUrl)
        request.httpMethod = "PUT"
        request.allowsExpensiveNetworkAccess = !unmeteredOnly
        request.allowsConstrainedNetworkAccess = !unmeteredOnly
        request.allowsCellularAccess = !unmeteredOnly
        request.timeoutInterval = Self.largeVideoUploadTimeout
        if part.provider == "cloudflare-r2" {
            request.setValue(part.contentType, forHTTPHeaderField: "Content-Type")
            request.setValue(String(byteSize), forHTTPHeaderField: "Content-Length")
            let (responseData, response) = try await session.upload(
                for: request,
                fromFile: fileURL,
                delegate: UploadFirstBytesDelegate(onFirstBytesSent)
            )
            guard let http = response as? HTTPURLResponse,
                  200..<300 ~= http.statusCode else {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                let detail = String(data: responseData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw APIClientError.server(
                    detail?.isEmpty == false ? detail! : "Cloudflare image upload failed.",
                    statusCode
                )
            }
            return BlobUploadResult(
                url: part.uploadUrl,
                downloadUrl: nil,
                pathname: part.pathname,
                contentType: part.contentType,
                contentDisposition: nil,
                etag: http.value(forHTTPHeaderField: "ETag")
            )
        }

        request.setValue("Bearer \(part.clientToken)", forHTTPHeaderField: "Authorization")
        request.setValue(part.access ?? "private", forHTTPHeaderField: "x-vercel-blob-access")
        request.setValue(part.contentType, forHTTPHeaderField: "x-content-type")
        request.setValue(Self.vercelBlobApiVersion, forHTTPHeaderField: "x-api-version")
        request.setValue(blobRequestId(clientToken: part.clientToken), forHTTPHeaderField: "x-api-blob-request-id")
        request.setValue("0", forHTTPHeaderField: "x-api-blob-request-attempt")
        request.setValue(String(byteSize), forHTTPHeaderField: "x-content-length")

        let (responseData, response) = try await session.upload(for: request, fromFile: fileURL, delegate: UploadFirstBytesDelegate(onFirstBytesSent))
        guard let http = response as? HTTPURLResponse,
              200..<300 ~= http.statusCode else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let envelope = try? decoder.decode(BlobUploadErrorEnvelope.self, from: responseData)
            let detail = envelope?.error?.message ?? envelope?.error?.code
            throw APIClientError.server(detail ?? "Image source upload failed.", statusCode)
        }
        return try decoder.decode(BlobUploadResult.self, from: responseData)
    }

    func completeImageStory(
        upload: ImageUploadResponse,
        sourceUpload: PreparedImageDerivativeUpload,
        contentMode: StoryImageContentMode,
        caption: String,
        brandTags: String,
        textOverlay: String,
        textOverlayPositionX: Double,
        textOverlayPositionY: Double,
        linkLabel: String,
        linkUrl: String,
        linkOverlayPositionX: Double,
        linkOverlayPositionY: Double,
        quoteReplyId: String,
        quoteReplyPositionX: Double,
        quoteReplyPositionY: Double
    ) async throws -> StoryUploadResponse {
        struct Body: Encodable {
            let basePathname: String
            let uploadSessionId: String?
            let storageProvider: String
            let sourceUpload: PreparedImageDerivativeUpload
            let contentMode: StoryImageContentMode
            let caption: String
            let brandTags: String
            let stickers: String
            let textOverlays: String
            let textOverlayPositionX: String
            let textOverlayPositionY: String
            let linkLabel: String
            let linkUrl: String
            let linkOverlayPositionX: String
            let linkOverlayPositionY: String
            let quoteReplyId: String
            let quoteReplyPositionX: String
            let quoteReplyPositionY: String
        }

        return try await post(
            "/api/mobile/stories/image-complete",
            body: Body(
                basePathname: upload.basePathname,
                uploadSessionId: upload.uploadSessionId,
                storageProvider: upload.storageProvider ?? "vercel-blob",
                sourceUpload: sourceUpload,
                contentMode: contentMode,
                caption: caption,
                brandTags: brandTags,
                stickers: "",
                textOverlays: textOverlay,
                textOverlayPositionX: String(format: "%.2f", textOverlayPositionX),
                textOverlayPositionY: String(format: "%.2f", textOverlayPositionY),
                linkLabel: linkLabel,
                linkUrl: linkUrl,
                linkOverlayPositionX: String(format: "%.2f", linkOverlayPositionX),
                linkOverlayPositionY: String(format: "%.2f", linkOverlayPositionY),
                quoteReplyId: quoteReplyId,
                quoteReplyPositionX: String(format: "%.2f", quoteReplyPositionX),
                quoteReplyPositionY: String(format: "%.2f", quoteReplyPositionY)
            )
        )
    }

    func uploadAvatar(image: UIImage) async throws -> AvatarUploadResponse {
        guard let imageData = image.jpegData(compressionQuality: 0.9) else {
            throw APIClientError.invalidResponse
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        appendFile(
            fieldName: "avatar",
            fileName: "avatar.jpg",
            mimeType: "image/jpeg",
            data: imageData,
            boundary: boundary,
            to: &body
        )
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        var request = try makeRequest(path: "/api/mobile/account/avatar", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await send(request)
    }

    func getAvatarSource() async throws -> AvatarSourceResponse {
        try await get("/api/mobile/account/avatar/source")
    }

    func repositionAvatar(crop: AvatarCrop) async throws -> AvatarUploadResponse {
        struct Body: Encodable {
            let crop: AvatarCrop
        }

        return try await post(
            "/api/mobile/account/avatar/reposition",
            body: Body(crop: crop)
        )
    }

    func sendStoryReply(storyId: String, body: String?, reaction: String?) async throws -> StoryInteractionResponse {
        struct Payload: Encodable {
            let kind: String
            let body: String?
            let reaction: String?
        }

        return try await post(
            "/api/mobile/stories/\(storyId)/interactions",
            body: Payload(kind: reaction == nil ? "reply" : "reaction", body: body, reaction: reaction)
        )
    }

    func recordStoryImpression(storyId: String, viewedMs: Int, completed: Bool) async throws {
        struct Payload: Encodable {
            let viewedMs: Int
            let completed: Bool
        }

        let _: StoryImpressionResponse = try await post(
            "/api/mobile/stories/\(storyId)/impressions",
            body: Payload(viewedMs: viewedMs, completed: completed)
        )
    }

    func uploadPerformanceEvents(_ events: [MobilePerformanceEventUpload]) async throws {
        struct Payload: Encodable {
            let events: [MobilePerformanceEventUpload]
        }

        guard !events.isEmpty else {
            return
        }
        guard authToken != nil else {
            throw APIClientError.missingAuth
        }

        let _: BasicOkResponse = try await post(
            "/api/mobile/performance-events",
            body: Payload(events: events)
        )
    }

    func submitReport(targetKind: String, targetId: String, reason: String, details: String?) async throws -> SafetyReportResponse {
        struct Payload: Encodable {
            let targetKind: String
            let targetId: String
            let reason: String
            let details: String?
        }

        return try await post(
            "/api/mobile/reports",
            body: Payload(targetKind: targetKind, targetId: targetId, reason: reason, details: details)
        )
    }

    func blockUser(userId: String, reason: String?) async throws {
        struct Payload: Encodable {
            let userId: String
            let reason: String?
        }

        let _: BasicOkResponse = try await post("/api/mobile/blocks", body: Payload(userId: userId, reason: reason))
    }

    func listBlockedProfiles() async throws -> BlockedProfilesResponse {
        try await get("/api/mobile/blocks")
    }

    func unblockUser(userId: String) async throws {
        struct Payload: Encodable {
            let userId: String
        }

        let _: BasicOkResponse = try await delete("/api/mobile/blocks", body: Payload(userId: userId))
    }

    func deleteAccount() async throws {
        struct Empty: Encodable {}
        let _: BasicOkResponse = try await delete("/api/mobile/account", body: Empty())
    }

    func prepareVideoUpload(
        fileName: String,
        byteSize: Int64,
        maxDurationSeconds: Int,
        clientUploadId: String? = nil,
        replaceUploadSessionId: String? = nil
    ) async throws -> VideoUploadResponse {
        struct Body: Encodable {
            let fileName: String
            let contentType: String
            let byteSize: Int64
            let maxDurationSeconds: Int
            let clientUploadId: String?
            let replaceUploadSessionId: String?
        }

        return try await post(
            "/api/mobile/stories/video-upload",
            body: Body(
                fileName: fileName,
                contentType: videoMimeType(forPathExtension: (fileName as NSString).pathExtension),
                byteSize: byteSize,
                maxDurationSeconds: maxDurationSeconds,
                clientUploadId: clientUploadId,
                replaceUploadSessionId: replaceUploadSessionId
            )
        )
    }

    func cancelPrivateVideoUpload(clientUploadId: String, uploadSessionId: String) async throws {
        struct Body: Encodable { let clientUploadId: String; let uploadSessionId: String }
        let _: BasicOkResponse = try await delete("/api/mobile/stories/video-upload",
            body: Body(clientUploadId: clientUploadId, uploadSessionId: uploadSessionId))
    }

    func uploadVideoFile(
        fileURL: URL,
        upload: VideoUploadResponse,
        onRetry: ((String) -> Void)? = nil,
        maxChunkBytes: Int64 = 50 * 1024 * 1024,
        chunkController: AdaptiveTusChunkController? = nil,
        attemptId: String? = nil,
        unmeteredOnly: Bool = false,
        onFirstBytesSent: (@Sendable () -> Void)? = nil,
        onProgress: ((Double) -> Void)? = nil
    ) async throws -> String? {
        if upload.uploadProtocol == "vercel-blob" {
            guard let source = upload.source else {
                throw APIClientError.server("The media service did not provide a private upload target.", 0)
            }
            return try await uploadBlobVideoFile(
                fileURL: fileURL,
                source: source,
                unmeteredOnly: unmeteredOnly,
                onRetry: onRetry,
                onProgress: onProgress,
                onFirstBytesSent: onFirstBytesSent
            )
        }

        guard upload.uploadProtocol == "tus" else {
            throw APIClientError.server("The media service did not provide a supported upload.", 0)
        }

        try await uploadTusVideoFile(
            fileURL: fileURL,
            uploadURL: upload.uploadUrl,
            freshUpload: upload.freshUpload == true,
            attemptId: attemptId,
            unmeteredOnly: unmeteredOnly,
            onRetry: onRetry,
            maxChunkBytes: maxChunkBytes,
            chunkController: chunkController,
            onProgress: onProgress,
            onFirstBytesSent: onFirstBytesSent
        )
        return nil
    }

    private func uploadBlobVideoFile(
        fileURL: URL,
        source: ImageUploadPart,
        unmeteredOnly: Bool,
        onRetry: ((String) -> Void)?,
        onProgress: ((Double) -> Void)?,
        onFirstBytesSent: (@Sendable () -> Void)?
    ) async throws -> String? {
        let byteSize = try await StoryUploadFileIO.fileSize(at: fileURL)
        guard byteSize > 0, byteSize <= source.maxSizeBytes else {
            throw APIClientError.server("The prepared video does not match the upload target.", 0)
        }

        let isLimitedPath = NetworkQualityMonitor.shared.isLimitedPath
        let multipartThreshold = blobMultipartThresholdOverride ?? Int64(
            MediaControlConfig.shared.blobMultipartThresholdBytes(
                isLimited: isLimitedPath
            )
        )
        let multipartPartSize = blobMultipartPartSizeOverride ?? Int64(
            MediaControlConfig.shared.blobMultipartPartBytes(
                isLimited: isLimitedPath
            )
        )
        let multipartConcurrency = blobMultipartConcurrencyOverride ??
            MediaControlConfig.shared.blobMultipartConcurrency(
                isLimited: isLimitedPath
            )

        // Once an MPU has acknowledged parts, its geometry is part of that
        // transfer's identity. A path/policy change may alter defaults, but must
        // neither discard those receipts nor switch the upload to a single PUT.
        let existingMultipart = try await Self.loadBlobMultipartState(
            pathname: source.pathname, sourceByteSize: byteSize)
        if existingMultipart != nil || byteSize >= multipartThreshold {
            return try await uploadBlobVideoFileMultipart(
                fileURL: fileURL,
                byteSize: byteSize,
                source: source,
                partByteSize: existingMultipart?.partByteSize ?? multipartPartSize,
                unmeteredOnly: unmeteredOnly,
                concurrency: multipartConcurrency,
                onRetry: onRetry,
                onProgress: onProgress,
                onFirstBytesSent: onFirstBytesSent
            )
        }

        var lastError: Error?
        onProgress?(0)
        for attempt in 1...4 {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: source.uploadUrl)
                request.httpMethod = "PUT"
                request.allowsCellularAccess = !unmeteredOnly
                request.allowsExpensiveNetworkAccess = !unmeteredOnly
                request.allowsConstrainedNetworkAccess = !unmeteredOnly
                request.timeoutInterval = Self.largeVideoUploadTimeout
                request.setValue("Bearer \(source.clientToken)", forHTTPHeaderField: "Authorization")
                request.setValue(source.access ?? "private", forHTTPHeaderField: "x-vercel-blob-access")
                request.setValue(source.contentType, forHTTPHeaderField: "x-content-type")
                request.setValue(Self.vercelBlobApiVersion, forHTTPHeaderField: "x-api-version")
                request.setValue(blobRequestId(clientToken: source.clientToken), forHTTPHeaderField: "x-api-blob-request-id")
                request.setValue(String(attempt - 1), forHTTPHeaderField: "x-api-blob-request-attempt")
                request.setValue(String(byteSize), forHTTPHeaderField: "x-content-length")

                let (data, response) = try await foregroundBlobFileUploader(
                    request,
                    fileURL,
                    onFirstBytesSent
                )
                guard let http = response as? HTTPURLResponse,
                      200..<300 ~= http.statusCode else {
                    throw uploadError(data: data, response: response)
                }
                onProgress?(1)
                return nil
            } catch {
                lastError = error
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    throw CancellationError()
                }
                guard attempt < 4 else { break }
                onRetry?("blob_attempt_\(attempt)")
                try await Task.sleep(for: .milliseconds(700 * attempt))
            }
        }

        throw lastError ?? APIClientError.server("Video upload failed.", 0)
    }

    private func uploadBlobVideoFileMultipart(
        fileURL: URL,
        byteSize: Int64,
        source: ImageUploadPart,
        partByteSize: Int64,
        unmeteredOnly: Bool,
        concurrency: Int,
        onRetry: ((String) -> Void)?,
        onProgress: ((Double) -> Void)?,
        onFirstBytesSent: (@Sendable () -> Void)?
    ) async throws -> String {
        var state: BlobMultipartUploadState
        if let persistedState = try await Self.loadBlobMultipartState(
            pathname: source.pathname,
            sourceByteSize: byteSize,
            partByteSize: partByteSize
        ) {
            state = persistedState
        } else {
            state = try await createBlobMultipartUploadState(
                pathname: source.pathname,
                sourceByteSize: byteSize,
                partByteSize: partByteSize,
                source: source
            )
        }
        try await Self.saveBlobMultipartState(state)

        let partCount = Int((byteSize + partByteSize - 1) / partByteSize)
        var completedParts = Dictionary(
            uniqueKeysWithValues: state.completedParts.map { ($0.partNumber, $0) }
        )
        let completedByteCount = completedParts.keys.reduce(Int64(0)) { total, partNumber in
            total + Self.blobMultipartByteCount(
                partNumber: partNumber,
                totalByteSize: byteSize,
                partByteSize: partByteSize
            )
        }
        var uploadedBytes = completedByteCount
        onProgress?(Double(uploadedBytes) / Double(byteSize))
        if uploadedBytes > 0 {
            onRetry?("blob_multipart_resume_\(completedParts.count)_of_\(partCount)")
        }

        let missingPartNumbers = (1...partCount).filter { completedParts[$0] == nil }
        for batchStart in stride(
            from: 0,
            to: missingPartNumbers.count,
            by: concurrency
        ) {
            try Task.checkCancellation()
            let batch = Array(
                missingPartNumbers[
                    batchStart..<min(
                        batchStart + concurrency,
                        missingPartNumbers.count
                    )
                ]
            )
            let batchState = state
            try await withThrowingTaskGroup(
                of: BlobMultipartPart.self
            ) { group in
                for partNumber in batch {
                    group.addTask { @MainActor in
                        try await self.uploadBlobMultipartPart(
                            fileURL: fileURL,
                            byteSize: byteSize,
                            source: source,
                            state: batchState,
                            partNumber: partNumber,
                            partByteSize: partByteSize,
                            unmeteredOnly: unmeteredOnly,
                            onRetry: onRetry,
                            onFirstBytesSent: onFirstBytesSent
                        )
                    }
                }

                var firstBatchError: Error?
                while let result = await group.nextResult() {
                    switch result {
                    case .success(let part):
                        completedParts[part.partNumber] = part
                        uploadedBytes += Self.blobMultipartByteCount(
                            partNumber: part.partNumber,
                            totalByteSize: byteSize,
                            partByteSize: partByteSize
                        )
                        // Drain the whole batch even after one sibling fails so
                        // every acknowledged part reaches the durable checkpoint.
                        state.completedParts = completedParts.values.sorted {
                            $0.partNumber < $1.partNumber
                        }
                        try await Self.saveBlobMultipartState(state)
                        onProgress?(min(Double(uploadedBytes) / Double(byteSize), 0.99))
                    case .failure(let error):
                        if firstBatchError == nil {
                            firstBatchError = error
                        }
                    }
                }

                if let firstBatchError {
                    throw firstBatchError
                }
            }
        }

        let orderedParts = completedParts.values.sorted {
            $0.partNumber < $1.partNumber
        }
        guard orderedParts.count == partCount else {
            throw APIClientError.server("The resumable video upload is incomplete.", 0)
        }

        try await completeBlobMultipartUpload(
            source: source,
            state: state,
            parts: orderedParts,
            onRetry: onRetry
        )
        await Self.removeBlobMultipartState(pathname: source.pathname)
        onProgress?(1)
        return state.uploadId
    }

    private func createBlobMultipartUploadState(
        pathname: String,
        sourceByteSize: Int64,
        partByteSize: Int64,
        source: ImageUploadPart
    ) async throws -> BlobMultipartUploadState {
        var lastError: Error?
        for attempt in 1...4 {
            do {
                var request = blobMultipartRequest(
                    source: source,
                    action: "create"
                )
                request.setValue(String(attempt - 1), forHTTPHeaderField: "x-api-blob-request-attempt")
                let response: BlobMultipartCreateResponse = try await sendBlobMultipartRequest(
                    request,
                    responseType: BlobMultipartCreateResponse.self
                )
                return BlobMultipartUploadState(
                    pathname: pathname,
                    sourceByteSize: sourceByteSize,
                    partByteSize: partByteSize,
                    uploadId: response.uploadId,
                    key: response.key,
                    completedParts: []
                )
            } catch {
                lastError = error
                let statusCode = (error as? APIClientError)?.statusCode
                if statusCode.map({ [400, 401, 403, 404, 413, 422].contains($0) }) == true {
                    throw error
                }
                guard attempt < 4 else { break }
                try await Task.sleep(for: .milliseconds(700 * attempt + Int.random(in: 0...250)))
            }
        }
        throw lastError ?? APIClientError.server("Could not start the resumable video upload.", 0)
    }

    private func uploadBlobMultipartPart(
        fileURL: URL,
        byteSize: Int64,
        source: ImageUploadPart,
        state: BlobMultipartUploadState,
        partNumber: Int,
        partByteSize: Int64,
        unmeteredOnly: Bool,
        onRetry: ((String) -> Void)?,
        onFirstBytesSent: (@Sendable () -> Void)?
    ) async throws -> BlobMultipartPart {
        let partOffset = Int64(partNumber - 1) * partByteSize
        let partByteCount = min(partByteSize, byteSize - partOffset)
        let partData = try await Task.detached(priority: .utility) {
            try Self.fileChunkData(
                fileURL: fileURL,
                offset: partOffset,
                length: partByteCount
            )
        }.value

        var lastError: Error?
        for attempt in 1...4 {
            try Task.checkCancellation()
            do {
                var request = blobMultipartRequest(
                    source: source,
                    action: "upload"
                )
                request.allowsCellularAccess = !unmeteredOnly
                request.allowsExpensiveNetworkAccess = !unmeteredOnly
                request.allowsConstrainedNetworkAccess = !unmeteredOnly
                request.setValue(
                    Self.encodeURIComponent(state.key),
                    forHTTPHeaderField: "x-mpu-key"
                )
                request.setValue(state.uploadId, forHTTPHeaderField: "x-mpu-upload-id")
                request.setValue(String(partNumber), forHTTPHeaderField: "x-mpu-part-number")
                request.setValue(String(partData.count), forHTTPHeaderField: "x-content-length")
                request.setValue(String(attempt - 1), forHTTPHeaderField: "x-api-blob-request-attempt")

                let (data, response) = try await foregroundBlobDataUploader(
                    request,
                    partData,
                    onFirstBytesSent
                )
                guard let http = response as? HTTPURLResponse,
                      200..<300 ~= http.statusCode else {
                    throw uploadError(data: data, response: response)
                }
                let result = try decoder.decode(BlobMultipartPartResponse.self, from: data)
                guard !result.etag.isEmpty else {
                    throw APIClientError.invalidResponse
                }
                return BlobMultipartPart(partNumber: partNumber, etag: result.etag)
            } catch {
                lastError = error
                let statusCode = (error as? APIClientError)?.statusCode
                if statusCode.map({ [400, 401, 403, 404, 413, 422].contains($0) }) == true {
                    throw error
                }
                guard attempt < 4 else { break }
                onRetry?("blob_part_\(partNumber)_attempt_\(attempt)")
                try await Task.sleep(for: .milliseconds(700 * attempt + Int.random(in: 0...250)))
            }
        }

        throw lastError ?? APIClientError.server("Video upload failed.", 0)
    }

    private func completeBlobMultipartUpload(
        source: ImageUploadPart,
        state: BlobMultipartUploadState,
        parts: [BlobMultipartPart],
        onRetry: ((String) -> Void)?
    ) async throws {
        let body = try encoder.encode(parts)
        var lastError: Error?

        for attempt in 1...4 {
            do {
                var request = blobMultipartRequest(source: source, action: "complete")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(
                    Self.encodeURIComponent(state.key),
                    forHTTPHeaderField: "x-mpu-key"
                )
                request.setValue(state.uploadId, forHTTPHeaderField: "x-mpu-upload-id")
                request.httpBody = body
                _ = try await sendBlobMultipartRequest(
                    request,
                    responseType: BlobMultipartCompleteResponse.self
                )
                return
            } catch {
                lastError = error
                let statusCode = (error as? APIClientError)?.statusCode
                if statusCode.map({ [400, 401, 403, 404, 413, 422].contains($0) }) == true {
                    throw error
                }
                guard attempt < 4 else { break }
                onRetry?("blob_complete_attempt_\(attempt)")
                try await Task.sleep(for: .milliseconds(700 * attempt + Int.random(in: 0...250)))
            }
        }
        throw lastError ?? APIClientError.server("Could not finalize the video upload.", 0)
    }

    private func blobMultipartRequest(
        source: ImageUploadPart,
        action: String
    ) -> URLRequest {
        var components = URLComponents(url: source.uploadUrl, resolvingAgainstBaseURL: false)!
        components.path = "/mpu"
        components.queryItems = [URLQueryItem(name: "pathname", value: source.pathname)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.largeVideoUploadTimeout
        request.setValue("Bearer \(source.clientToken)", forHTTPHeaderField: "Authorization")
        request.setValue(source.access ?? "private", forHTTPHeaderField: "x-vercel-blob-access")
        request.setValue(source.contentType, forHTTPHeaderField: "x-content-type")
        request.setValue(Self.vercelBlobApiVersion, forHTTPHeaderField: "x-api-version")
        request.setValue(blobRequestId(clientToken: source.clientToken), forHTTPHeaderField: "x-api-blob-request-id")
        request.setValue("0", forHTTPHeaderField: "x-api-blob-request-attempt")
        request.setValue(action, forHTTPHeaderField: "x-mpu-action")
        return request
    }

    private func sendBlobMultipartRequest<Response: Decodable>(
        _ request: URLRequest,
        responseType: Response.Type
    ) async throws -> Response {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              200..<300 ~= http.statusCode else {
            throw uploadError(data: data, response: response)
        }
        return try decoder.decode(Response.self, from: data)
    }

    private static func blobMultipartByteCount(
        partNumber: Int,
        totalByteSize: Int64,
        partByteSize: Int64
    ) -> Int64 {
        let offset = Int64(partNumber - 1) * partByteSize
        return max(0, min(partByteSize, totalByteSize - offset))
    }

    nonisolated private static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    nonisolated private static func blobMultipartStateURL(pathname: String) -> URL {
        let digest = SHA256.hash(data: Data(pathname.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UBEYE", isDirectory: true)
            .appendingPathComponent("blob-multipart", isDirectory: true)
            .appendingPathComponent("\(digest).json")
    }

    private static func loadBlobMultipartState(
        pathname: String,
        sourceByteSize: Int64,
        partByteSize: Int64? = nil
    ) async throws -> BlobMultipartUploadState? {
        await Task.detached(priority: .utility) {
            let url = blobMultipartStateURL(pathname: pathname)
            guard let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(BlobMultipartUploadState.self, from: data),
                  state.pathname == pathname,
                  state.sourceByteSize == sourceByteSize,
                  let storedPartSize = state.partByteSize, storedPartSize > 0,
                  partByteSize == nil || storedPartSize == partByteSize else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return state
        }.value
    }

    private static func saveBlobMultipartState(
        _ state: BlobMultipartUploadState
    ) async throws {
        try await Task.detached(priority: .utility) {
            let url = blobMultipartStateURL(pathname: state.pathname)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
        }.value
    }

    private static func removeBlobMultipartState(pathname: String) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(
                at: blobMultipartStateURL(pathname: pathname)
            )
        }.value
    }

    private static func stageBlobUploadFile(_ sourceURL: URL) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let rootURL = FileManager.default
                .urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("UBEYE", isDirectory: true)
                .appendingPathComponent("background-tus", isDirectory: true)
            try FileManager.default.createDirectory(
                at: rootURL,
                withIntermediateDirectories: true
            )

            let pathExtension = sourceURL.pathExtension
            let suffix = pathExtension.isEmpty ? ".upload" : ".\(pathExtension)"
            let stagedURL = rootURL.appendingPathComponent(
                "blob-\(UUID().uuidString.lowercased())\(suffix)"
            )
            do {
                // A hard link is effectively free on-device and remains valid when
                // the background transport removes its disposable pathname.
                try FileManager.default.linkItem(at: sourceURL, to: stagedURL)
            } catch {
                // Fall back to a physical copy if the source and cache directories
                // ever reside on different volumes.
                try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
            }
            return stagedURL
        }.value
    }

    private func uploadTusVideoFile(
        fileURL: URL,
        uploadURL: URL,
        freshUpload: Bool,
        attemptId: String?,
        unmeteredOnly: Bool,
        onRetry: ((String) -> Void)?,
        maxChunkBytes: Int64,
        chunkController: AdaptiveTusChunkController?,
        onProgress: ((Double) -> Void)?,
        onFirstBytesSent: (@Sendable () -> Void)?
    ) async throws {
        let totalBytes = try await StoryUploadFileIO.fileSize(at: fileURL)
        let restoredTransfer = try await backgroundTusTransport.waitForRestoredTransfer(
            attemptID: attemptId, uploadURL: uploadURL, allowMetered: !unmeteredOnly)
        let headStarted = Date()
        // Consume the hint once, including calls that fail before sending. A
        // reused response in this process must never restart an uncertain PATCH.
        let startsAtZero = !restoredTransfer && freshUpload && freshTusStarts.count < 200 && freshTusStarts.insert(uploadURL).inserted
        var offset = startsAtZero ? 0 : try await tusUploadOffsetWithRetry(
            uploadURL: uploadURL, onRetry: onRetry
        )
        if let attemptId { MediaPerformance.measure("video_upload_phase attempt=\(attemptId) phase=tus_initial_offset bytes=\(totalBytes) fresh=\(startsAtZero)", since: headStarted) }
        guard offset >= 0, offset <= totalBytes else {
            throw APIClientError.server("The media service returned an invalid upload offset.", 0)
        }

        var lastError: Error?
        let maxAttempts = 4
        let stagingBufferBytes = Int(
            min(max(maxChunkBytes, 256 * 1024), 4 * 1024 * 1024)
        )
        onProgress?(Double(offset) / Double(totalBytes))
        if offset > 0 {
            onRetry?("resume_offset_\(offset)")
        }

        while offset < totalBytes {
            try Task.checkCancellation()
            for attempt in 1...maxAttempts {
                if attempt > 1 {
                    offset = try await tusUploadOffsetWithRetry(
                        uploadURL: uploadURL,
                        onRetry: onRetry
                    )
                    guard offset >= 0, offset <= totalBytes else {
                        throw APIClientError.server("The media service returned an invalid upload offset.", 0)
                    }
                    onProgress?(Double(offset) / Double(totalBytes))
                    if offset >= totalBytes {
                        onProgress?(1)
                        return
                    }
                    onRetry?("offset_\(offset)")
                }

                // The delegate enqueues each subsequent PATCH while handling the
                // background session event; foreground resumption is not required.
                let chunkBytes = tusChunkUploader == nil
                    ? TusUploadChunkPolicy.backgroundLength(remaining: totalBytes - offset)
                    : (chunkController?.nextLength(remaining: totalBytes - offset)
                        ?? min(TusUploadChunkPolicy.limit(maxChunkBytes), totalBytes - offset))
                let chunkOffset = offset
                let stagingStarted = Date()
                let chunkFileURL = try await Self.stageTusUploadBody(
                    fileURL: fileURL,
                    uploadURL: uploadURL,
                    offset: chunkOffset,
                    length: chunkBytes,
                    bufferBytes: stagingBufferBytes
                )
                if let attemptId { MediaPerformance.measure("video_upload_phase attempt=\(attemptId) phase=chunk_stage bytes=\(chunkBytes)", since: stagingStarted) }
                let usesInjectedTransport = tusChunkUploader != nil
                defer {
                    if usesInjectedTransport {
                        try? FileManager.default.removeItem(at: chunkFileURL)
                    }
                }

                let transferStarted = ProcessInfo.processInfo.systemUptime
                do {
                    var request = URLRequest(url: uploadURL)
                    request.httpMethod = "PATCH"
                    request.allowsCellularAccess = !unmeteredOnly
                    request.allowsExpensiveNetworkAccess = !unmeteredOnly
                    request.allowsConstrainedNetworkAccess = !unmeteredOnly
                    request.timeoutInterval = BackgroundTusUploadTransport.uploadTimeout
                    request.setValue("1.0.0", forHTTPHeaderField: "Tus-Resumable")
                    request.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
                    request.setValue("application/offset+octet-stream", forHTTPHeaderField: "Content-Type")

                    let data: Data
                    let response: URLResponse
                    if let tusChunkUploader {
                        (data, response) = try await tusChunkUploader(request, chunkFileURL)
                    } else {
                        (data, response) = try await backgroundTusTransport.upload(
                            request: request,
                            bodyFileURL: chunkFileURL,
                            onProgress: onProgress,
                            onFirstBytesSent: onFirstBytesSent,
                            chain: BackgroundTusUploadTransport.ChunkChain(
                                sourceURL: fileURL, uploadURL: uploadURL,
                                totalBytes: totalBytes, offset: chunkOffset, length: chunkBytes,
                                limit: TusUploadChunkPolicy.limit(maxChunkBytes),
                                bufferBytes: stagingBufferBytes, controller: chunkController, attemptId: attemptId,
                                unmeteredOnly: unmeteredOnly
                            )
                        )
                    }

                    guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
                        throw uploadError(data: data, response: response)
                    }

                    let expectedOffset = usesInjectedTransport ? offset + chunkBytes : totalBytes
                    guard let nextOffset = Int64(http.value(forHTTPHeaderField: "Upload-Offset") ?? ""),
                          nextOffset == expectedOffset,
                          nextOffset <= totalBytes else {
                        throw APIClientError.uploadResponse("The media service returned an uncertain upload offset.", 409, nil)
                    }
                    if usesInjectedTransport { chunkController?.accepted(bytes: chunkBytes, seconds: ProcessInfo.processInfo.systemUptime - transferStarted) }
                    offset = nextOffset
                    onProgress?(Double(offset) / Double(totalBytes))
                    break
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    if usesInjectedTransport { chunkController?.failed() }
                    lastError = error
                    guard MediaUploadRetryPolicy.isRetryable(error),
                          MediaUploadRetryPolicy.delay(attempt: attempt, error: error) <= 120, attempt < maxAttempts else {
                        throw lastError ?? APIClientError.server("Video upload failed.", 0)
                    }
                    onRetry?("attempt_\(attempt)")
                    try await Task.sleep(for: .seconds(MediaUploadRetryPolicy.delay(attempt: attempt, error: error)))
                }
            }
        }
        onProgress?(1)
    }

    static func stageTusUploadBody(
        fileURL: URL,
        uploadURL: URL,
        offset: Int64,
        length: Int64,
        bufferBytes: Int
    ) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let rootURL = FileManager.default
                .urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("UBEYE", isDirectory: true)
                .appendingPathComponent("background-tus", isDirectory: true)
            try FileManager.default.createDirectory(
                at: rootURL,
                withIntermediateDirectories: true
            )
            let uploadKey = SHA256.hash(data: Data(uploadURL.absoluteString.utf8))
                .prefix(8)
                .map { String(format: "%02x", $0) }
                .joined()
            let stagedURL = rootURL.appendingPathComponent(
                "\(uploadKey)-\(offset)-\(UUID().uuidString.lowercased()).upload"
            )

            let sourceBytes = (try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value
            if offset == 0, sourceBytes == length {
                do {
                    try FileManager.default.linkItem(at: fileURL, to: stagedURL)
                    return stagedURL
                } catch {
                    // Use a streamed copy when the source volume cannot be linked.
                }
            }

            FileManager.default.createFile(atPath: stagedURL.path, contents: nil)
            let input = try FileHandle(forReadingFrom: fileURL)
            let output = try FileHandle(forWritingTo: stagedURL)
            do {
                try input.seek(toOffset: UInt64(offset))
                var remaining = length
                while remaining > 0 {
                    try Task.checkCancellation()
                    let requestedBytes = Int(min(Int64(bufferBytes), remaining))
                    guard let data = try input.read(upToCount: requestedBytes),
                          !data.isEmpty else {
                        throw APIClientError.invalidResponse
                    }
                    try output.write(contentsOf: data)
                    remaining -= Int64(data.count)
                }
                try output.synchronize()
                try input.close()
                try output.close()
                return stagedURL
            } catch {
                try? input.close()
                try? output.close()
                try? FileManager.default.removeItem(at: stagedURL)
                throw error
            }
        }.value
    }

    private func tusUploadOffsetWithRetry(
        uploadURL: URL,
        onRetry: ((String) -> Void)?
    ) async throws -> Int64 {
        var lastError: Error?

        for attempt in 1...4 {
            try Task.checkCancellation()
            do {
                return try await tusUploadOffset(uploadURL: uploadURL)
            } catch {
                if !MediaUploadRetryPolicy.isRetryable(error) || MediaUploadRetryPolicy.delay(attempt: attempt, error: error) > 120 {
                    throw error
                }

                lastError = error
                guard attempt < 4 else {
                    break
                }
                onRetry?("head_attempt_\(attempt)")
                try await Task.sleep(for: .seconds(MediaUploadRetryPolicy.delay(attempt: attempt, error: error)))
            }
        }

        throw lastError ?? APIClientError.server("Could not resume video upload.", 0)
    }

    private static func stageTusChunk(
        _ data: Data,
        uploadURL: URL,
        offset: Int64
    ) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let rootURL = FileManager.default
                .urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("UBEYE", isDirectory: true)
                .appendingPathComponent("background-tus", isDirectory: true)
            try FileManager.default.createDirectory(
                at: rootURL,
                withIntermediateDirectories: true
            )
            let uploadKey = SHA256.hash(data: Data(uploadURL.absoluteString.utf8))
                .prefix(8)
                .map { String(format: "%02x", $0) }
                .joined()
            let fileURL = rootURL.appendingPathComponent(
                "\(uploadKey)-\(offset)-\(UUID().uuidString.lowercased()).chunk"
            )
            try data.write(to: fileURL, options: .atomic)
            return fileURL
        }.value
    }

    private func tusUploadOffset(uploadURL: URL) async throws -> Int64 {
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "HEAD"
        request.timeoutInterval = Self.largeVideoUploadTimeout
        request.setValue("1.0.0", forHTTPHeaderField: "Tus-Resumable")

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw APIClientError.uploadResponse("Could not resume video upload.", (response as? HTTPURLResponse)?.statusCode ?? 0,
                MediaUploadRetryPolicy.retryAfter((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")))
        }

        guard let offset = Int64(http.value(forHTTPHeaderField: "Upload-Offset") ?? "") else {
            throw APIClientError.server("The media service returned an invalid upload offset.", http.statusCode)
        }

        return offset
    }

    nonisolated private static func fileChunkData(fileURL: URL, offset: Int64, length: Int64) throws -> Data {
        let input = try FileHandle(forReadingFrom: fileURL)
        defer {
            try? input.close()
        }
        try input.seek(toOffset: UInt64(offset))

        var data = Data()
        data.reserveCapacity(Int(length))
        var remainingBytes = length
        while remainingBytes > 0 {
            let chunk = try input.read(upToCount: Int(min(1024 * 1024, remainingBytes))) ?? Data()
            if chunk.isEmpty {
                break
            }
            data.append(chunk)
            remainingBytes -= Int64(chunk.count)
        }

        guard data.count > 0 else {
            throw APIClientError.invalidResponse
        }

        return data
    }

    private func uploadError(data: Data, response: URLResponse) -> APIClientError {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let detail = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return APIClientError.uploadResponse(
            detail?.isEmpty == false ? "Video upload failed: \(detail!)" : "Video upload failed.",
            statusCode, MediaUploadRetryPolicy.retryAfter((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"))
        )
    }

    func completeVideoStory(
        upload: VideoUploadResponse,
        fileURL: URL,
        checksum: String,
        uploadId: String?,
        poster: PreparedImageDerivativeUpload?,
        caption: String,
        brandTags: String,
        textOverlay: String,
        textOverlayPositionX: Double,
        textOverlayPositionY: Double,
        linkLabel: String,
        linkUrl: String,
        linkOverlayPositionX: Double,
        linkOverlayPositionY: Double,
        quoteReplyId: String,
        quoteReplyPositionX: Double,
        quoteReplyPositionY: Double,
        durationMs: Int?,
        draftSubmittedAt: Date? = nil
    ) async throws -> StoryUploadResponse {
        struct Body: Encodable {
            let uid: String
            let draftSubmittedAt: String?
            let uploadSessionId: String?
            let contentType: String
            let byteSize: Int64
            let checksum: String
            let uploadId: String?
            let durationMs: Int?
            let poster: PreparedImageDerivativeUpload?
            let caption: String
            let brandTags: String
            let stickers: String
            let textOverlays: String
            let textOverlayPositionX: String
            let textOverlayPositionY: String
            let linkLabel: String
            let linkUrl: String
            let linkOverlayPositionX: String
            let linkOverlayPositionY: String
            let quoteReplyId: String
            let quoteReplyPositionX: String
            let quoteReplyPositionY: String
        }

        let byteSize = try await StoryUploadFileIO.fileSize(at: fileURL)
        return try await post(
            "/api/mobile/stories/video-complete",
            body: Body(
                uid: upload.uid,
                draftSubmittedAt: draftSubmittedAt.map { ISO8601DateFormatter().string(from: $0) },
                uploadSessionId: upload.uploadSessionId,
                contentType: videoMimeType(for: fileURL),
                byteSize: byteSize,
                checksum: checksum,
                uploadId: uploadId,
                durationMs: durationMs,
                poster: poster,
                caption: caption,
                brandTags: brandTags,
                stickers: "",
                textOverlays: textOverlay,
                textOverlayPositionX: String(format: "%.2f", textOverlayPositionX),
                textOverlayPositionY: String(format: "%.2f", textOverlayPositionY),
                linkLabel: linkLabel,
                linkUrl: linkUrl,
                linkOverlayPositionX: String(format: "%.2f", linkOverlayPositionX),
                linkOverlayPositionY: String(format: "%.2f", linkOverlayPositionY),
                quoteReplyId: quoteReplyId,
                quoteReplyPositionX: String(format: "%.2f", quoteReplyPositionX),
                quoteReplyPositionY: String(format: "%.2f", quoteReplyPositionY)
            )
        )
    }

    private func videoMimeType(for fileURL: URL) -> String {
        videoMimeType(forPathExtension: fileURL.pathExtension)
    }

    private func videoMimeType(forPathExtension pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "mov", "qt":
            return "video/quicktime"
        case "m4v":
            return "video/x-m4v"
        case "mp4":
            return "video/mp4"
        default:
            return "video/mp4"
        }
    }

    private func imagePixelDimensions(_ fileURL: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }

        let width = properties[kCGImagePropertyPixelWidth] as? NSNumber
        let height = properties[kCGImagePropertyPixelHeight] as? NSNumber

        guard let width, let height, width.intValue > 0, height.intValue > 0 else {
            return nil
        }

        return (width.intValue, height.intValue)
    }

    private func blobRequestId(clientToken: String) -> String {
        let segments = clientToken.split(separator: "_")
        let storeId = segments.count > 3 ? String(segments[3]) : "ios"
        let milliseconds = Int(Date().timeIntervalSince1970 * 1_000)
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

        return "\(storeId):\(milliseconds):\(suffix)"
    }

    func waitForStoryLive(storyId: String) async -> StoryReadinessResult {
        for attempt in 0..<60 {
            guard !Task.isCancelled else { return .timedOut }
            let generation = StoryReadinessSignals.shared.generation(for: storyId)
            let status: StoryStatusResponse? = try? await get("/api/mobile/stories/\(storyId)/status")
            if let story = status?.story,
               let result = StoryReadinessPolicy.terminalResult(for: story) {
                return result
            }

            let boundedMilliseconds = StoryReadinessPollingPolicy.delayMilliseconds(
                requestedMilliseconds: status?.story.pollAfterMs,
                attempt: attempt
            )
            let jitter = Int.random(in: 0...max(1, boundedMilliseconds / 5))
            await StoryReadinessSignals.shared.wait(storyId: storyId, after: generation,
                milliseconds: boundedMilliseconds + jitter)
        }
        return .timedOut
    }

    private func fetchStoryStackFromNetwork(storyId: String) async throws -> StoryStackResponse {
        let revision = storyStackRequestRevision(for: storyId)
        let networkInterval = MediaPerformance.beginInterval("story_stack_network id=\(storyId)")
        do {
            let response: StoryStackResponse = try await get("/api/mobile/stories/\(storyId)")
            guard !Task.isCancelled, revision == storyStackRequestRevision(for: storyId) else { throw CancellationError() }
            storyStackCache[storyId] = response
            storyStackRefreshedAt[storyId] = Date()
            if let namespace = cacheNamespace {
                Task(priority: .utility) { [responseCache] in
                    await responseCache.writeStoryStack(response, namespace: namespace,
                        key: "story-stack-\(storyId)", revision: revision.value)
                }
            }
            MediaPerformance.endInterval(networkInterval, event: "story_stack_network id=\(storyId)")
            return response
        } catch {
            MediaPerformance.cancelInterval(networkInterval, reason: "failed")
            throw error
        }
    }

    private func cachedStoryStack(storyId: String) async -> StoryStackResponse? {
        let revision = storyStackRequestRevision(for: storyId)
        guard let cacheNamespace else {
            return nil
        }

        guard let response = await responseCache.readStoryStack(
            StoryStackResponse.self,
            namespace: cacheNamespace,
            key: storyStackCacheKey(storyId),
            revision: revision.value,
            maxAge: storyStackDiskCacheMaxAge
        ) else {
            MediaPerformance.mark("story_stack_disk_cache_miss id=\(storyId)")
            return nil
        }

        guard !Task.isCancelled, self.cacheNamespace == cacheNamespace,
              revision == storyStackRequestRevision(for: storyId) else { return nil }
        MediaImageCache.shared.registerPosterDeliveries(from: response, namespace: mediaCacheNamespace)
        MediaPerformance.mark("story_stack_disk_cache_hit id=\(storyId)")
        return response
    }

    private func saveFeedToDisk(_ response: MobileFeedResponse, namespace cacheNamespace: String, revision: UInt64) async {
        await responseCache.writeFeed(response, namespace: cacheNamespace, revision: revision)
        MediaPerformance.mark("feed_disk_cache_write")
    }

    private func cacheInitialStoryStacks(_ stacks: [String: StoryStackResponse]?, source: String) {
        guard let stacks, !stacks.isEmpty else {
            return
        }

        let cachedAt = Date()
        stacks.forEach { storyId, response in
            storyStackCache[storyId] = response
            storyStackRefreshedAt[storyId] = cachedAt
        }
        MediaPerformance.mark("story_stack_manifest_cache source=\(source) count=\(stacks.count)")
    }

    private func saveInitialStoryStacksToDisk(_ stacks: [String: StoryStackResponse]?, namespace cacheNamespace: String,
                                             revisions: [String: StoryStackRequestRevision]) async {
        guard let stacks, !stacks.isEmpty else {
            return
        }

        for (storyId, response) in stacks {
            guard let revision = revisions[storyId], !Task.isCancelled,
                  revision == storyStackRequestRevision(for: storyId) else { continue }
            await responseCache.writeStoryStack(response, namespace: cacheNamespace,
                key: storyStackCacheKey(storyId), revision: revision.value)
        }
        MediaPerformance.mark("story_stack_manifest_disk_write count=\(stacks.count)")
    }

    private func saveStoryStackToDisk(_ response: StoryStackResponse, storyId: String) async {
        guard let cacheNamespace else {
            return
        }

        let revision = storyStackRequestRevision(for: storyId)
        await responseCache.writeStoryStack(response, namespace: cacheNamespace,
            key: storyStackCacheKey(storyId), revision: revision.value)
        MediaPerformance.mark("story_stack_disk_cache_write id=\(storyId)")
    }

    private func request<T: Decodable>(_ path: String, method: String, queryItems: [URLQueryItem] = [], body: Data?) async throws -> T {
        var request = try makeRequest(path: path, method: method, queryItems: queryItems)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return try await send(request)
    }

    private func makeRequest(path: String, method: String, queryItems: [URLQueryItem] = []) throws -> URLRequest {
        try Task.checkCancellation()
        guard let baseURL else {
            throw APIClientError.invalidBaseURL
        }

        var components = URLComponents(url: baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems.isEmpty ? nil : queryItems

        guard let url = components?.url else {
            throw APIClientError.invalidBaseURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(deviceId(), forHTTPHeaderField: "X-Device-Id")
        request.setValue(Self.mediaPipelineVersion, forHTTPHeaderField: "X-UBEYE-Media-Pipeline")
        if !mediaConfigBuild.isEmpty, mediaConfigBuild != "unknown" {
            request.setValue(mediaConfigBuild, forHTTPHeaderField: "X-UBEYE-App-Build")
        }
        if let authToken {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let startedAt = Date()
        let identity = feedSessionIdentity
        let configGeneration = mediaConfigScopeGeneration
        let configRevision = mediaConfigRevision
        try Task.checkCancellation()
        let (data, http) = try await transport.data(for: request, feedRevision: feedTransportRevision)
        guard identity == feedSessionIdentity, configGeneration == mediaConfigScopeGeneration else { throw CancellationError() }
        let requestPath = request.url?.path ?? "unknown"
        if requestPath != "/api/mobile/performance-events" {
            MediaPerformance.measure("api_request path=\(requestPath) status=\(http.statusCode)", since: startedAt)
            if let serverTiming = http.value(forHTTPHeaderField: "Server-Timing"), !serverTiming.isEmpty {
                MediaPerformance.mark("api_server_timing path=\(requestPath) \(serverTiming)")
            }
        }

        if !(200..<300).contains(http.statusCode) && http.statusCode != 304 {
            let envelope = try? await transport.decode(APIErrorEnvelope.self, from: data)
            throw APIClientError.server(envelope?.error ?? "The server returned HTTP \(http.statusCode).", http.statusCode)
        }

        if request.httpMethod != "GET", Self.mutationChangesFeed(path: requestPath, method: request.httpMethod ?? "") {
            invalidateMobileFeedCache()
        }
        let decodeStartedAt = Date()
        let value = try await transport.decode(T.self, from: data)
        guard identity == feedSessionIdentity, configGeneration == mediaConfigScopeGeneration else { throw CancellationError() }
        // Only accepted, account-scoped responses may install transport credentials.
        if let feed = value as? MobileFeedResponse {
            MediaImageCache.shared.registerPosterDeliveries(from: feed, namespace: mediaCacheNamespace)
        } else if let page = value as? MobileFeedPageResponse {
            MediaImageCache.shared.registerPosterDeliveries(from: page,
                viewerId: openingDescriptorViewerId ?? accountIdentifier, namespace: mediaCacheNamespace)
        } else if let stack = value as? StoryStackResponse {
            MediaImageCache.shared.registerPosterDeliveries(from: stack, namespace: mediaCacheNamespace)
        }
        if requestPath == "/api/mobile/feed", configRevision == mediaConfigRevision {
            if let feed = value as? MobileFeedResponse { acceptFeedMediaConfig(feed.mediaConfig) }
            else if let page = value as? MobileFeedPageResponse { acceptFeedMediaConfig(page.mediaConfig) }
        }
        if requestPath != "/api/mobile/performance-events" {
            MediaPerformance.measure("api_decode path=\(requestPath) bytes=\(data.count)", since: decodeStartedAt)
        }
        return value
    }

    private static func mutationChangesFeed(path: String, method: String) -> Bool {
        if ["/api/mobile/follows", "/api/mobile/blocks", "/api/mobile/account",
            "/api/mobile/account/avatar", "/api/mobile/account/avatar/reposition",
            "/api/mobile/stories/image-complete", "/api/mobile/stories/video-complete"].contains(path) { return true }
        return method == "DELETE" && path.hasPrefix("/api/mobile/stories/")
            && path.split(separator: "/").count == 4
    }

    private func deviceId() -> String {
        if let stored = UserDefaults.standard.string(forKey: Self.deviceIdKey) {
            return stored
        }

        let next = "ios-\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(next, forKey: Self.deviceIdKey)
        return next
    }

    private func appendField(_ name: String, _ value: String, boundary: String, to body: inout Data) {
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        body.append("\(value)\r\n".data(using: .utf8)!)
    }

    private func appendFile(fieldName: String, fileName: String, mimeType: String, data: Data, boundary: String, to body: inout Data) {
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n".data(using: .utf8)!)
    }

    private static func usableBaseURL(from storedBaseURL: String?) -> String {
        let trimmed = storedBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if trimmed.isEmpty {
            return productionBaseURL
        }

        return trimmed
    }

    private var cacheNamespace: String? {
        guard let authToken, !authToken.isEmpty else {
            return nil
        }

        let seed = "\(baseURLString)|\(accountIdentifier ?? "")|\(authToken)"
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func storyStackCacheKey(_ storyId: String) -> String {
        "story-stack-\(storyId)"
    }
}
