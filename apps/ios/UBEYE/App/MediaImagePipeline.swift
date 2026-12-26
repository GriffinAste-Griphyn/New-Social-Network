import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MetricKit
import Network
import os
import SwiftUI
import UIKit

enum MediaFileKind: String {
    case image
    case video
}

func isHTTPStreamingPlaylist(_ url: URL) -> Bool {
    url.pathExtension.lowercased() == "m3u8"
}

/// Media content and credentials have separate lifetimes. Only our immutable
/// media routes may reuse bytes after their access token rotates; rendition and
/// version parameters remain part of the identity, as does the account/origin.
struct MediaAssetIdentity: Hashable, Sendable {
    let namespace: String
    let resource: String

    init(url: URL, namespace: String) {
        self.namespace = namespace
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if url.scheme == "https", url.path.hasPrefix("/api/story-media/") {
            let queryItems = parts?.queryItems?.filter { $0.name.lowercased() != "token" }
                .sorted { $0.name == $1.name ? ($0.value ?? "") < ($1.value ?? "") : $0.name < $1.name }
            parts?.queryItems = queryItems
            if parts?.queryItems?.isEmpty == true { parts?.queryItems = nil }
        }
        resource = parts?.url?.absoluteString ?? url.absoluteString
    }

    var cacheKey: String {
        SHA256.hash(data: Data("\(namespace)|\(resource)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// Synchronous scope capture prevents an actor hop from borrowing a new
/// account's namespace while an old request is still completing.
final class MediaCacheScope: @unchecked Sendable {
    static let shared = MediaCacheScope()
    private let lock = NSLock()
    private var value = "anonymous"
    var namespace: String { lock.lock(); defer { lock.unlock() }; return value }
    @discardableResult
    func activate(_ namespace: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard value != namespace else { return false }
        value = namespace
        return true
    }
}

actor MediaFileDiskCache {
    static let shared = MediaFileDiskCache()

    private let rootURL: URL
    private let fileManager = FileManager.default
    private let minimumAvailableCapacity: Int64
    private let maximumBytesOverride: Int?
    private struct CacheRecord { let size: Int; var modifiedAt: Date }
    private var records: [URL: CacheRecord] = [:]
    private var didLoadIndex = false
    private let maximumRemovalsPerPass = 32
    private var maxCacheBytes: Int {
        maximumBytesOverride ?? MediaControlConfig.shared.mediaFileCacheMaxBytes
    }

    init(rootURL: URL? = nil, maximumBytes: Int? = nil,
         minimumAvailableCapacity: Int64 = 512 * 1024 * 1024) {
        self.rootURL = rootURL ?? FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UBEYE", isDirectory: true)
            .appendingPathComponent("media-cache", isDirectory: true)
        self.maximumBytesOverride = maximumBytes
        self.minimumAvailableCapacity = minimumAvailableCapacity
    }

    func cachedFileURL(for url: URL, namespace: String = MediaCacheScope.shared.namespace) -> URL? {
        let fileURLs = candidateFileURLs(for: url, namespace: namespace)

        for fileURL in fileURLs where fileManager.fileExists(atPath: fileURL.path) {
            // Touch the in-memory LRU without a synchronous filesystem write on
            // every visible read. Persisted dates are updated during writes.
            if var record = records[fileURL] { record.modifiedAt = Date(); records[fileURL] = record }
            MediaPerformance.mark("media_file_cache_hit url=\(url.lastPathComponent)")
            return fileURL
        }

        return nil
    }

    func hasCachedFile(for url: URL) -> Bool {
        candidateFileURLs(for: url, namespace: MediaCacheScope.shared.namespace).contains { fileManager.fileExists(atPath: $0.path) }
    }

    func playbackURL(for url: URL) -> URL {
        cachedFileURL(for: url) ?? url
    }

    // URL eligibility never reads cache state. Keep HLS startup independent of
    // synchronous writes and pruning occupying this actor.
    nonisolated func supportsPersistence(url: URL, kind: MediaFileKind) -> Bool {
        shouldPersist(url: url, kind: kind)
    }

    func removeAll() {
        try? fileManager.removeItem(at: rootURL)
        records.removeAll()
        didLoadIndex = false
    }

    @discardableResult
    func storeLocalFile(sourceURL: URL, for url: URL, kind: MediaFileKind, namespace: String = MediaCacheScope.shared.namespace) async -> URL? {
        guard canStoreLocalFile(for: url, kind: kind) else {
            MediaPerformance.mark("media_file_cache_skip kind=\(kind.rawValue) url=\(url.lastPathComponent)")
            return nil
        }

        if let cached = cachedFileURL(for: url, namespace: namespace) { return cached }
        let startedAt = Date()
        let sourceBytes = ((try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard prepareCapacity(forAdditionalBytes: sourceBytes) else {
            MediaPerformance.mark("media_file_cache_skip kind=\(kind.rawValue) reason=storage_pressure")
            return nil
        }
        let finalURL = fileURL(
            for: url,
            contentType: contentType(forLocalFile: sourceURL, kind: kind), namespace: namespace
        )

        do {
            try fileManager.createDirectory(
                at: finalURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: finalURL)
            try fileManager.copyItem(at: sourceURL, to: finalURL)
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
            records[finalURL] = CacheRecord(size: sourceBytes, modifiedAt: Date())
            pruneIfNeeded()
            MediaPerformance.measure("media_file_cache_write kind=\(kind.rawValue) url=\(url.lastPathComponent)", since: startedAt)
            return finalURL
        } catch {
            MediaPerformance.mark("media_file_cache_failed kind=\(kind.rawValue) url=\(url.lastPathComponent)")
            return nil
        }
    }

    @discardableResult
    func cache(url: URL, kind: MediaFileKind) async -> URL? {
        let namespace = MediaCacheScope.shared.namespace
        if let cached = cachedFileURL(for: url, namespace: namespace) {
            return cached
        }

        guard shouldPersist(url: url, kind: kind) else {
            MediaPerformance.mark("media_file_cache_skip kind=\(kind.rawValue) url=\(url.lastPathComponent)")
            return nil
        }

        let startedAt = Date()
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        request.timeoutInterval = kind == .video ? 60 : 25

        do {
            let (temporaryURL, response) = try await URLSession.shared.download(for: request)
            defer { try? fileManager.removeItem(at: temporaryURL) }
            if let cached = cachedFileURL(for: url, namespace: namespace) { return cached }
            guard !Task.isCancelled, let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                return nil
            }

            let downloadedBytes = ((try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard prepareCapacity(forAdditionalBytes: downloadedBytes) else {
                MediaPerformance.mark("media_file_cache_skip kind=\(kind.rawValue) reason=storage_pressure")
                return nil
            }

            let finalURL = fileURL(
                for: url,
                contentType: httpResponse.mimeType ?? response.mimeType, namespace: namespace
            )
            try fileManager.createDirectory(
                at: finalURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: finalURL)
            try fileManager.moveItem(at: temporaryURL, to: finalURL)
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
            records[finalURL] = CacheRecord(size: downloadedBytes, modifiedAt: Date())
            pruneIfNeeded()
            MediaPerformance.measure("media_file_cache_write kind=\(kind.rawValue) url=\(url.lastPathComponent)", since: startedAt)
            return finalURL
        } catch {
            MediaPerformance.mark("media_file_cache_failed kind=\(kind.rawValue) url=\(url.lastPathComponent)")
            return nil
        }
    }

    /// Called only after the visible consumer has decoded these bytes.
    /// Persistence failure must never trigger another visible download.
    func storeImageData(_ data: Data, for url: URL, contentType: String?, namespace: String) -> URL? {
        if let cached = cachedFileURL(for: url, namespace: namespace) { return cached }
        guard !Task.isCancelled, shouldPersist(url: url, kind: .image),
              !data.isEmpty, data.count <= maxCacheBytes,
              prepareCapacity(forAdditionalBytes: data.count) else { return nil }
        let finalURL = fileURL(for: url, contentType: contentType, namespace: namespace)
        do {
            try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
            try data.write(to: finalURL, options: .atomic)
            records[finalURL] = CacheRecord(size: data.count, modifiedAt: Date())
            pruneIfNeeded()
            return finalURL
        } catch { return nil }
    }

    private nonisolated func shouldPersist(url: URL, kind: MediaFileKind) -> Bool {
        if isHTTPStreamingPlaylist(url) {
            return false
        }

        let pathExtension = url.pathExtension.lowercased()

        switch kind {
        case .image:
            return ["jpg", "jpeg", "png", "webp", "heic", "avif"].contains(pathExtension) || pathExtension.isEmpty
        case .video:
            return ["mp4", "mov", "m4v"].contains(pathExtension)
        }
    }

    private func canStoreLocalFile(for url: URL, kind: MediaFileKind) -> Bool {
        if isHTTPStreamingPlaylist(url) {
            return false
        }

        let pathExtension = url.pathExtension.lowercased()
        return pathExtension.isEmpty || shouldPersist(url: url, kind: kind)
    }

    private func contentType(forLocalFile sourceURL: URL, kind: MediaFileKind) -> String? {
        switch sourceURL.pathExtension.lowercased() {
        case "jpg", "jpeg":
            return "image/jpeg"
        case "png":
            return "image/png"
        case "webp":
            return "image/webp"
        case "avif":
            return "image/avif"
        case "mp4", "m4v":
            return "video/mp4"
        case "mov":
            return "video/quicktime"
        default:
            switch kind {
            case .image:
                return nil
            case .video:
                return "video/mp4"
            }
        }
    }

    private func fileURL(for url: URL, contentType: String? = nil, namespace: String) -> URL {
        let key = MediaAssetIdentity(url: url, namespace: namespace).cacheKey
        let fileExtension = fileExtension(for: url, contentType: contentType)

        return rootURL.appendingPathComponent("\(key).\(fileExtension)", isDirectory: false)
    }

    private func candidateFileURLs(for url: URL, namespace: String) -> [URL] {
        let defaultURL = fileURL(for: url, namespace: namespace)
        guard url.pathExtension.isEmpty else {
            return [defaultURL]
        }

        let key = MediaAssetIdentity(url: url, namespace: namespace).cacheKey
        let fallbackExtensions = ["mp4", "mov", "m4v", "jpg", "jpeg", "png", "webp", "heic", "avif", "media"]
        var seen = Set<URL>()
        return ([defaultURL] + fallbackExtensions.map {
            rootURL.appendingPathComponent("\(key).\($0)", isDirectory: false)
        }).filter { seen.insert($0).inserted }
    }

    private func fileExtension(for url: URL, contentType: String?) -> String {
        let pathExtension = url.pathExtension.lowercased()

        if !pathExtension.isEmpty, pathExtension != "m3u8" {
            return pathExtension
        }

        switch contentType?.lowercased() {
        case "image/jpeg":
            return "jpg"
        case "image/png":
            return "png"
        case "image/webp":
            return "webp"
        case "image/avif":
            return "avif"
        case "video/mp4":
            return "mp4"
        case "video/quicktime":
            return "mov"
        default:
            return "media"
        }
    }

    private func prepareCapacity(forAdditionalBytes bytes: Int) -> Bool {
        pruneIfNeeded(additionalBytes: bytes)
        guard bytes <= maxCacheBytes,
              records.values.reduce(0, { $0 + $1.size }) + max(bytes, 0) <= maxCacheBytes else { return false }

        guard let values = try? rootURL.deletingLastPathComponent().resourceValues(
            forKeys: [.volumeAvailableCapacityKey]
        ), let availableCapacity = values.volumeAvailableCapacity else {
            return true
        }

        return Int64(availableCapacity) - Int64(max(bytes, 0)) >= minimumAvailableCapacity
    }

    private func pruneIfNeeded(additionalBytes: Int = 0) {
        // Build the index once, during background persistence, then update it
        // incrementally. Each write performs at most one bounded eviction pass.
        if !didLoadIndex {
            didLoadIndex = true
            if let files = try? fileManager.contentsOfDirectory(at: rootURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) {
                for url in files {
                    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    records[url] = CacheRecord(size: values?.fileSize ?? 0,
                        modifiedAt: values?.contentModificationDate ?? .distantPast)
                }
            }
        }
        var totalBytes = records.values.reduce(0) { $0 + $1.size }
        let availableCapacity = try? rootURL.deletingLastPathComponent().resourceValues(
            forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        let pressured = availableCapacity.map {
            Int64($0) - Int64(max(additionalBytes, 0)) < minimumAvailableCapacity
        } ?? false
        let targetBytes = pressured ? min(maxCacheBytes / 2, max(0, maxCacheBytes - additionalBytes))
            : max(0, maxCacheBytes - additionalBytes)
        guard totalBytes > targetBytes else { return }
        for (url, record) in records.sorted(by: { $0.value.modifiedAt < $1.value.modifiedAt }).prefix(maximumRemovalsPerPass) {
            if (try? fileManager.removeItem(at: url)) != nil || !fileManager.fileExists(atPath: url.path) {
                records.removeValue(forKey: url)
                totalBytes -= record.size
            }
            if totalBytes <= targetBytes { break }
        }
    }

}

@MainActor
final class MediaImageCache {
    static let shared = MediaImageCache()

    private struct InFlightLoad {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct LoadConsumer {
        let request: MediaImageRequest
        let observation: UUID
        let continuation: CheckedContinuation<UIImage?, Never>
    }

    private struct ActivePreheat {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct ImageKey: Hashable {
        let asset: MediaAssetIdentity
        let pixels: Int
        var cacheKey: NSString { "\(pixels)|\(asset.namespace)|\(asset.resource)" as NSString }
    }
    private struct ImageDownload: Sendable { let data: Data; let contentType: String?; var directPosterURL: URL? = nil }
    private final class ByteLoad {
        let id = UUID()
        let order: Int
        var task: Task<ImageDownload?, Never>!
        var transfer: URLSessionDataTask?
        var isRunning = false
        var isComplete = false
        var isBackingOff = false
        var attemptWasDeferred = false
        var usesCanonicalFallback = false
        var admission: CheckedContinuation<Bool, Never>?
        init(order: Int) { self.order = order }
    }
    private struct Persistence { let id: UUID; let task: Task<Void, Never> }
    private struct PosterTransport {
        let delivery: StoryPosterDelivery
        let expiresAt: Date
    }
    private var posterTransports: [MediaAssetIdentity: PosterTransport] = [:]
    private let posterNow: @MainActor () -> Date
    private var byteLoads: [MediaAssetIdentity: ByteLoad] = [:]
    private var byteConsumers: [MediaAssetIdentity: Set<UUID>] = [:]
    private var persistences: [MediaAssetIdentity: Persistence] = [:]
    private let session: URLSession
    private let diskCache: MediaFileDiskCache
    private let diskLookup: @Sendable (URL, String) async -> URL?
    private let persistence: @Sendable (Data, URL, String?, String) async -> Void
    private let requestEnvironment: @MainActor () -> MediaImageRequestEnvironment
    private let retrySleep: @Sendable (TimeInterval) async throws -> Void
    private var budgetObserver: NSObjectProtocol?
    private var nextByteLoadOrder = 0
    private var namespace: String
    private let cache = NSCache<NSString, UIImage>()
    private var inFlightLoads: [ImageKey: InFlightLoad] = [:]
    private var loadConsumers: [ImageKey: [UUID: LoadConsumer]] = [:]
    private var queuedPreheatURLs = Set<URL>()
    private var preheatQueue: [URL] = []
    private var activePreheats: [URL: ActivePreheat] = [:]
    private let maxDecodedPixelDimension: CGFloat
    private let maxCachedImageCost: Int
    private let maxConcurrentPreheats = 4
    private let maxPreheatWorkItems = 16

    init(session: URLSession = .shared, diskCache: MediaFileDiskCache = .shared,
         namespace: String = MediaCacheScope.shared.namespace,
         persistence: (@Sendable (Data, URL, String?, String) async -> Void)? = nil,
         diskLookup: (@Sendable (URL, String) async -> URL?)? = nil,
         requestEnvironment: (@MainActor () -> MediaImageRequestEnvironment)? = nil,
         retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         posterNow: @escaping @MainActor () -> Date = Date.init) {
        self.session = session
        self.diskCache = diskCache
        self.diskLookup = diskLookup ?? { url, namespace in
            await diskCache.cachedFileURL(for: url, namespace: namespace)
        }
        self.namespace = namespace
        self.requestEnvironment = requestEnvironment ?? {
            let network = NetworkQualityMonitor.shared
            return MediaImageRequestEnvironment(connected: network.isConnected,
                speculativeLimit: min(4, network.workBudget.images))
        }
        self.retrySleep = retrySleep
        self.posterNow = posterNow
        self.persistence = persistence ?? { data, url, contentType, namespace in
            _ = await diskCache.storeImageData(data, for: url, contentType: contentType, namespace: namespace)
        }
        let hasProClassMemory = ProcessInfo.processInfo.physicalMemory >= 6 * 1_024 * 1_024 * 1_024
        maxDecodedPixelDimension = min(max(UIScreen.main.nativeBounds.width, UIScreen.main.nativeBounds.height), hasProClassMemory ? 2_560 : 1_920)
        maxCachedImageCost = hasProClassMemory ? 48 * 1_024 * 1_024 : 24 * 1_024 * 1_024
        cache.countLimit = hasProClassMemory ? 200 : 120
        cache.totalCostLimit = hasProClassMemory ? 256 * 1_024 * 1_024 : 96 * 1_024 * 1_024
        budgetObserver = NotificationCenter.default.addObserver(
            forName: NetworkQualityMonitor.playbackBudgetChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshRequestScheduling() }
        }
    }

    deinit { if let budgetObserver { NotificationCenter.default.removeObserver(budgetObserver) } }

    func activate(namespace: String) {
        guard namespace != self.namespace else { return }
        removeAll()
        self.namespace = namespace
    }

    func registerPosterDelivery(_ delivery: StoryPosterDelivery?, for canonical: URL?, namespace: String) {
        guard namespace == self.namespace, let delivery, let canonical,
              let base = StoryMediaURLPolicy.posterIdentityURL(canonical),
              let expiresAt = delivery.expiresAt,
              let expiry = StoryPlaybackURLPolicy.date(expiresAt), expiry > posterNow().addingTimeInterval(5),
              StoryMediaURLPolicy.directPosterURL(for: base, delivery: delivery) != nil else { return }
        posterTransports = posterTransports.filter { $0.value.expiresAt > posterNow().addingTimeInterval(5) }
        let key = MediaAssetIdentity(url: base, namespace: namespace)
        if let current = posterTransports[key], current.expiresAt > expiry { return }
        posterTransports[key] = PosterTransport(delivery: delivery, expiresAt: expiry)
        // Page traversal must not retain an unbounded history of signed URLs.
        if posterTransports.count > 512 {
            for entry in posterTransports.sorted(by: { $0.value.expiresAt < $1.value.expiresAt }).prefix(posterTransports.count - 512) {
                posterTransports[entry.key] = nil
            }
        }
    }

    func registerPosterDeliveries(from feed: MobileFeedResponse, namespace: String) {
        for card in feed.myStory.items + feed.followingStories + (feed.followingTimelineStories ?? []) {
            registerPosterDelivery(card.posterDelivery, for: card.playbackThumbnailUrl, namespace: namespace)
        }
        for tile in feed.discoverTiles {
            registerPosterDelivery(tile.posterDelivery, for: tile.thumbnailUrl ?? tile.imageUrl, namespace: namespace)
        }
        for stack in (feed.initialStoryStacks ?? [:]).values {
            registerPosterDeliveries(from: stack, namespace: namespace)
        }
        for descriptor in feed.initialPlaybackDescriptors ?? [] where descriptor.isValid(viewerId: feed.myStory.owner.id) {
            registerPosterDelivery(descriptor.item.posterDelivery, for: descriptor.item.playbackThumbnailUrl, namespace: namespace)
        }
    }

    func registerPosterDeliveries(from page: MobileFeedPageResponse, viewerId: String?, namespace: String) {
        for card in page.followingTimelineStories {
            registerPosterDelivery(card.posterDelivery, for: card.playbackThumbnailUrl, namespace: namespace)
        }
        guard let viewerId else { return }
        for descriptor in page.initialPlaybackDescriptors ?? [] where descriptor.isValid(viewerId: viewerId) {
            registerPosterDelivery(descriptor.item.posterDelivery, for: descriptor.item.playbackThumbnailUrl, namespace: namespace)
        }
    }

    func registerPosterDeliveries(from stack: StoryStackResponse, namespace: String) {
        for item in stack.story.items {
            registerPosterDelivery(item.posterDelivery, for: item.playbackThumbnailUrl, namespace: namespace)
        }
    }

    private func directPosterURL(for canonical: URL, namespace: String) -> URL? {
        guard namespace == self.namespace, let base = StoryMediaURLPolicy.posterIdentityURL(canonical) else { return nil }
        let key = MediaAssetIdentity(url: base, namespace: namespace)
        guard let transport = posterTransports[key] else { return nil }
        guard transport.expiresAt > posterNow().addingTimeInterval(5) else {
            posterTransports[key] = nil
            return nil
        }
        return StoryMediaURLPolicy.directPosterURL(for: canonical, delivery: transport.delivery)
    }

    private func rejectPosterURL(_ directURL: URL, for canonical: URL, namespace: String) {
        guard let base = StoryMediaURLPolicy.posterIdentityURL(canonical) else { return }
        let key = MediaAssetIdentity(url: base, namespace: namespace)
        // A late failed request must not discard a newer credential refresh.
        if let transport = posterTransports[key],
           StoryMediaURLPolicy.directPosterURL(for: canonical, delivery: transport.delivery) == directURL {
            posterTransports[key] = nil
        }
    }

    func cachedImage(for url: URL?, maxPixelDimension: CGFloat? = nil) -> UIImage? {
        guard let url else {
            return nil
        }
        return cache.object(forKey: imageKey(url: url, pixels: maxPixelDimension).cacheKey)
    }

    private func imageKey(url: URL, pixels: CGFloat?) -> ImageKey {
        let basename = url.lastPathComponent.lowercased()
        let inferred = StoryMediaURLPolicy.maximumPixelDimension(for: url) ??
            (basename.contains("thumbnail") || basename.hasPrefix("thumb.") ? MediaImagePixelBudget.thumbnail : maxDecodedPixelDimension)
        return ImageKey(asset: MediaAssetIdentity(url: url, namespace: namespace), pixels: Int(MediaImagePixelBudget.bucket(for: pixels ?? inferred, ceiling: maxDecodedPixelDimension)))
    }

    func loadImage(for url: URL, maxPixelDimension: CGFloat? = nil,
                   request: MediaImageRequest? = nil) async -> UIImage? {
        let key = imageKey(url: url, pixels: maxPixelDimension)
        if let cached = cachedImage(for: url, maxPixelDimension: maxPixelDimension) { return cached }
        guard !Task.isCancelled else { return nil }
        let consumer = UUID()
        let request = request ?? MediaImageRequest()
        let result: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                let observation = request.observe { [weak self] in self?.refreshRequestScheduling() }
                loadConsumers[key, default: [:]][consumer] = LoadConsumer(
                    request: request, observation: observation, continuation: continuation)
                if inFlightLoads[key] == nil {
                    let loadID = UUID()
                    let task = Task<Void, Never> { @MainActor [weak self] in
                        guard let self else { return }
                        let image = await self.loadUncachedImage(for: url, pixels: CGFloat(key.pixels), namespace: key.asset.namespace)
                        guard !Task.isCancelled, self.namespace == key.asset.namespace,
                              self.inFlightLoads[key]?.id == loadID else { return }
                        if let image, image.cacheCost <= self.maxCachedImageCost {
                            self.cache.setObject(image, forKey: key.cacheKey, cost: image.cacheCost)
                        }
                        self.finishImageLoad(for: key, image: image)
                    }
                    inFlightLoads[key] = InFlightLoad(id: loadID, task: task)
                }
                refreshRequestScheduling()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseLoadConsumer(consumer, for: key) }
        }
        return Task.isCancelled ? nil : result
    }

    private func finishImageLoad(for key: ImageKey, image: UIImage?) {
        inFlightLoads[key] = nil
        let consumers = loadConsumers.removeValue(forKey: key) ?? [:]
        for consumer in consumers.values {
            consumer.request.removeObserver(consumer.observation)
            consumer.continuation.resume(returning: image)
        }
        refreshRequestScheduling()
    }

    private func releaseLoadConsumer(_ consumer: UUID, for key: ImageKey) {
        guard let removed = loadConsumers[key]?.removeValue(forKey: consumer) else { return }
        removed.request.removeObserver(removed.observation)
        removed.continuation.resume(returning: nil)
        if loadConsumers[key]?.isEmpty == true {
            loadConsumers[key] = nil
            inFlightLoads.removeValue(forKey: key)?.task.cancel()
        }
        refreshRequestScheduling()
    }

    func prepareForPresentation(
        _ urls: [URL],
        timeout: Duration
    ) async -> MediaImagePreparationResult {
        var seen = Set<URL>()
        let uniqueURLs = urls.filter { seen.insert($0).inserted }
        guard !uniqueURLs.isEmpty else {
            return MediaImagePreparationResult(requestedCount: 0, readyCount: 0, timedOut: false)
        }

        prioritizePreheat(uniqueURLs)
        // Presentation owns a real load consumer. Canceling speculative work
        // during an upload must not cancel thumbnails required by this screen.
        let presentationTask = Task { @MainActor [weak self] in
            for url in uniqueURLs {
                guard !Task.isCancelled, let self else { return }
                _ = await self.loadImage(for: url)
            }
        }
        defer { presentationTask.cancel() }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var readyCount = uniqueURLs.reduce(into: 0) { count, url in
            if cachedImage(for: url) != nil {
                count += 1
            }
        }

        while readyCount < uniqueURLs.count, clock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
            readyCount = uniqueURLs.reduce(into: 0) { count, url in
                if cachedImage(for: url) != nil {
                    count += 1
                }
            }
        }

        return MediaImagePreparationResult(
            requestedCount: uniqueURLs.count,
            readyCount: readyCount,
            timedOut: readyCount < uniqueURLs.count
        )
    }

    func preheat(_ urls: [URL], limit: Int = 16) {
        guard limit > 0 else {
            return
        }

        var seen = Set<URL>()
        for url in urls where seen.insert(url).inserted {
            guard seen.count <= limit else {
                break
            }
            guard activePreheats.count + preheatQueue.count < maxPreheatWorkItems else {
                break
            }
            guard cachedImage(for: url) == nil,
                  inFlightLoads[imageKey(url: url, pixels: nil)] == nil,
                  activePreheats[url] == nil,
                  queuedPreheatURLs.insert(url).inserted else {
                continue
            }
            preheatQueue.append(url)
        }

        drainPreheatQueue()
    }

    func updatePredictivePreheat(_ urls: [URL], limit: Int = 12) {
        var seen = Set<URL>()
        let orderedURLs = urls
            .prefix(max(limit, 0))
            .filter { seen.insert($0).inserted }
        let desiredURLs = Set(orderedURLs)
        for url in Array(activePreheats.keys) where !desiredURLs.contains(url) {
            activePreheats.removeValue(forKey: url)?.task.cancel()
        }
        preheatQueue.removeAll { url in
            guard !desiredURLs.contains(url) else { return false }
            queuedPreheatURLs.remove(url)
            return true
        }
        prioritizePreheat(Array(orderedURLs))
        MediaPerformance.mark(
            "prefetch_intent kind=image desired=\(desiredURLs.count) queued=\(preheatQueue.count)"
        )
    }

    private func prioritizePreheat(_ urls: [URL]) {
        for url in urls.reversed() {
            guard cachedImage(for: url) == nil,
                  inFlightLoads[imageKey(url: url, pixels: nil)] == nil,
                  activePreheats[url] == nil else {
                continue
            }

            if let queuedIndex = preheatQueue.firstIndex(of: url) {
                preheatQueue.remove(at: queuedIndex)
                preheatQueue.insert(url, at: 0)
                continue
            }

            while activePreheats.count + preheatQueue.count >= maxPreheatWorkItems,
                  let displacedURL = preheatQueue.popLast() {
                queuedPreheatURLs.remove(displacedURL)
            }

            guard activePreheats.count + preheatQueue.count < maxPreheatWorkItems else {
                continue
            }

            queuedPreheatURLs.insert(url)
            preheatQueue.insert(url, at: 0)
        }

        drainPreheatQueue()
    }

    /// A memory warning is not a change of account or presentation ownership.
    /// Drop disposable cache/preheater work while preserving mounted leases so
    /// a parked neighbor can still promote without becoming permanently blank.
    func trimForMemoryPressure() {
        cache.removeAllObjects()
        suspendSpeculativePreheats()
        for persistence in persistences.values { persistence.task.cancel() }
        persistences.removeAll()
        refreshRequestScheduling()
    }

    func removeAll() {
        posterTransports.removeAll()
        for preheat in activePreheats.values {
            preheat.task.cancel()
        }
        activePreheats.removeAll()
        queuedPreheatURLs.removeAll()
        preheatQueue.removeAll()

        for load in inFlightLoads.values {
            load.task.cancel()
        }
        inFlightLoads.removeAll()
        for consumers in loadConsumers.values {
            for consumer in consumers.values {
                consumer.request.removeObserver(consumer.observation)
                consumer.continuation.resume(returning: nil)
            }
        }
        loadConsumers.removeAll()
        for load in byteLoads.values { cancelByteLoad(load) }
        byteLoads.removeAll()
        byteConsumers.removeAll()
        for persistence in persistences.values { persistence.task.cancel() }
        persistences.removeAll()
        cache.removeAllObjects()
    }

    private func loadUncachedImage(for url: URL, pixels: CGFloat, namespace: String) async -> UIImage? {
        if url.scheme?.lowercased() == "thumbhash",
           let image = Self.image(fromThumbHashURL: url) {
            return image
        }

        if url.scheme?.lowercased() == "data",
           let separator = url.absoluteString.firstIndex(of: ","),
           url.absoluteString[..<separator].lowercased() == "data:image/jpeg;base64",
           let data = Data(base64Encoded: String(url.absoluteString[url.absoluteString.index(after: separator)...])),
           let image = await ImageDecodePipeline.decode(data: data, maxPixelDimension: pixels) {
            return image
        }

        if url.isFileURL,
           let image = await ImageDecodePipeline.decode(contentsOf: url, maxPixelDimension: pixels) {
            return image
        }

        guard !Task.isCancelled else {
            return nil
        }

        if let fileURL = await diskLookup(url, namespace),
           let image = await ImageDecodePipeline.decode(contentsOf: fileURL, maxPixelDimension: pixels) {
            return image
        }

        guard !Task.isCancelled else {
            return nil
        }

        return await loadRemoteImage(for: url, pixels: pixels, namespace: namespace)
    }

    private func loadRemoteImage(for url: URL, pixels: CGFloat, namespace: String) async -> UIImage? {
        let asset = MediaAssetIdentity(url: url, namespace: namespace)
        guard self.namespace == namespace, !Task.isCancelled else { return nil }
        let consumer = UUID()
        byteConsumers[asset, default: []].insert(consumer)
        defer { releaseByteConsumer(consumer, for: asset) }
        let load: ByteLoad
        if let existing = byteLoads[asset] { load = existing }
        else {
            nextByteLoadOrder &+= 1
            load = ByteLoad(order: nextByteLoadOrder)
            byteLoads[asset] = load
            load.task = Task<ImageDownload?, Never> { @MainActor [weak self, weak load] in
                guard let self, let load else { return nil }
                defer { load.isComplete = true; self.refreshRequestScheduling() }
                return await self.downloadImage(for: url, asset: asset, load: load)
            }
        }
        let downloaded = await withTaskCancellationHandler {
            await load.task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseByteConsumer(consumer, for: asset) }
        }
        guard !Task.isCancelled, self.namespace == namespace, var downloaded else { return nil }
        var image = await ImageDecodePipeline.decode(data: downloaded.data, maxPixelDimension: pixels)
        if image == nil, let directURL = downloaded.directPosterURL,
           !Task.isCancelled, self.namespace == namespace, byteLoads[asset]?.id == load.id {
            rejectPosterURL(directURL, for: url, namespace: namespace)
            if !load.usesCanonicalFallback {
                // All pixel consumers share the same one-time canonical fallback;
                // undecodable direct bytes are never persisted under a valid key.
                load.usesCanonicalFallback = true
                load.isComplete = false
                load.task = Task { @MainActor [weak self, weak load] in
                    guard let self, let load else { return nil }
                    defer { load.isComplete = true; self.refreshRequestScheduling() }
                    return await self.downloadImage(for: url, asset: asset, load: load)
                }
            }
            let fallback = await withTaskCancellationHandler { await load.task.value } onCancel: {
                Task { @MainActor [weak self] in self?.releaseByteConsumer(consumer, for: asset) }
            }
            guard !Task.isCancelled, self.namespace == namespace, let fallback else { return nil }
            downloaded = fallback
            image = await ImageDecodePipeline.decode(data: fallback.data, maxPixelDimension: pixels)
        }
        guard !Task.isCancelled, self.namespace == namespace, let image else { return nil }
        // Publish the decoded image without awaiting filesystem work. Other
        // pixel budgets share the transfer and can finish their own decode.
        schedulePersistence(downloaded, for: url, asset: asset)
        return image
    }

    private func releaseByteConsumer(_ consumer: UUID, for asset: MediaAssetIdentity) {
        guard byteConsumers[asset]?.remove(consumer) != nil else { return }
        if byteConsumers[asset]?.isEmpty == true {
            byteConsumers[asset] = nil
            // A different pixel consumer may still be awaiting its disk lookup.
            // Its registered image lease owns this byte job before it joins here.
            // Scheduling releases only jobs with no owner at either layer.
        }
        refreshRequestScheduling()
    }

    /// One bandwidth admission decision covers preheaters AND mounted hidden
    /// image views. Visible consumers always promote the existing shared task.
    func refreshRequestScheduling() {
        let environment = requestEnvironment()
        var purposes: [MediaAssetIdentity: MediaImageRequestPurpose] = [:]
        for (key, consumers) in loadConsumers {
            for consumer in consumers.values {
                purposes[key.asset] = max(purposes[key.asset] ?? .deferred, consumer.request.purpose)
            }
        }
        for asset in Array(byteLoads.keys) where purposes[asset] == nil &&
            byteConsumers[asset] == nil && persistences[asset] == nil {
            if let load = byteLoads.removeValue(forKey: asset) { cancelByteLoad(load) }
        }
        let pending = byteLoads.compactMap { asset, load -> (MediaAssetIdentity, ByteLoad, MediaImageRequestPurpose)? in
            guard !load.isComplete, !load.isBackingOff, let purpose = purposes[asset] else { return nil }
            return (asset, load, purpose)
        }.sorted {
            $0.2 == $1.2 ? $0.1.order < $1.1.order : $0.2 > $1.2
        }
        var remaining = max(0, environment.speculativeLimit)
        var admitted = Set<MediaAssetIdentity>()
        for (asset, load, purpose) in pending {
            load.transfer?.priority = purpose.networkPriority
            if environment.connected && purpose != .deferred && (purpose == .visible || remaining > 0) {
                admitted.insert(asset)
                if purpose != .visible { remaining -= 1 }
            }
        }
        for (asset, load) in byteLoads {
            let canRun = admitted.contains(asset)
            if let transfer = load.transfer, transfer.state != .completed, transfer.state != .canceling {
                if canRun && !load.isRunning { load.isRunning = true; transfer.resume() }
                else if !canRun && load.isRunning {
                    load.isRunning = false
                    load.attemptWasDeferred = true
                    transfer.suspend()
                }
            }
            if canRun, let continuation = load.admission {
                load.admission = nil
                continuation.resume(returning: true)
            }
        }
    }

    private func cancelByteLoad(_ load: ByteLoad) {
        load.task?.cancel()
        load.transfer?.cancel()
        load.admission?.resume(returning: false)
        load.admission = nil
    }

    private func waitForImageAdmission(asset: MediaAssetIdentity, load: ByteLoad) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, byteLoads[asset]?.id == load.id else {
                    continuation.resume(returning: false); return
                }
                load.admission = continuation
                refreshRequestScheduling()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.byteLoads[asset]?.id == load.id else { return }
                load.admission?.resume(returning: false)
                load.admission = nil
                load.transfer?.cancel()
            }
        }
    }

    private func downloadImage(for url: URL, asset: MediaAssetIdentity, load: ByteLoad) async -> ImageDownload? {
        var attempt = 1
        while attempt <= 4 {
            guard await waitForImageAdmission(asset: asset, load: load), !Task.isCancelled else { return nil }
            // Select only after admission: a deferred image may outlive its JWT
            // or receive fresh metadata before it is allowed onto the network.
            let directURL = load.usesCanonicalFallback ? nil : directPosterURL(for: url, namespace: asset.namespace)
            let result = await downloadImageAttempt(for: directURL ?? url, asset: asset, load: load)
            guard !Task.isCancelled, byteLoads[asset]?.id == load.id else { return nil }
            switch result {
            case .success(var download):
                download.directPosterURL = directURL
                return download
            case .failure(let failure):
                // Foundation can expire a suspended request's wall-clock timeout.
                // That is a deferral, not a failed active attempt. Keep the shared
                // image job parked until its consumer is eligible again.
                if load.attemptWasDeferred, failure.canResultFromDeferral { continue }
                if let directURL, failure != .cancelled {
                    rejectPosterURL(directURL, for: url, namespace: asset.namespace)
                    load.usesCanonicalFallback = true
                    continue
                }
                guard let delay = failure.retryDelay(afterAttempt: attempt) else { return nil }
                attempt += 1
                load.isBackingOff = true
                refreshRequestScheduling()
                do { try await retrySleep(delay) } catch { return nil }
                load.isBackingOff = false
            }
        }
        return nil
    }

    private func downloadImageAttempt(for url: URL, asset: MediaAssetIdentity, load: ByteLoad) async -> Result<ImageDownload, MediaImageLoadFailure> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, byteLoads[asset]?.id == load.id else {
                    continuation.resume(returning: .failure(.cancelled)); return
                }
                var request = URLRequest(url: url)
                request.cachePolicy = .returnCacheDataElseLoad
                request.timeoutInterval = 25
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(returning: .failure(.classify(error)))
                    } else if let http = response as? HTTPURLResponse {
                        if !(200..<300).contains(http.statusCode) {
                            continuation.resume(returning: .failure(.http(http.statusCode,
                                retryAfter: MediaImageLoadFailure.retryAfter(http.value(forHTTPHeaderField: "Retry-After")))))
                        } else if let data, !data.isEmpty, data.count <= StoryMediaContract.maximumImageUploadBytes {
                            continuation.resume(returning: .success(ImageDownload(data: data, contentType: http.mimeType)))
                        } else { continuation.resume(returning: .failure(.invalidResponse)) }
                    } else { continuation.resume(returning: .failure(.invalidResponse)) }
                }
                load.transfer = task
                load.isRunning = false
                load.attemptWasDeferred = false
                refreshRequestScheduling()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.byteLoads[asset]?.id == load.id else { return }
                load.transfer?.cancel()
            }
        }
    }

    private func schedulePersistence(_ downloaded: ImageDownload, for url: URL, asset: MediaAssetIdentity) {
        guard persistences[asset] == nil else { return }
        let id = UUID()
        let task = Task(priority: .utility) { @MainActor [weak self, persistence] in
            guard !Task.isCancelled else { return }
            await persistence(downloaded.data, url, downloaded.contentType, asset.namespace)
            if let self, self.persistences[asset]?.id == id {
                self.persistences[asset] = nil
                self.refreshRequestScheduling()
            }
        }
        persistences[asset] = Persistence(id: id, task: task)
    }

    private static func image(fromThumbHashURL url: URL) -> UIImage? {
        let resource = url.absoluteString.dropFirst("thumbhash:".count)
        var encoded = String(resource.split(separator: "?", maxSplits: 1)[0])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.count.isMultiple(of: 4) == false {
            encoded.append("=")
        }
        guard let hash = Data(base64Encoded: encoded), hash.count >= 5 else {
            return nil
        }
        let (width, height, rgba) = thumbHashToRGBA(hash: hash)
        guard width > 0, height > 0,
              let provider = CGDataProvider(data: rgba as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return UIImage(cgImage: image)
    }

    func suspendSpeculativePreheats() {
        for (url, preheat) in activePreheats {
            preheat.task.cancel()
            if queuedPreheatURLs.insert(url).inserted { preheatQueue.insert(url, at: 0) }
        }
        activePreheats.removeAll()
    }

    func resumeSpeculativePreheats() { drainPreheatQueue() }

    private func drainPreheatQueue() {
        guard NetworkQualityMonitor.shared.workBudget.images > 0 else { return }
        while activePreheats.count < maxConcurrentPreheats,
              !preheatQueue.isEmpty {
            let url = preheatQueue.removeFirst()
            queuedPreheatURLs.remove(url)

            guard cachedImage(for: url) == nil else {
                continue
            }

            let preheatID = UUID()
            let preheatTask = Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                _ = await loadImage(for: url, request: MediaImageRequest(purpose: .speculative))
                finishPreheat(for: url, id: preheatID)
            }
            activePreheats[url] = ActivePreheat(id: preheatID, task: preheatTask)
        }
    }

    private func finishPreheat(for url: URL, id: UUID) {
        guard activePreheats[url]?.id == id else {
            return
        }
        activePreheats[url] = nil
        drainPreheatQueue()
    }
}

struct MediaImagePreparationResult: Equatable {
    let requestedCount: Int
    let readyCount: Int
    let timedOut: Bool

    var isComplete: Bool {
        readyCount == requestedCount
    }
}

enum ImageDecodePipeline {
    static func decode(contentsOf fileURL: URL, maxPixelDimension: CGFloat) async -> UIImage? {
        await Task.detached(priority: .utility) {
            autoreleasepool {
                let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else {
                    return nil
                }

                return downsample(source: source, maxPixelDimension: maxPixelDimension)
            }
        }.value
    }

    static func decode(data: Data, maxPixelDimension: CGFloat) async -> UIImage? {
        await Task.detached(priority: .utility) {
            autoreleasepool {
                let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
                    return nil
                }

                return downsample(source: source, maxPixelDimension: maxPixelDimension)
            }
        }.value
    }

    private static func downsample(source: CGImageSource, maxPixelDimension: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelDimension)
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }
}

extension UIImage {
    var cacheCost: Int {
        guard let cgImage else {
            return 1
        }

        return max(cgImage.bytesPerRow * cgImage.height, 1)
    }
}

@MainActor
final class StableImageLoader: ObservableObject {
    private struct DisplayedImage {
        let url: URL
        let image: UIImage
    }
    @Published private var displayed: DisplayedImage?
    var displayedImage: UIImage? { displayed?.image }
    var displayedURL: URL? { displayed?.url }

    // SwiftUI evaluates the new URL before its .task starts. Never present a
    // retained image with a different URL's overlay or other metadata.
    func image(for url: URL?) -> UIImage? {
        guard let url, displayed?.url == url else { return nil }
        return displayed?.image
    }
    private(set) var requestedURL: URL?
    private var requestGeneration = 0
    private let request = MediaImageRequest()

    func updatePurpose(_ purpose: MediaImageRequestPurpose) {
        request.updatePurpose(purpose)
    }

    func load(url: URL?) async {
        await load(
            url: url,
            // Transport recovery is shared with full-screen images, including
            // terminal authorization failures. Never multiply its retry budget.
            retryDelays: []
        ) { [request] url in
            await MediaImageCache.shared.loadImage(for: url, request: request)
        }
    }

    func load(
        url: URL?,
        retryDelays: [Duration],
        imageLoader: @escaping @MainActor (URL) async -> UIImage?
    ) async {
        requestGeneration &+= 1
        let generation = requestGeneration
        requestedURL = url

        guard let url else {
            displayed = nil
            return
        }

        if displayedURL == url, displayedImage != nil {
            return
        }

        for attempt in 0...retryDelays.count {
            guard !Task.isCancelled,
                  requestGeneration == generation,
                  requestedURL == url else {
                return
            }

            if let image = await imageLoader(url) {
                guard !Task.isCancelled,
                      requestGeneration == generation,
                      requestedURL == url else {
                    return
                }

                let previousURL = displayedURL
                displayed = DisplayedImage(url: url, image: image)
                if let previousURL, previousURL != url {
                    MediaPerformance.mark("thumbnail_generation_swap previous=ready next=ready")
                }
                return
            }

            guard attempt < retryDelays.count else {
                return
            }

            try? await Task.sleep(for: retryDelays[attempt])
        }
    }
}

struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    let requestPurpose: MediaImageRequestPurpose
    private let content: (Image) -> Content
    private let placeholder: () -> Placeholder
    @StateObject private var loader = StableImageLoader()

    init(
        url: URL?,
        requestPurpose: MediaImageRequestPurpose = .visible,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.requestPurpose = requestPurpose
        self.content = content
        self.placeholder = placeholder
    }

    var body: some View {
        Group {
            if let image = MediaImageCache.shared.cachedImage(for: url) {
                content(Image(uiImage: image))
            } else if let image = loader.image(for: url) {
                content(Image(uiImage: image))
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            loader.updatePurpose(requestPurpose)
            await loader.load(url: url)
        }
        .onChange(of: requestPurpose) { _, purpose in loader.updatePurpose(purpose) }
    }
}

enum MediaPreheater {
    @MainActor
    static func configureURLCache() {
        _ = NetworkQualityMonitor.shared
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            directory: nil
        )
    }

    @MainActor
    static func preheat(feed: MobileFeedResponse) {
        let imageUrls = [
            feed.myStory.cardThumbnailUrl,
            feed.myStory.owner.imageUrl
        ] +
        feed.followingProfiles.map(\.imageUrl) +
        feed.suggestedAccounts.map(\.imageUrl) +
        feed.verticalFollowingStories.map(\.cardThumbnailUrl) +
        feed.followingStories.map(\.cardThumbnailUrl) +
        feed.discoverTiles.map(\.cardThumbnailUrl)

        MediaImageCache.shared.preheat(
            imageUrls.compactMap { $0 },
            limit: NetworkQualityMonitor.shared.imagePreheatLimit
        )

        MediaPerformance.mark("feed_media_preheat thumbnails_only")
    }

    @MainActor
    static func preheat(
        stack: StoryStack,
        around index: Int = 0,
        preheatVideoAssets: Bool = true,
        direction: Int = 1,
        additionalItems: [StoryStackItem] = []
    ) {
        let nearbyItems = orderedNearbyStoryItems(in: stack, around: index, direction: direction) + additionalItems
        let imageUrls = nearbyItems.flatMap { item -> [URL] in
            var urls: [URL] = [item.playbackPlaceholderUrl].compactMap { $0 }
            if let thumbnailUrl = item.playbackThumbnailUrl {
                urls.append(thumbnailUrl)
            }
            if item.assetKind == .image {
                urls.append(ProgressiveImageDeliveryPolicy.startupURL(for: item))
            }
            return urls
        }
        MediaImageCache.shared.updatePredictivePreheat(
            imageUrls,
            limit: min(12, NetworkQualityMonitor.shared.imagePreheatLimit)
        )

        guard preheatVideoAssets,
              UBEYEResourceMonitor.shared.allowsSpeculativeMedia else {
            return
        }

        let videoUrls = nearbyItems
            .filter(\.isPlayableVideo)
            .map(\.playbackMediaUrl)
        let videoLimit = min(NetworkQualityMonitor.shared.persistentVideoPreheatLimit, 4)

        Task {
            await MediaVideoPreheater.shared.preheat(
                videoUrls,
                limit: videoLimit
            )
        }
    }

    @MainActor
    private static func orderedNearbyStoryItems(in stack: StoryStack, around index: Int, direction: Int) -> [StoryStackItem] {
        StoryWarmOrder.indices(active: index, count: stack.items.count, mode: UBEYEResourceMonitor.shared.mode, direction: direction).map { stack.items[$0] }
    }
}

actor MediaVideoPreheater {
    static let shared = MediaVideoPreheater()

    private struct ActivePreheat {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var activePreheats: [URL: ActivePreheat] = [:]
    private var recentlyPreheatedAt: [URL: Date] = [:]
    private var isSuspended = false
    private let recentPreheatWindow: TimeInterval = 90

    func cancelSpeculativePreheats() {
        for preheat in activePreheats.values { preheat.task.cancel() }
        activePreheats.removeAll()
    }

    func suspend() {
        isSuspended = true
        for preheat in activePreheats.values {
            preheat.task.cancel()
        }
        activePreheats.removeAll()
    }

    func resume() {
        isSuspended = false
    }

    func preheat(_ urls: [URL], limit: Int) async {
        guard !isSuspended, limit > 0, await NetworkQualityMonitor.shared.workBudget.persistentVideos > 0 else {
            return
        }

        let now = Date()
        var seen = Set<URL>()
        let candidates = urls
            .filter { seen.insert($0).inserted }
            .filter { url in
                guard activePreheats[url] == nil else {
                    return false
                }

                if let lastPreheatedAt = recentlyPreheatedAt[url],
                   now.timeIntervalSince(lastPreheatedAt) < recentPreheatWindow {
                    return false
                }

                return true
            }
            .prefix(limit)

        guard !candidates.isEmpty else {
            return
        }

        pruneRecentEntries(now: now)

        for url in candidates {
            let preheatID = UUID()
            let task = Task.detached(priority: .utility) { [weak self] in
                let completed = await Self.preheatOne(url)
                await self?.finish(url, id: preheatID, completed: completed)
            }
            activePreheats[url] = ActivePreheat(id: preheatID, task: task)
        }
    }

    private static func preheatOne(_ url: URL) async -> Bool {
        let preheatInterval = MediaPerformance.beginInterval(
            "video_asset_preheated mode=manifest url=\(url.lastPathComponent)"
        )
        guard !Task.isCancelled else {
            MediaPerformance.cancelInterval(preheatInterval, reason: "cancelled")
            return false
        }
        let playbackURL: URL

        if !isHTTPStreamingPlaylist(url) {
            playbackURL = await MediaFileDiskCache.shared.cachedFileURL(for: url) ?? url
        } else {
            playbackURL = url
        }

        let asset = AVURLAsset(url: playbackURL)

        do {
            _ = try await asset.load(.isPlayable)
            _ = try? await asset.load(.duration)
            guard !Task.isCancelled else {
                MediaPerformance.cancelInterval(preheatInterval, reason: "cancelled")
                return false
            }
            MediaPerformance.endInterval(
                preheatInterval,
                event: "video_asset_preheated url=\(url.lastPathComponent)",
                upload: false
            )
            return true
        } catch {
            MediaPerformance.cancelInterval(
                preheatInterval,
                reason: Task.isCancelled ? "cancelled" : "failed"
            )
            MediaPerformance.mark("video_asset_preheat_failed url=\(url.lastPathComponent)")
            return false
        }
    }

    private func finish(_ url: URL, id: UUID, completed: Bool) {
        guard activePreheats[url]?.id == id else {
            return
        }
        activePreheats[url] = nil
        if completed {
            recentlyPreheatedAt[url] = Date()
        }
    }

    private func pruneRecentEntries(now: Date) {
        recentlyPreheatedAt = recentlyPreheatedAt.filter { _, date in
            now.timeIntervalSince(date) < recentPreheatWindow
        }
    }
}
