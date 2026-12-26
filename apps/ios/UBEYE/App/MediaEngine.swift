import AVFoundation
import SwiftUI
import UIKit

enum MediaPreheatPriority: String {
    case active
    case next
    case previous
    case visible
    case background
}

@MainActor
final class MediaEngine: ObservableObject {
    let storyVideoPlaybackPool: StoryVideoPlaybackPool

    private var idleCleanupTask: Task<Void, Never>?
    private var backgroundPrefetchTask: Task<Void, Never>?
    private var visibleStackWarmTask: Task<Void, Never>?
    private var storyOpenWarmTask: Task<Void, Never>?
    private var touchLease: StoryTouchPreparationLease?
    private var touchLeaseExpiryTask: Task<Void, Never>?
    private var touchedPlaybackIdentity: String?
    private var touchedImageTask: Task<Void, Never>?
    private var touchedMetadataRequest: APIClient.TouchedStoryStackRequest?
    private weak var touchedMetadataAPI: APIClient?
    private var storyOpenGeneration = 0
    @MainActor
    private final class PredictiveViewportIntent {
        let owner: UUID
        weak var api: APIClient?
        let session: String
        let origin: String
        let ids: [String]
        let imageURLs: [URL]
        let direction: DirectionalPrefetchIntent.Direction
        let velocity: Double

        init(owner: UUID, api: APIClient, ids: [String], imageURLs: [URL],
             direction: DirectionalPrefetchIntent.Direction, velocity: Double) {
            self.owner = owner
            self.api = api
            session = api.feedSessionIdentity
            origin = api.baseURLString
            self.ids = ids
            self.imageURLs = imageURLs
            self.direction = direction
            self.velocity = velocity
        }

        var currentAPI: APIClient? {
            guard let api, api.feedSessionIdentity == session, api.baseURLString == origin else { return nil }
            return api
        }
    }

    @MainActor
    private final class AdjacentCreatorIntent {
        let storyId: String
        let ids: [String]
        weak var api: APIClient?
        let session: String
        let origin: String

        init(storyId: String, ids: [String], api: APIClient) {
            self.storyId = storyId
            self.ids = ids
            self.api = api
            session = api.feedSessionIdentity
            origin = api.baseURLString
        }

        var currentAPI: APIClient? {
            guard let api, api.feedSessionIdentity == session, api.baseURLString == origin else { return nil }
            return api
        }
    }

    private var adjacentCreatorIntent: AdjacentCreatorIntent?
    private let adjacentStackLimit: @MainActor (String?) -> Int
    private let playerPreparationMode: @MainActor () -> UBEYEAdaptiveMode
    private var latestPredictiveIntent: PredictiveViewportIntent?
    private var visibleStackWarmTaskID: UUID?
    private var backgroundPrefetchTaskID: UUID?
    private var offlineHLSPreheatTaskID: UUID?
    private(set) var viewerNavigationDirection = 1
    private var offlineHLSPreheatTask: Task<Void, Never>?
    private var memoryWarningObserver: NSObjectProtocol?
    private var playbackBudgetObserver: NSObjectProtocol?
    private var crossStackWarmTask: Task<Void, Never>?
    private var crossStackGeneration = 0
    private var upcomingStacks: [StoryStack] = []
    private var latestInitialWarmSources: [StoryVideoPlaybackSource] = []
    private weak var initialWarmAPI: APIClient?
    private var initialWarmSession: String?
    private var initialWarmOrigin: String?
    private var latestViewerIntent: (stack: StoryStack, index: Int, identity: String?)?
    private var lastFeedPreheatKey: String?
    private var lastFeedPreheatAt = Date.distantPast
    private var isStoryViewerActive = false
    private var lastStoryOpenWarm: (id: String, at: Date)?
    private var visibleWarmGeneration = 0
    private var visibleWarmIds: [String] = []

    init(storyVideoPlaybackPool: StoryVideoPlaybackPool? = nil,
         adjacentStackLimit: (@MainActor (String?) -> Int)? = nil,
         playerPreparationMode: (@MainActor () -> UBEYEAdaptiveMode)? = nil) {
        self.storyVideoPlaybackPool = storyVideoPlaybackPool ?? StoryVideoPlaybackPool()
        self.playerPreparationMode = playerPreparationMode ?? { NetworkQualityMonitor.shared.playerPreparationMode }
        self.adjacentStackLimit = adjacentStackLimit ?? { activeIdentity in
            let network = NetworkQualityMonitor.shared
            guard network.isConnected, UBEYEResourceMonitor.shared.allowsSpeculativeMedia,
                  !network.isActivePlaybackBuffering,
                  activeIdentity.map({ network.isHealthyPlayback(identity: $0) }) ?? true else { return 0 }
            return min(2, network.stackPreheatLimit)
        }
        playbackBudgetObserver = NotificationCenter.default.addObserver(forName: NetworkQualityMonitor.playbackBudgetChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let budget = NetworkQualityMonitor.shared.workBudget
                if UBEYEResourceMonitor.shared.mode == .critical || !NetworkQualityMonitor.shared.isConnected {
                    self.cancelTouchedStoryPreparation()
                }
                if budget.images > 0 {
                    MediaImageCache.shared.resumeSpeculativePreheats()
                } else { MediaImageCache.shared.suspendSpeculativePreheats() }
                if budget.stacks == 0 {
                    self.suspendUpcomingStackWarm()
                    self.visibleStackWarmTask?.cancel()
                }
                if budget.players == 0 {
                    self.storyVideoPlaybackPool.suspendSpeculativePreparations(
                        activeIdentity: self.isStoryViewerActive ? self.latestViewerIntent?.identity : self.touchedPlaybackIdentity,
                        preservingNearest: NetworkQualityMonitor.shared.preservesNearestPreparation)
                }
                if budget.persistentVideos == 0 {
                    Task(priority: .utility) { await MediaVideoPreheater.shared.cancelSpeculativePreheats() }
                }
                if budget.offlineHLS == 0 {
                    self.offlineHLSPreheatTask?.cancel()
                    Task(priority: .utility) { await HLSOfflineCache.shared.suspendSpeculativeDownloads() }
                }
                if !self.isStoryViewerActive, self.touchLease == nil {
                    if self.latestPredictiveIntent != nil {
                        self.applyLatestPredictiveIntent()
                    } else if !StoryUploadPriority.shared.isUploading,
                              NetworkQualityMonitor.shared.isConnected,
                              UBEYEResourceMonitor.shared.allowsSpeculativeMedia {
                        if self.hasCurrentInitialWarmScope {
                            self.storyVideoPlaybackPool.prepare(sources: self.latestInitialWarmSources, activeIdentity: nil)
                            self.scheduleOfflineHLSPreheat(sources: self.latestInitialWarmSources)
                        } else {
                            self.latestInitialWarmSources = []
                        }
                    }
                }
                guard self.isStoryViewerActive, let intent = self.latestViewerIntent else { return }
                self.prepare(stack: intent.stack, around: intent.index, activeIdentity: intent.identity, promoteActiveIfNeeded: false)
            }
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.removeAll(reason: "memory_warning")
            }
        }
    }

    deinit {
        storyOpenWarmTask?.cancel()
        visibleStackWarmTask?.cancel()
        backgroundPrefetchTask?.cancel()
        crossStackWarmTask?.cancel()
        offlineHLSPreheatTask?.cancel()
        idleCleanupTask?.cancel()
        if let playbackBudgetObserver { NotificationCenter.default.removeObserver(playbackBudgetObserver) }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func preheat(feed: MobileFeedResponse, priority: MediaPreheatPriority) {
        let feedKey = ([feed.myStory.items.map(\.id)] + [feed.verticalFollowingStories.map(\.id), feed.followingStories.map(\.id), feed.discoverTiles.map(\.id)])
            .flatMap { $0 }
            .joined(separator: "|")
        guard feedKey != lastFeedPreheatKey || Date().timeIntervalSince(lastFeedPreheatAt) > 0.15 else {
            return
        }

        lastFeedPreheatKey = feedKey
        lastFeedPreheatAt = Date()
        if latestPredictiveIntent != nil {
            applyLatestPredictiveIntent()
            return
        }
        if !isStoryViewerActive, touchLease == nil {
            let descriptors = (feed.initialPlaybackDescriptors ?? []).filter { $0.isValid(viewerId: feed.myStory.owner.id) }
            let sources = descriptors.filter { $0.item.isPlayableVideo }.map { $0.item.playbackSource }
            if !sources.isEmpty {
                // The feed setter has no API argument. Do not retain an
                // unscoped source list for later account-sensitive recovery.
                latestInitialWarmSources = hasCurrentInitialWarmScope ? sources : []
                storyVideoPlaybackPool.prepare(sources: sources, activeIdentity: nil)
            }
        }
        MediaPreheater.preheat(feed: feed)
        MediaPerformance.mark("media_engine_preheat_feed priority=\(priority.rawValue)")
    }

    func prefetchStoryStacks(
        ids: [String],
        api: APIClient,
        priority: MediaPreheatPriority,
        refresh: Bool = false,
        limit: Int = 6
    ) {
        // Feed bootstrap/pagination cannot replace a screen's accepted viewport.
        guard latestPredictiveIntent == nil, !isStoryViewerActive, touchLease == nil else { return }
        let uniqueIds = uniqueNonEmptyIds(ids)
        guard !uniqueIds.isEmpty else { return }
        recordInitialWarmScope(api: api)
        let session = api.feedSessionIdentity
        let origin = api.baseURLString
        let resolvedLimit = prefetchLimit(priority: priority, requestedLimit: limit)
        MediaPerformance.mark(
            "media_engine_prefetch_stacks priority=\(priority.rawValue) refresh=\(refresh) count=\(uniqueIds.count) limit=\(resolvedLimit)"
        )

        if priority == .background {
            backgroundPrefetchTask?.cancel()
            let taskID = UUID()
            backgroundPrefetchTaskID = taskID
            backgroundPrefetchTask = Task { @MainActor [weak self, api] in
                guard let self else { return }
                defer {
                    if backgroundPrefetchTaskID == taskID {
                        backgroundPrefetchTask = nil
                        backgroundPrefetchTaskID = nil
                    }
                }
                let delayMs = NetworkQualityMonitor.shared.isConstrained ? 900 : 350
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, backgroundPrefetchTaskID == taskID,
                      latestPredictiveIntent == nil, !isStoryViewerActive, touchLease == nil,
                      api.feedSessionIdentity == session, api.baseURLString == origin else { return }
                api.prefetchStoryStacks(ids: uniqueIds, refresh: refresh, limit: resolvedLimit)
            }
            return
        }

        let candidates = Array(uniqueIds.prefix(resolvedLimit))
        let generation = beginVisibleWarmIntent(ids: candidates)
        api.prefetchStoryStacks(ids: candidates, refresh: refresh, limit: resolvedLimit,
            onStackReady: visiblePrefetchCompletion(api: api, generation: generation))
    }

    func updatePredictiveStoryIntent(
        owner: UUID,
        ids: [String],
        imageURLs: [URL],
        api: APIClient,
        direction: DirectionalPrefetchIntent.Direction,
        velocityItemsPerSecond: Double
    ) {
        // Save even while explicit touch/playback owns the preparation lane. A
        // cancelled press must restore the latest screen, not the pre-press list.
        latestPredictiveIntent = PredictiveViewportIntent(owner: owner, api: api,
            ids: uniqueNonEmptyIds(ids), imageURLs: imageURLs,
            direction: direction, velocity: velocityItemsPerSecond)
        applyLatestPredictiveIntent()
    }

    func releasePredictiveStoryIntent(owner: UUID) {
        guard latestPredictiveIntent?.owner == owner else { return }
        latestPredictiveIntent = nil
        latestInitialWarmSources = []
        cancelVisibleWarmWork()
        guard !isStoryViewerActive, touchLease == nil else { return }
        storyVideoPlaybackPool.prepare(sources: [], activeIdentity: nil)
        MediaImageCache.shared.updatePredictivePreheat([])
    }

    private func cancelVisibleWarmWork() {
        invalidateVisibleWarmIntent()
        visibleStackWarmTask?.cancel()
        visibleStackWarmTask = nil
        visibleStackWarmTaskID = nil
        backgroundPrefetchTask?.cancel()
        backgroundPrefetchTask = nil
        backgroundPrefetchTaskID = nil
        offlineHLSPreheatTask?.cancel()
        offlineHLSPreheatTask = nil
        offlineHLSPreheatTaskID = nil
    }

    private func applyLatestPredictiveIntent() {
        guard let intent = latestPredictiveIntent else { return }
        guard let api = intent.currentAPI else {
            latestPredictiveIntent = nil
            latestInitialWarmSources = []
            cancelVisibleWarmWork()
            if !isStoryViewerActive, touchLease == nil {
                storyVideoPlaybackPool.prepare(sources: [], activeIdentity: nil)
                MediaImageCache.shared.updatePredictivePreheat([])
            }
            return
        }
        guard !isStoryViewerActive, touchLease == nil else { return }
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        cancelVisibleWarmWork()
        guard NetworkQualityMonitor.shared.isConnected,
              UBEYEResourceMonitor.shared.allowsSpeculativeMedia else {
            storyVideoPlaybackPool.prepare(sources: [], activeIdentity: nil)
            MediaImageCache.shared.updatePredictivePreheat([])
            return
        }

        // Preserve completed matching players synchronously; never discard their
        // preroll merely because a touch lease or temporary budget has ended.
        let generation = beginVisibleWarmIntent(ids: intent.ids)
        prepareAvailableVisibleMedia(api: api, generation: generation)
        let limit = min(intent.ids.count, NetworkQualityMonitor.shared.stackPreheatLimit)
        let candidates = Array(intent.ids.prefix(limit))
        guard !candidates.isEmpty else { return }
        let taskID = UUID()
        visibleStackWarmTaskID = taskID
        MediaPerformance.mark("prefetch_intent kind=story direction=\(intent.direction.rawValue) velocity=\(String(format: "%.2f", intent.velocity)) count=\(limit)")
        visibleStackWarmTask = Task { @MainActor [weak self, api] in
            guard let self else { return }
            defer {
                if visibleStackWarmTaskID == taskID {
                    visibleStackWarmTask = nil
                    visibleStackWarmTaskID = nil
                }
            }
            _ = await api.restoreCachedStoryStacks(ids: candidates, limit: limit)
            guard canApplyVisibleIntent(api: api, generation: generation,
                session: intent.session, origin: intent.origin), latestPredictiveIntent === intent else { return }
            if intent.velocity.isFinite, abs(intent.velocity) >= 4 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard canApplyVisibleIntent(api: api, generation: generation,
                session: intent.session, origin: intent.origin), latestPredictiveIntent === intent else { return }
            await prepareVisibleStoryStacks(ids: candidates, api: api, generation: generation)
            guard canApplyVisibleIntent(api: api, generation: generation,
                session: intent.session, origin: intent.origin), latestPredictiveIntent === intent else { return }
            api.prefetchStoryStacks(ids: candidates, refresh: false, limit: limit,
                onStackReady: visiblePrefetchCompletion(api: api, generation: generation))
        }
    }

    func restoreAndPrefetchStoryStacks(
        ids: [String],
        api: APIClient,
        priority: MediaPreheatPriority,
        refresh: Bool,
        limit: Int
    ) {
        guard latestPredictiveIntent == nil, !isStoryViewerActive, touchLease == nil else { return }
        let uniqueIds = Array(uniqueNonEmptyIds(ids).prefix(limit))
        guard !uniqueIds.isEmpty else { return }
        cancelVisibleWarmWork()
        recordInitialWarmScope(api: api)
        let generation = beginVisibleWarmIntent(ids: uniqueIds)
        let session = api.feedSessionIdentity
        let origin = api.baseURLString
        let taskID = UUID()
        visibleStackWarmTaskID = taskID
        visibleStackWarmTask = Task { @MainActor [weak self, api] in
            guard let self else { return }
            defer {
                if visibleStackWarmTaskID == taskID {
                    visibleStackWarmTask = nil
                    visibleStackWarmTaskID = nil
                }
            }
            let restoredCount = await api.restoreCachedStoryStacks(ids: uniqueIds, limit: limit)
            guard canApplyVisibleIntent(api: api, generation: generation, session: session, origin: origin),
                  latestPredictiveIntent == nil else { return }
            MediaPerformance.mark("media_engine_restore_stacks priority=\(priority.rawValue) restored=\(restoredCount) candidates=\(uniqueIds.count)")
            await prepareVisibleStoryStacks(ids: uniqueIds, api: api, generation: generation)
            guard canApplyVisibleIntent(api: api, generation: generation, session: session, origin: origin),
                  latestPredictiveIntent == nil else { return }
            prefetchStoryStacks(ids: uniqueIds, api: api, priority: priority, refresh: refresh, limit: limit)
        }
    }

    func warmStoryOpen(storyId: String, adjacentIds: [String], api: APIClient) {
        guard StoryTouchPreparationLease.isAllowed(connected: NetworkQualityMonitor.shared.isConnected,
            viewerActive: isStoryViewerActive, resourceMode: UBEYEResourceMonitor.shared.mode),
              !storyId.isEmpty else { return }
        if touchLease?.matches(storyId: storyId, session: api.feedSessionIdentity) == true { return }
        cancelStoryOpenWarm()
        idleCleanupTask?.cancel()
        cancelVisibleWarmWork()
        suspendUpcomingStackWarm()
        upcomingStacks = []
        adjacentCreatorIntent = AdjacentCreatorIntent(storyId: storyId,
            ids: Array(uniqueNonEmptyIds(adjacentIds).filter { $0 != storyId }.prefix(2)), api: api)
        let lease = StoryTouchPreparationLease(storyId: storyId, session: api.feedSessionIdentity)
        touchLease = lease
        lastStoryOpenWarm = (storyId, Date())
        let cached = api.memoryCachedStoryStack(storyId: storyId)?.story ?? api.initialPlaybackDescriptor(storyId: storyId)?.story
        if let cached { prepareTouchedStack(cached, lease: lease, api: api) }
        touchLeaseExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self, self.touchLease?.id == lease.id else { return }
            self.cancelTouchedStoryPreparation()
        }
        let request = api.beginTouchedStoryStackRequest(storyId: storyId)
        touchedMetadataRequest = request
        touchedMetadataAPI = api
        storyOpenWarmTask = Task { @MainActor [weak self, api] in
            guard let self else { return }
            // The viewer can claim this request without restarting its network
            // transfer. Only an abandoned, unclaimed owner cancels the request.
            if let response = try? await request.task.value, !Task.isCancelled {
                prepareTouchedStack(response.story, lease: lease, api: api)
            }
        }
    }

    private func prepareTouchedStack(_ stack: StoryStack, lease: StoryTouchPreparationLease, api: APIClient) {
        guard touchLease?.id == lease.id, lease.matches(storyId: lease.storyId, session: api.feedSessionIdentity),
              !isStoryViewerActive,
              StoryTouchPreparationLease.isAllowed(connected: NetworkQualityMonitor.shared.isConnected,
                  viewerActive: false, resourceMode: UBEYEResourceMonitor.shared.mode) else { return }
        // Never warm later items or neighbors in the required lane.
        guard let item = stack.items.first else { return }
        if item.assetKind == .image {
            guard touchedImageTask == nil else { return }
            touchedImageTask = Task { @MainActor in
                _ = await MediaImageCache.shared.prepareForPresentation([ProgressiveImageDeliveryPolicy.startupURL(for: item)], timeout: .milliseconds(700))
            }
            return
        }
        guard item.isPlayableVideo else { return }
        touchedPlaybackIdentity = item.playbackIdentity
        storyVideoPlaybackPool.prepare(sources: [item.playbackSource], activeIdentity: item.playbackIdentity)
        MediaPerformance.mark("media_engine_touch_required id=\(lease.storyId)")
    }

    func cancelTouchedStoryPreparation() {
        guard touchLease != nil, !isStoryViewerActive else { return }
        cancelStoryOpenWarm()
        lastStoryOpenWarm = nil
        adjacentCreatorIntent = nil
        upcomingStacks = []
        suspendUpcomingStackWarm()
        if latestPredictiveIntent != nil {
            applyLatestPredictiveIntent()
        } else {
            storyVideoPlaybackPool.prepare(sources: [], activeIdentity: nil)
        }
    }

    func recordViewerNavigation(delta: Int) {
        if delta != 0 { viewerNavigationDirection = delta > 0 ? 1 : -1 }
    }

    // Publish navigation intent before SwiftUI activates the destination. Budget
    // notifications during player attachment must protect the destination, not
    // the player that was visible in the preceding frame.
    func commitViewerIntent(stack: StoryStack, index: Int, activeIdentity: String?) {
        latestViewerIntent = (stack, index, activeIdentity)
    }

    private func cancelStoryOpenWarm(preserveImageLoad: Bool = false, claimedStoryId: String? = nil) {
        if let request = touchedMetadataRequest {
            touchedMetadataAPI?.releaseTouchedStoryStackRequest(request,
                claimedByViewer: request.storyId == claimedStoryId)
        }
        touchedMetadataRequest = nil
        touchedMetadataAPI = nil
        if !preserveImageLoad {
            touchedImageTask?.cancel()
            touchedImageTask = nil
        }
        touchLeaseExpiryTask?.cancel()
        touchLeaseExpiryTask = nil
        touchLease = nil
        touchedPlaybackIdentity = nil
        storyOpenWarmTask?.cancel()
        storyOpenWarmTask = nil
        storyOpenGeneration += 1
    }

    func prepareInitialStoryStacks(
        ids: [String],
        embeddedStacks: [String: StoryStackResponse]?
    ) {
        guard latestPredictiveIntent == nil, !isStoryViewerActive, touchLease == nil,
              let embeddedStacks else {
            return
        }

        let playerLimit = min(NetworkQualityMonitor.shared.retainedPreparedPlayerLimit, 3)
        let orderedStacks = uniqueNonEmptyIds(ids).compactMap { embeddedStacks[$0]?.story }
        prepareVisibleImages(in: orderedStacks, fallbackURLs: [])
        let sources = Self.initialVideoSources(
            in: orderedStacks,
            limit: playerLimit
        )
        guard !sources.isEmpty else {
            return
        }

        latestInitialWarmSources = hasCurrentInitialWarmScope ? sources : []
        storyVideoPlaybackPool.prepare(sources: sources, activeIdentity: nil)
        scheduleOfflineHLSPreheat(sources: sources)
        MediaPerformance.mark(
            "media_engine_embedded_video_warm candidates=\(sources.count) limit=\(playerLimit)"
        )
    }

    func prepare(
        stack: StoryStack,
        around index: Int,
        activeIdentity: String?,
        promoteActiveIfNeeded: Bool = true
    ) {
        latestViewerIntent = (stack, index, activeIdentity)
        refreshUpcomingStacks()
        MediaPreheater.preheat(
            stack: stack,
            around: index,
            preheatVideoAssets: false,
            direction: viewerNavigationDirection,
            additionalItems: upcomingStacks.prefix(1).compactMap { $0.items.first }
        )
        let sources = Self.viewerVideoSources(stack: stack, around: index, upcomingStacks: upcomingStacks, mode: playerPreparationMode(), direction: viewerNavigationDirection)
        storyVideoPlaybackPool.prepare(
            sources: sources,
            activeIdentity: activeIdentity,
            promoteActiveIfNeeded: promoteActiveIfNeeded,
            preservingNearestInFlight: NetworkQualityMonitor.shared.preservesNearestPreparation,
            allowingNearestDuringStartup: NetworkQualityMonitor.shared.allowsNearestStartupPreparation
        )
        scheduleOfflineHLSPreheat(
            sources: sources.filter { $0.identity != activeIdentity }
        )
    }

    func storyViewerDidAppear(storyId: String) {
        invalidateVisibleWarmIntent()
        // Its bounded image consumer may overlap viewer attachment so the same
        // transfer can be adopted without a cancel/restart gap.
        cancelStoryOpenWarm(preserveImageLoad: true, claimedStoryId: storyId)
        viewerNavigationDirection = 1
        if adjacentCreatorIntent?.storyId != storyId || adjacentCreatorIntent?.currentAPI == nil {
            adjacentCreatorIntent = nil
            upcomingStacks = []
            suspendUpcomingStackWarm()
        }
        isStoryViewerActive = true
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        backgroundPrefetchTask?.cancel()
        backgroundPrefetchTask = nil
        visibleStackWarmTask?.cancel()
        visibleStackWarmTask = nil
        offlineHLSPreheatTask?.cancel()
        offlineHLSPreheatTask = nil
        Task(priority: .utility) {
            await HLSOfflineCache.shared.suspendSpeculativeDownloads()
        }
    }

    func storyViewerDidDisappear() {
        cancelStoryOpenWarm()
        lastStoryOpenWarm = nil
        isStoryViewerActive = false
        latestViewerIntent = nil
        adjacentCreatorIntent = nil
        upcomingStacks = []
        suspendUpcomingStackWarm()
        idleCleanupTask?.cancel()
        if latestPredictiveIntent != nil {
            applyLatestPredictiveIntent()
            return
        }
        idleCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, latestPredictiveIntent == nil,
                  touchLease == nil, !isStoryViewerActive else { return }
            storyVideoPlaybackPool.removeAll()
        }
    }

    func removeAll() {
        removeAll(reason: "manual")
    }

    private func removeAll(reason: String) {
        invalidateVisibleWarmIntent()
        cancelStoryOpenWarm()
        lastStoryOpenWarm = nil
        // Memory pressure discards heavy work, but keeps the weak, scoped intent
        // so the resource recovery notification can resume the same visible screen.
        if reason != "memory_warning" { latestPredictiveIntent = nil }
        latestViewerIntent = nil
        latestInitialWarmSources = []
        initialWarmAPI = nil
        initialWarmSession = nil
        initialWarmOrigin = nil
        upcomingStacks = []
        adjacentCreatorIntent = nil
        suspendUpcomingStackWarm()
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        backgroundPrefetchTask?.cancel()
        backgroundPrefetchTask = nil
        visibleStackWarmTask?.cancel()
        visibleStackWarmTask = nil
        offlineHLSPreheatTask?.cancel()
        offlineHLSPreheatTask = nil
        storyVideoPlaybackPool.removeAll()
        if reason == "memory_warning" { MediaImageCache.shared.trimForMemoryPressure() }
        else { MediaImageCache.shared.removeAll() }
        MediaPerformance.mark("media_engine_clear reason=\(reason)")
    }

    private func suspendUpcomingStackWarm() {
        crossStackWarmTask?.cancel()
        crossStackWarmTask = nil
        crossStackGeneration += 1
    }

    private func refreshUpcomingStacks() {
        guard isStoryViewerActive, let intent = adjacentCreatorIntent else { return }
        guard let api = intent.currentAPI else {
            adjacentCreatorIntent = nil
            upcomingStacks = []
            suspendUpcomingStackWarm()
            return
        }
        // Keep the API cache authoritative after same-account invalidation, and
        // apply optimistic deletion tombstones even before that cache is cleared.
        // The request ID may name an older story than the returned stack ID.
        var readyRequestIDs = Set<String>()
        upcomingStacks = intent.ids.compactMap { id in
            guard let stack = api.memoryCachedStoryStack(storyId: id)?.story ??
                api.initialPlaybackDescriptor(storyId: id)?.story else { return nil }
            readyRequestIDs.insert(id)
            return api.storyDeletions.filtering(stack)
        }
        let limit = min(2, max(0, adjacentStackLimit(latestViewerIntent?.identity)))
        guard limit > 0 else {
            if crossStackWarmTask != nil { suspendUpcomingStackWarm() }
            return
        }
        guard crossStackWarmTask == nil else { return }
        let candidates = intent.ids.prefix(limit).filter { !readyRequestIDs.contains($0) }
        guard !candidates.isEmpty else { return }
        let generation = crossStackGeneration
        crossStackWarmTask = Task { @MainActor [weak self, weak api] in
            guard let self, let api else { return }
            defer { if generation == crossStackGeneration { crossStackWarmTask = nil } }
            for id in candidates {
                guard canApplyAdjacentIntent(intent, generation: generation) else { return }
                let cached = await api.cachedStoryStackForDisplay(storyId: id)
                guard canApplyAdjacentIntent(intent, generation: generation) else { return }
                if cached == nil { _ = try? await api.storyStack(storyId: id, refresh: false) }
                guard canApplyAdjacentIntent(intent, generation: generation) else { return }
                // Re-read through the cache/deletion policy instead of retaining
                // an independently owned copy of a completed response.
                if let viewer = latestViewerIntent {
                    prepare(stack: viewer.stack, around: viewer.index, activeIdentity: viewer.identity, promoteActiveIfNeeded: false)
                }
            }
        }
    }

    private func canApplyAdjacentIntent(_ intent: AdjacentCreatorIntent, generation: Int) -> Bool {
        !Task.isCancelled && generation == crossStackGeneration &&
            adjacentCreatorIntent === intent && intent.currentAPI != nil && isStoryViewerActive &&
            adjacentStackLimit(latestViewerIntent?.identity) > 0
    }

    static func viewerVideoSources(stack: StoryStack, around index: Int, upcomingStacks: [StoryStack], mode: UBEYEAdaptiveMode = .standard, direction: Int = 1) -> [StoryVideoPlaybackSource] {
        let indices = StoryWarmOrder.indices(active: index, count: stack.items.count, mode: mode, direction: direction)
        var items = indices.map { stack.items[$0] }
        if mode == .standard, direction >= 0 {
            // Reserve one early slot across the creator boundary, after the next
            // story in this stack and before more distant same-creator stories.
            // Photos warm separately; skip videos still being processed.
            let openingVideos = upcomingStacks.prefix(index >= stack.items.count - 2 ? 2 : 1).compactMap { $0.items.first(where: \.isPlayableVideo) }
            items.insert(contentsOf: openingVideos, at: min(items.count, 2))
        }
        return items.filter(\.isPlayableVideo).map(\.playbackSource)
    }

    private func adjacentVideoSources(
        in stack: StoryStack,
        around itemIndex: Int
    ) -> [StoryVideoPlaybackSource] {
        orderedNearbyStoryItems(in: stack, around: itemIndex)
            .filter(\.isPlayableVideo)
            .map(\.playbackSource)
    }

    @discardableResult
    private func beginVisibleWarmIntent(ids: [String]) -> Int {
        visibleWarmGeneration += 1
        visibleWarmIds = ids
        return visibleWarmGeneration
    }

    private func invalidateVisibleWarmIntent() {
        visibleWarmGeneration += 1
        visibleWarmIds = []
    }

    private func canApplyVisibleIntent(api: APIClient, generation: Int, session: String, origin: String) -> Bool {
        !Task.isCancelled && generation == visibleWarmGeneration && !isStoryViewerActive && touchLease == nil &&
            api.feedSessionIdentity == session && api.baseURLString == origin &&
            NetworkQualityMonitor.shared.isConnected && UBEYEResourceMonitor.shared.allowsSpeculativeMedia
    }

    private func visiblePrefetchCompletion(api: APIClient, generation: Int) -> @MainActor (StoryStackResponse) -> Void {
        let session = api.feedSessionIdentity
        let origin = api.baseURLString
        return { [weak self, weak api] _ in
            guard let self, let api,
                  self.canApplyVisibleIntent(api: api, generation: generation, session: session, origin: origin) else { return }
            self.prepareAvailableVisibleMedia(api: api, generation: generation)
        }
    }

    private func prepareAvailableVisibleMedia(api: APIClient, generation: Int) {
        guard generation == visibleWarmGeneration, !isStoryViewerActive, touchLease == nil else { return }
        if let intent = latestPredictiveIntent {
            guard intent.currentAPI === api else { return }
        }
        let stacks = visibleWarmIds.compactMap {
            api.memoryCachedStoryStack(storyId: $0)?.story ?? api.initialPlaybackDescriptor(storyId: $0)?.story
        }
        prepareVisibleImages(in: stacks, fallbackURLs: latestPredictiveIntent?.imageURLs ?? [])
        let limit = min(NetworkQualityMonitor.shared.retainedPreparedPlayerLimit, 3)
        let sources = Self.initialVideoSources(in: stacks, limit: limit)
        if latestPredictiveIntent == nil { latestInitialWarmSources = sources }
        storyVideoPlaybackPool.prepare(sources: sources, activeIdentity: nil,
            suspendNewWork: NetworkQualityMonitor.shared.preparedPlayerLimit == 0)
        scheduleOfflineHLSPreheat(sources: sources)
        MediaPerformance.mark("media_engine_visible_video_warm candidates=\(sources.count) limit=\(limit)")
    }

    private func prepareVisibleImages(in stacks: [StoryStack], fallbackURLs: [URL]) {
        // Derive one complete desired set for all accepted stacks. A metadata
        // completion for one creator must not cancel another creator's image.
        let items = stacks.flatMap { Array($0.items.prefix(3)) }
        let displayURLs = items.filter { $0.assetKind == .image }.map { ProgressiveImageDeliveryPolicy.startupURL(for: $0) }
        let placeholders = items.flatMap { [$0.playbackPlaceholderUrl, $0.playbackThumbnailUrl].compactMap { $0 } }
        var seen = Set<URL>()
        let urls = (displayURLs + fallbackURLs + placeholders).filter { seen.insert($0).inserted }
        let limit = NetworkQualityMonitor.shared.isConnected && UBEYEResourceMonitor.shared.allowsSpeculativeMedia
            ? min(12, NetworkQualityMonitor.shared.imagePreheatLimit) : 0
        MediaImageCache.shared.updatePredictivePreheat(urls, limit: limit)
    }

    private func prepareVisibleStoryStacks(ids: [String], api: APIClient, generation: Int) async {
        let session = api.feedSessionIdentity
        let origin = api.baseURLString
        guard canApplyVisibleIntent(api: api, generation: generation, session: session, origin: origin) else { return }
        for id in ids {
            if api.memoryCachedStoryStack(storyId: id) == nil, api.initialPlaybackDescriptor(storyId: id) == nil {
                _ = await api.cachedStoryStackForDisplay(storyId: id)
            }
            guard canApplyVisibleIntent(api: api, generation: generation, session: session, origin: origin) else { return }
        }
        prepareAvailableVisibleMedia(api: api, generation: generation)
    }

    private func recordInitialWarmScope(api: APIClient) {
        if let session = initialWarmSession,
           session != api.feedSessionIdentity || initialWarmOrigin != api.baseURLString {
            // Never attach the preceding account's prepared sources to a new
            // session while its replacement metadata is still in flight.
            latestInitialWarmSources = []
            invalidateVisibleWarmIntent()
            if !isStoryViewerActive, touchLease == nil {
                storyVideoPlaybackPool.prepare(sources: [], activeIdentity: nil)
                MediaImageCache.shared.updatePredictivePreheat([])
            }
        }
        initialWarmAPI = api
        initialWarmSession = api.feedSessionIdentity
        initialWarmOrigin = api.baseURLString
    }

    private var hasCurrentInitialWarmScope: Bool {
        guard let api = initialWarmAPI else { return false }
        return api.feedSessionIdentity == initialWarmSession && api.baseURLString == initialWarmOrigin
    }

    private func scheduleOfflineHLSPreheat(
        sources: [StoryVideoPlaybackSource]
    ) {
        guard !sources.isEmpty,
              UBEYEResourceMonitor.shared.mode == .standard else { return }
        let intent = latestPredictiveIntent
        let scopedAPI = intent?.currentAPI ?? initialWarmAPI
        guard let scopedAPI else { return }
        let session = intent?.session ?? initialWarmSession
        let origin = intent?.origin ?? initialWarmOrigin
        guard scopedAPI.feedSessionIdentity == session, scopedAPI.baseURLString == origin else { return }

        offlineHLSPreheatTask?.cancel()
        let taskID = UUID()
        let generation = visibleWarmGeneration
        offlineHLSPreheatTaskID = taskID
        offlineHLSPreheatTask = Task { @MainActor [weak self, weak scopedAPI] in
            guard let self else { return }
            defer {
                if offlineHLSPreheatTaskID == taskID {
                    offlineHLSPreheatTask = nil
                    offlineHLSPreheatTaskID = nil
                }
            }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, offlineHLSPreheatTaskID == taskID,
                  generation == visibleWarmGeneration, !isStoryViewerActive, touchLease == nil,
                  let scopedAPI, scopedAPI.feedSessionIdentity == session, scopedAPI.baseURLString == origin else { return }
            let limit = NetworkQualityMonitor.shared.offlineHLSPreheatLimit
            let maximumAssets = NetworkQualityMonitor.shared.offlineHLSCacheMaxAssets
            guard limit > 0, maximumAssets > 0 else { return }
            await HLSOfflineCache.shared.preheat(
                sources,
                limit: limit,
                policy: .init(maximumAssets: maximumAssets)
            )
        }
    }

    static func initialVideoSources(
        in stacks: [StoryStack],
        limit: Int
    ) -> [StoryVideoPlaybackSource] {
        guard limit > 0 else {
            return []
        }

        var seen = Set<String>()
        var sources: [StoryVideoPlaybackSource] = []
        for stack in stacks {
            guard let source = stack.items
                .prefix(3)
                .first(where: \.isPlayableVideo)?
                .playbackSource,
                  seen.insert(source.identity).inserted else {
                continue
            }

            sources.append(source)
            if sources.count == limit {
                break
            }
        }
        return sources
    }

    private func orderedNearbyStoryItems(in stack: StoryStack, around itemIndex: Int) -> [StoryStackItem] {
        guard stack.items.indices.contains(itemIndex) else {
            return []
        }

        let candidates: [Int] = switch UBEYEResourceMonitor.shared.mode {
        case .standard:
            [itemIndex, itemIndex + 1, itemIndex + 2, itemIndex + 3, itemIndex - 1]
        case .constrained:
            [itemIndex, itemIndex + 1]
        case .critical:
            [itemIndex]
        }
        var seen = Set<Int>()
        return candidates
            .filter { index in
                stack.items.indices.contains(index) && seen.insert(index).inserted
            }
            .map { stack.items[$0] }
    }

    private func uniqueNonEmptyIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids
            .filter { !$0.isEmpty }
            .filter { seen.insert($0).inserted }
    }

    private func prefetchLimit(priority: MediaPreheatPriority, requestedLimit: Int) -> Int {
        let networkLimit = NetworkQualityMonitor.shared.stackPreheatLimit
        let priorityLimit: Int

        switch priority {
        case .active:
            priorityLimit = 3
        case .next, .previous:
            priorityLimit = 5
        case .visible:
            priorityLimit = 8
        case .background:
            priorityLimit = NetworkQualityMonitor.shared.isConstrained ? 3 : 10
        }

        return min(requestedLimit, priorityLimit, networkLimit)
    }
}

@MainActor
final class StoryVideoPlaybackPool: ObservableObject {
    static let preparationAvailable = Notification.Name("ubeye.videoPreparationAvailable")
    nonisolated static let defaultHandoffWait: Duration = .milliseconds(300)

    struct PreparedPlayer {
        enum HandoffStage: String {
            case staged
            case ready
            case prerolled
            case frameReady
        }

        let player: AVPlayer
        let playbackURL: URL
        let cacheState: String
        let wasPrerolled: Bool
        let handoffStage: HandoffStage
        let displaySurface: AspectFitPlayerView
        let preparationMilliseconds: Int
        let selectedRenditionSize: CGSize?
        let playbackExpiresAt: Date?
        @MainActor var hasDisplayableFirstFrame: Bool {
            let seconds = player.currentTime().seconds
            return wasPrerolled && displaySurface.player === player &&
                displaySurface.playerLayer.isReadyForDisplay && seconds.isFinite && abs(seconds) <= 0.05
        }

        @MainActor
        init(
            player: AVPlayer,
            playbackURL: URL,
            cacheState: String,
            wasPrerolled: Bool = false,
            handoffStage: HandoffStage? = nil,
            displaySurface: AspectFitPlayerView? = nil,
            preparationMilliseconds: Int = 0,
            selectedRenditionSize: CGSize? = nil,
            playbackExpiresAt: Date? = nil
        ) {
            self.player = player
            self.playbackURL = playbackURL
            self.cacheState = cacheState
            self.wasPrerolled = wasPrerolled
            self.handoffStage = handoffStage ?? (wasPrerolled ? .prerolled : .ready)
            self.displaySurface = displaySurface ?? AspectFitPlayerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            self.displaySurface.attach(player)
            self.preparationMilliseconds = preparationMilliseconds
            self.selectedRenditionSize = selectedRenditionSize
            self.playbackExpiresAt = playbackExpiresAt
        }
    }

    private struct Preparation {
        let id: UUID
        let task: Task<Void, Never>
        let startedAt: TimeInterval
    }

    private struct StagedPlayer {
        let preparationID: UUID
        let prepared: PreparedPlayer
    }

    private var preparedPlayers: [String: PreparedPlayer] = [:]
    private var stagedPlayers: [String: StagedPlayer] = [:]
    private var prepareTasks: [String: Preparation] = [:]
    private var desiredIdentities = Set<String>()
    private var acquiringIdentities = Set<String>()
    private var preferredPreparationIdentity: String?
    private var activePreparationIdentity: String?
    private var queuedSources: [StoryVideoPlaybackSource] = []
    private var promotedActiveSource: StoryVideoPlaybackSource?
    private var speculativeWorkSuspended = false
    private var allowingNearestDuringStartup = false
    private var preservedPreparationIdentity: String?
    private var preparationTimeoutTasks: [String: Task<Void, Never>] = [:]
    private var failedPreparationUntil: [String: TimeInterval] = [:]
    private var preparationCosts = StoryPreparationCostHistory()
    private let preparationTimeoutOverride: Duration?
    private let preparationConcurrencyOverride: Int?
    private final class CheckedOutPlayer {
        weak var player: AVPlayer?
        init(_ player: AVPlayer) { self.player = player }
    }
    private var checkedOutPlayers: [String: CheckedOutPlayer] = [:]
    private let playerBuilder: (
        StoryVideoPlaybackSource,
        @escaping @MainActor (PreparedPlayer) -> Void
    ) async -> PreparedPlayer?
    private let preparedPlayerLimitOverride: Int?
    private var maxPreparedPlayers: Int {
        min(preparedPlayerLimitOverride ?? NetworkQualityMonitor.shared.preparedPlayerLimit, 3)
    }

    init() {
        playerBuilder = Self.buildPreparedPlayer
        preparedPlayerLimitOverride = nil
        preparationTimeoutOverride = nil
        preparationConcurrencyOverride = nil
    }

    init(
        maxPreparedPlayers: Int,
        preparationTimeout: Duration? = nil,
        preparationConcurrency: Int = 1,
        playerBuilder: @escaping (URL) async -> PreparedPlayer?
    ) {
        self.playerBuilder = { source, _ in
            await playerBuilder(source.url)
        }
        preparedPlayerLimitOverride = max(0, maxPreparedPlayers)
        preparationTimeoutOverride = preparationTimeout
        preparationConcurrencyOverride = min(2, max(1, preparationConcurrency))
    }

    init(
        maxPreparedPlayers: Int,
        preparationTimeout: Duration? = nil,
        preparationConcurrency: Int = 1,
        stagedPlayerBuilder: @escaping (
            StoryVideoPlaybackSource,
            @escaping @MainActor (PreparedPlayer) -> Void
        ) async -> PreparedPlayer?
    ) {
        playerBuilder = stagedPlayerBuilder
        preparedPlayerLimitOverride = max(0, maxPreparedPlayers)
        preparationTimeoutOverride = preparationTimeout
        preparationConcurrencyOverride = min(2, max(1, preparationConcurrency))
    }

    func takePreparedPlayer(
        for source: StoryVideoPlaybackSource,
        waitUpTo waitDuration: Duration = defaultHandoffWait,
        completedOnly: Bool = false
    ) async -> PreparedPlayer? {
        if let prepared = preparedPlayers[source.identity],
           !StoryPlaybackURLPolicy.canHandOff(expiresAt: prepared.playbackExpiresAt) {
            discardExpiredPreparation(identity: source.identity)
        }
        if let staged = stagedPlayers[source.identity],
           !StoryPlaybackURLPolicy.canHandOff(expiresAt: staged.prepared.playbackExpiresAt) {
            discardExpiredPreparation(identity: source.identity)
        }
        if completedOnly { return await checkOutPreparedPlayer(for: source.identity) }
        let waitStartedAt = Date()
        let identity = source.identity
        acquiringIdentities.insert(identity)
        defer {
            acquiringIdentities.remove(identity)
            prune(keeping: desiredIdentities)
            drainPreparations()
        }

        if let prepared = await checkOutPreparedPlayer(for: identity) {
            logPoolWait(result: "hit", url: source.url, startedAt: waitStartedAt)
            return prepared
        }

        if let staged = await checkOutStagedPlayer(for: identity) {
            logPoolWait(result: "staged_handoff", url: source.url, startedAt: waitStartedAt)
            return staged
        }

        guard let preparation = prepareTasks[identity] else {
            desiredIdentities.remove(identity)
            logPoolWait(result: "miss", url: source.url, startedAt: waitStartedAt)
            return nil
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: waitDuration)

        while clock.now < deadline {
            guard !Task.isCancelled else {
                cancelPreparation(preparation, for: identity)
                desiredIdentities.remove(identity)
                return nil
            }

            if let prepared = await checkOutPreparedPlayer(for: identity) {
                logPoolWait(result: "handoff", url: source.url, startedAt: waitStartedAt)
                return prepared
            }

            if let staged = await checkOutStagedPlayer(for: identity) {
                logPoolWait(result: "staged_handoff", url: source.url, startedAt: waitStartedAt)
                return staged
            }

            guard prepareTasks[identity]?.id == preparation.id else {
                break
            }

            try? await Task.sleep(for: .milliseconds(10))
        }

        if let prepared = await checkOutPreparedPlayer(for: identity) {
            logPoolWait(result: "handoff", url: source.url, startedAt: waitStartedAt)
            return prepared
        }

        if let staged = await checkOutStagedPlayer(for: identity) {
            logPoolWait(result: "staged_handoff", url: source.url, startedAt: waitStartedAt)
            return staged
        }

        // A timed-out preparation must not continue downloading beside the active
        // player's fresh request. That duplicate HLS traffic can starve both players
        // and was the source of intermittent mid-story stalls after rapid navigation.
        cancelPreparation(preparation, for: identity)
        desiredIdentities.remove(identity)
        logPoolWait(result: "timeout_cancelled", url: source.url, startedAt: waitStartedAt)
        return nil
    }

    private func discardExpiredPreparation(identity: String) {
        if let task = prepareTasks[identity] { cancelPreparation(task, for: identity) }
        let prepared = preparedPlayers.removeValue(forKey: identity)
        let staged = stagedPlayers.removeValue(forKey: identity)?.prepared
        for entry in [prepared, staged].compactMap({ $0 }) {
            entry.player.cancelPendingPrerolls()
            entry.player.replaceCurrentItem(with: nil)
            entry.displaySurface.attach(nil)
        }
    }

    func takePreparedPlayer(
        for url: URL,
        waitUpTo waitDuration: Duration = defaultHandoffWait
    ) async -> PreparedPlayer? {
        await takePreparedPlayer(
            for: .urlBacked(url),
            waitUpTo: waitDuration
        )
    }

    private func hasCheckedOutPlayer(for identity: String) -> Bool {
        if let player = checkedOutPlayers[identity]?.player, player.currentItem != nil { return true }
        checkedOutPlayers[identity] = nil
        return false
    }

    func hasPreparation(for identity: String) -> Bool {
        preparedPlayers[identity] != nil || stagedPlayers[identity] != nil || prepareTasks[identity] != nil
    }

    func suspendSpeculativePreparations(activeIdentity: String?, preservingNearest: Bool = false) {
        speculativeWorkSuspended = true
        preservedPreparationIdentity = preservingNearest ? nearestInFlightIdentity(excluding: activeIdentity) : nil
        for identity in Array(prepareTasks.keys) where identity != activeIdentity &&
            !acquiringIdentities.contains(identity) && identity != preservedPreparationIdentity {
            if let preparation = prepareTasks[identity] { cancelPreparation(preparation, for: identity) }
        }
        if let identity = preservedPreparationIdentity, let staged = stagedPlayers[identity] {
            prioritize(staged.prepared.player, identity: identity)
        }
    }

    private func nearestInFlightIdentity(excluding activeIdentity: String?) -> String? {
        let nearest = queuedSources.first {
            $0.identity != activeIdentity && preparedPlayers[$0.identity] == nil && !hasCheckedOutPlayer(for: $0.identity)
        }
        return nearest.flatMap { prepareTasks[$0.identity] != nil ? $0.identity : nil }
    }

    func prepare(
        sources: [StoryVideoPlaybackSource],
        activeIdentity: String?,
        promoteActiveIfNeeded: Bool = true,
        suspendNewWork: Bool = false,
        preservingNearestInFlight: Bool = false,
        allowingNearestDuringStartup: Bool = false
    ) {
        checkedOutPlayers = checkedOutPlayers.filter { $0.value.player?.currentItem != nil }
        let desiredSources = Self.prioritizedSources(
            sources: sources,
            activeIdentity: activeIdentity,
            limit: preparedPlayerLimitOverride.map { min($0, 3) } ?? NetworkQualityMonitor.shared.retainedPreparedPlayerLimit
        )
        let suspendsNewWork = suspendNewWork || maxPreparedPlayers == 0
        speculativeWorkSuspended = suspendsNewWork
        self.allowingNearestDuringStartup = allowingNearestDuringStartup && !suspendsNewWork
        queuedSources = desiredSources
        preferredPreparationIdentity = desiredSources.first?.identity
        activePreparationIdentity = activeIdentity
        preservedPreparationIdentity = suspendsNewWork && preservingNearestInFlight
            ? nearestInFlightIdentity(excluding: activeIdentity) : nil
        let preparationIdentities = Set(desiredSources.filter { !isPreparationCoolingDown($0.identity) }
            .prefix(suspendsNewWork ? 0 : maxPreparedPlayers).map(\.identity))

        var nextDesiredIdentities = Set(desiredSources.map(\.identity))
        promotedActiveSource = promoteActiveIfNeeded
            ? activeIdentity.flatMap { identity in
                sources.first(where: { $0.identity == identity })
            }
            : nil
        if let activeIdentity {
            if promotedActiveSource != nil ||
                preparedPlayers[activeIdentity] != nil ||
                stagedPlayers[activeIdentity] != nil ||
                prepareTasks[activeIdentity] != nil {
                // Retaining an existing destination is independent of permission to
                // start a new active preparation. Visibility/budget observers can run
                // before the destination controller checks out its staged player.
                // Preserve a player that was warmed immediately before navigation long
                // enough for the active viewer to claim it. If launch warming missed,
                // promote the exact active source now. It does not consume the adjacent
                // player budget and is removed by takePreparedPlayer.
                nextDesiredIdentities.insert(activeIdentity)
            }
        }

        desiredIdentities = nextDesiredIdentities
        failedPreparationUntil = failedPreparationUntil.filter { desiredIdentities.contains($0.key) }
        prune(keeping: desiredIdentities)
        for (identity, prepared) in preparedPlayers {
            prioritize(prepared.player, identity: identity)
        }
        for (identity, staged) in stagedPlayers {
            prioritize(staged.prepared.player, identity: identity)
        }
        // Keep completed players, but cancel speculative work outside the current
        // start budget. A one-player upload budget must not start three retained slots.
        for identity in Array(prepareTasks.keys) where identity != activeIdentity &&
            !acquiringIdentities.contains(identity) && !preparationIdentities.contains(identity) &&
            identity != preservedPreparationIdentity {
            if let preparation = prepareTasks[identity] { cancelPreparation(preparation, for: identity) }
        }

        drainPreparations()
    }

    private var speculativeAdmissionLimit: Int {
        guard !speculativeWorkSuspended else { return 0 }
        // Injected builders do not depend on the host's live network or upload state.
        if let preparedPlayerLimitOverride { return min(3, preparedPlayerLimitOverride) }
        let network = NetworkQualityMonitor.shared
        return StoryPreparationAdmissionPolicy.limit(configured: maxPreparedPlayers,
            throughput: network.measuredThroughputBitsPerSecond,
            metered: network.isCellular || network.isExpensive,
            uploading: StoryUploadPriority.shared.isUploading,
            resourceLimited: network.playerPreparationMode != .standard,
            estimatedSeconds: preparationCosts.estimate(path: network.telemetryNetworkClass),
            leadDuration: queuedSources.first?.durationSeconds)
    }

    private func speculativeConcurrency(admitted: Int) -> Int {
        if let preparationConcurrencyOverride { return min(admitted, preparationConcurrencyOverride) }
        return min(admitted, NetworkQualityMonitor.shared.preparationConcurrencyLimit)
    }

    /// Retention bounds the whole window; concurrency bounds only unfinished
    /// preparations. Required playback always bypasses the speculative lane.
    private func drainPreparations() {
        if let source = promotedActiveSource, desiredIdentities.contains(source.identity),
           !hasCheckedOutPlayer(for: source.identity), preparedPlayers[source.identity] == nil,
           prepareTasks[source.identity] == nil, stagedPlayers[source.identity] == nil,
           !isPreparationCoolingDown(source.identity) {
            startPreparation(source)
        }
        let admission = speculativeAdmissionLimit
        let candidates = queuedSources.filter {
            desiredIdentities.contains($0.identity) && !isPreparationCoolingDown($0.identity)
        }.prefix(admission).filter {
            !hasCheckedOutPlayer(for: $0.identity) && preparedPlayers[$0.identity] == nil
        }
        let next = Array(candidates.prefix(allowingNearestDuringStartup ? 1 : speculativeConcurrency(admitted: admission)))
        let nextIdentities = Set(next.map(\.identity))
        let requiredInFlight = !acquiringIdentities.isEmpty ||
            prepareTasks.keys.contains(where: { $0 == activePreparationIdentity })
        for identity in Array(prepareTasks.keys) where identity != activePreparationIdentity &&
            !acquiringIdentities.contains(identity) && identity != preservedPreparationIdentity &&
            ((requiredInFlight && !allowingNearestDuringStartup) || !nextIdentities.contains(identity)) {
            if let preparation = prepareTasks[identity] {
                cancelPreparation(preparation, for: identity, reason: "reprioritized")
            }
        }
        // During ordinary startup one existing nearest transfer may finish at
        // low priority, but no new neighbor competes with required attachment.
        guard (!requiredInFlight || allowingNearestDuringStartup), !speculativeWorkSuspended else { return }
        for source in next where prepareTasks[source.identity] == nil && stagedPlayers[source.identity] == nil {
            startPreparation(source)
        }
    }

    private func isPreparationCoolingDown(_ identity: String) -> Bool {
        (failedPreparationUntil[identity] ?? 0) > ProcessInfo.processInfo.systemUptime
    }

    private func startPreparation(_ source: StoryVideoPlaybackSource) {
        let identity = source.identity
        let preparationID = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let path = NetworkQualityMonitor.shared.telemetryNetworkClass
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  self.prepareTasks[identity]?.id == preparationID else { return }
            let prepareStartedAt = Date()
            let prepareInterval = MediaPerformance.beginInterval("video_player_prepared url=\(source.url.lastPathComponent)")
            MediaPerformance.mark("video_prefetch phase=start rank=\(self.queuedSources.firstIndex(of: source).map { $0 + 1 } ?? 0)")
            let prepared = await self.playerBuilder(source) { [weak self] staged in
                self?.publishStagedPlayer(staged, for: identity, preparationID: preparationID,
                    startedAt: prepareStartedAt, sourceURL: source.url)
            }
            guard let prepared else {
                MediaPerformance.cancelInterval(prepareInterval, reason: "failed_or_cancelled")
                guard self.prepareTasks[identity]?.id == preparationID else { return }
                self.failedPreparationUntil[identity] = ProcessInfo.processInfo.systemUptime + 5
                if let owned = self.prepareTasks[identity] { self.cancelPreparation(owned, for: identity, reason: "failed") }
                self.drainPreparations()
                return
            }
            guard !Task.isCancelled, self.prepareTasks[identity]?.id == preparationID else {
                if self.checkedOutPlayers[identity]?.player !== prepared.player {
                    prepared.player.cancelPendingPrerolls()
                    prepared.player.pause()
                    prepared.player.replaceCurrentItem(with: nil)
                    prepared.displaySurface.attach(nil)
                }
                MediaPerformance.cancelInterval(prepareInterval, reason: "staged_handoff_or_cancelled")
                return
            }
            self.finishPreparation(id: preparationID, for: identity)
            self.stagedPlayers[identity] = nil
            guard self.desiredIdentities.contains(identity) || self.acquiringIdentities.contains(identity) else {
                prepared.player.cancelPendingPrerolls()
                prepared.player.pause()
                prepared.player.replaceCurrentItem(with: nil)
                prepared.displaySurface.attach(nil)
                MediaPerformance.cancelInterval(prepareInterval, reason: "no_longer_adjacent")
                return
            }
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
            self.preparationCosts.record(seconds: elapsed, path: path)
            self.prioritize(prepared.player, identity: identity)
            self.preparedPlayers[identity] = prepared
            MediaPerformance.mark("video_prefetch phase=ready preparation_ms=\(Int(elapsed * 1_000)) preroll=\(prepared.wasPrerolled ? "ready" : "asset_only")")
            NotificationCenter.default.post(name: Self.preparationAvailable, object: self, userInfo: ["identity": identity, "frameReady": prepared.hasDisplayableFirstFrame])
            MediaPerformance.endInterval(prepareInterval,
                event: "video_player_prepared frame_ready=\(prepared.hasDisplayableFirstFrame) preroll=\(prepared.wasPrerolled ? "ready" : "asset_only") url=\(source.url.lastPathComponent)", upload: true)
            self.prune(keeping: self.desiredIdentities)
            self.drainPreparations()
        }
        prepareTasks[identity] = Preparation(id: preparationID, task: task, startedAt: startedAt)
        let timeout = preparationTimeoutOverride ?? StoryPreparationAdmissionPolicy.timeout(
            estimatedSeconds: preparationCosts.estimate(path: path))
        preparationTimeoutTasks[identity] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled, let self,
                  let preparation = self.prepareTasks[identity], preparation.id == preparationID,
                  identity != self.activePreparationIdentity, !self.acquiringIdentities.contains(identity) else { return }
            self.failedPreparationUntil[identity] = ProcessInfo.processInfo.systemUptime + 5
            self.cancelPreparation(preparation, for: identity, reason: "deadline")
            self.drainPreparations()
        }
    }

    func prepare(urls: [URL], activeURL: URL?) {
        prepare(
            sources: urls.map(StoryVideoPlaybackSource.urlBacked),
            activeIdentity: activeURL.map {
                StoryVideoPlaybackSource.urlBacked($0).identity
            }
        )
    }

    static func prioritizedSources(
        sources: [StoryVideoPlaybackSource],
        activeIdentity: String?,
        limit: Int
    ) -> [StoryVideoPlaybackSource] {
        guard limit > 0 else {
            return []
        }

        var seen = Set<String>()
        var prioritized: [StoryVideoPlaybackSource] = []

        for source in sources {
            guard source.identity != activeIdentity,
                  seen.insert(source.identity).inserted else {
                continue
            }
            prioritized.append(source)
        }

        return Array(prioritized.prefix(limit))
    }

    static func prioritizedURLs(urls: [URL], activeURL: URL?, limit: Int) -> [URL] {
        prioritizedSources(
            sources: urls.map(StoryVideoPlaybackSource.urlBacked),
            activeIdentity: activeURL.map {
                StoryVideoPlaybackSource.urlBacked($0).identity
            },
            limit: limit
        ).map(\.url)
    }

    func removeAll() {
        queuedSources.removeAll()
        promotedActiveSource = nil
        speculativeWorkSuspended = true
        preservedPreparationIdentity = nil
        allowingNearestDuringStartup = false
        failedPreparationUntil.removeAll()
        preparationCosts = StoryPreparationCostHistory()
        for timeout in preparationTimeoutTasks.values { timeout.cancel() }
        preparationTimeoutTasks.removeAll()
        for preparation in prepareTasks.values {
            preparation.task.cancel()
        }
        prepareTasks.removeAll()

        for prepared in preparedPlayers.values {
            prepared.player.cancelPendingPrerolls()
            prepared.player.pause()
            prepared.player.replaceCurrentItem(with: nil)
        }
        preparedPlayers.removeAll()
        for staged in stagedPlayers.values {
            staged.prepared.player.cancelPendingPrerolls()
            staged.prepared.player.pause()
            staged.prepared.player.replaceCurrentItem(with: nil)
        }
        stagedPlayers.removeAll()
        desiredIdentities.removeAll()
        acquiringIdentities.removeAll()
        preferredPreparationIdentity = nil
        activePreparationIdentity = nil
    }

    nonisolated static func canonicalURL(for url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        components.queryItems = components.queryItems?
            .filter {
                let name = $0.name.lowercased()
                return name != "token" && name != "v" && name != "clientbandwidthhint"
            }
            .sorted {
                if $0.name == $1.name {
                    return ($0.value ?? "") < ($1.value ?? "")
                }
                return $0.name < $1.name
            }

        return components.url ?? url
    }

    private static func buildPreparedPlayer(
        for source: StoryVideoPlaybackSource,
        onStaged: @escaping @MainActor (PreparedPlayer) -> Void
    ) async -> PreparedPlayer? {
        let preparationStartedAt = Date()
        let resolved = await resolvePlaybackURL(for: source)
        let playbackURL = MediaPlaybackQuality.startupPlaybackURL(
            for: resolved.playbackURL, durationSeconds: source.durationSeconds
        )
        let asset = AVURLAsset(url: playbackURL)

        let item = AVPlayerItem(asset: asset)
        configureStreamingHints(for: item, playbackURL: playbackURL)
        item.preferredForwardBufferDuration = NetworkQualityMonitor.shared.preparedForwardBufferDuration
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true

        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = true
        player.pause()
        player.isMuted = true
        if #available(iOS 26.0, *) { player.networkResourcePriority = .low }
        let staged = PreparedPlayer(
            player: player,
            playbackURL: playbackURL,
            cacheState: resolved.cacheState,
            handoffStage: .staged,
            playbackExpiresAt: resolved.playbackURL == source.adaptiveURL ? source.playbackExpiresAt : nil
        )
        onStaged(staged)

        guard !Task.isCancelled else {
            return staged
        }

        let isReadyToPreroll = await waitUntilReadyToPreroll(player: player, item: item)
        let selectedSize = isReadyToPreroll && !Task.isCancelled && ExactVideoQualityPolicy.target(in: playbackURL) != nil
            ? await ExactVideoQualityPolicy.selectedRenditionSize(asset: asset) : nil
        let wasPrerolled: Bool
        if isReadyToPreroll, !Task.isCancelled {
            let completed = await player.preroll(atRate: 1)
            player.pause()
            if let target = ExactVideoQualityPolicy.target(in: playbackURL) {
                let buffered = item.loadedTimeRanges.map(\.timeRangeValue).filter {
                    $0.start.seconds <= 0.05
                }.map { $0.start.seconds + $0.duration.seconds }.max() ?? 0
                wasPrerolled = completed && ExactVideoQualityPolicy.isReady(size: item.presentationSize,
                    target: target, sourceWidth: source.pixelWidth, sourceHeight: source.pixelHeight,
                    buffered: buffered, remaining: source.durationSeconds, selectedRenditionSize: selectedSize)
            } else { wasPrerolled = completed }
        } else {
            wasPrerolled = false
        }

        let frameReady = wasPrerolled && !Task.isCancelled
            ? await StoryFirstFramePreparation.prepare(surface: staged.displaySurface, player: player) : false
        return PreparedPlayer(
            player: player,
            playbackURL: playbackURL,
            cacheState: resolved.cacheState,
            wasPrerolled: wasPrerolled,
            handoffStage: frameReady ? .frameReady : (wasPrerolled ? .prerolled : .ready),
            displaySurface: staged.displaySurface,
            preparationMilliseconds: Int(max(0, Date().timeIntervalSince(preparationStartedAt) * 1_000)),
            selectedRenditionSize: selectedSize,
            playbackExpiresAt: staged.playbackExpiresAt
        )
    }

    static func canPreroll(
        playerStatus: AVPlayer.Status,
        itemStatus: AVPlayerItem.Status
    ) -> Bool {
        playerStatus == .readyToPlay && itemStatus == .readyToPlay
    }

    private static func waitUntilReadyToPreroll(
        player: AVPlayer,
        item: AVPlayerItem,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)

        while clock.now < deadline {
            guard !Task.isCancelled else {
                return false
            }

            if player.status == .failed || item.status == .failed {
                return false
            }

            if canPreroll(playerStatus: player.status, itemStatus: item.status) {
                return true
            }

            try? await Task.sleep(for: .milliseconds(25))
        }

        return canPreroll(playerStatus: player.status, itemStatus: item.status)
    }

    private static func resolvePlaybackURL(
        for source: StoryVideoPlaybackSource
    ) async -> (playbackURL: URL, cacheState: String) {
        // An offline package may contain only a low rendition. Online playback
        // needs the full ladder so it can recover to HD.
        if !NetworkQualityMonitor.shared.isConnected,
           let localHLSURL = await HLSOfflineCache.shared.cachedPlaybackURL(for: source) {
            return (localHLSURL, "hls_package")
        }

        let url = source.deliveryURL
        let canPersistVideo = MediaFileDiskCache.shared.supportsPersistence(url: url, kind: .video)

        if canPersistVideo,
           let cachedPlaybackURL = await MediaFileDiskCache.shared.cachedFileURL(for: url) {
            return (cachedPlaybackURL, "hit")
        }

        return (url, "miss")
    }

    private static func configureStreamingHints(for item: AVPlayerItem, playbackURL: URL) {
        MediaPlaybackQuality.applyStreamingHints(
            for: item,
            playbackURL: playbackURL,
            profile: .prepared
        )
    }

    private func checkOutPreparedPlayer(for identity: String) async -> PreparedPlayer? {
        guard let prepared = preparedPlayers.removeValue(forKey: identity) else {
            return nil
        }

        desiredIdentities.remove(identity)
        checkedOutPlayers[identity] = CheckedOutPlayer(prepared.player)
        prepared.player.pause()
        let currentSeconds = prepared.player.currentTime().seconds
        let neededSeek = currentSeconds.isFinite && abs(currentSeconds) > 0.001
        let didSeek: Bool
        if neededSeek {
            didSeek = await Self.seekToStart(prepared.player)
        } else {
            didSeek = true
        }

        guard didSeek, !Task.isCancelled,
              StoryPlaybackURLPolicy.canHandOff(expiresAt: prepared.playbackExpiresAt) else {
            prepared.player.pause()
            prepared.player.replaceCurrentItem(with: nil)
            prepared.displaySurface.attach(nil)
            checkedOutPlayers[identity] = nil
            MediaPerformance.mark("video_player_pool_seek_failed url=\(prepared.playbackURL.lastPathComponent)")
            return nil
        }

        MediaPerformance.mark(
            "video_player_pool_hit preroll=\(Self.retainsPreroll(wasPrerolled: prepared.wasPrerolled, neededSeek: neededSeek) ? "ready" : "asset_only") url=\(prepared.playbackURL.lastPathComponent)"
        )
        MediaPerformance.mark("video_prefetch phase=hit stage=completed preparation_ms=\(prepared.preparationMilliseconds)")
        return PreparedPlayer(
            player: prepared.player,
            playbackURL: prepared.playbackURL,
            cacheState: prepared.cacheState,
            wasPrerolled: Self.retainsPreroll(
                wasPrerolled: prepared.wasPrerolled,
                neededSeek: neededSeek
            ),
            handoffStage: Self.retainsPreroll(
                wasPrerolled: prepared.wasPrerolled,
                neededSeek: neededSeek
            ) ? (prepared.hasDisplayableFirstFrame ? .frameReady : .prerolled) : .ready,
            displaySurface: prepared.displaySurface,
            preparationMilliseconds: prepared.preparationMilliseconds,
            selectedRenditionSize: prepared.selectedRenditionSize,
            playbackExpiresAt: prepared.playbackExpiresAt
        )
    }

    private func checkOutStagedPlayer(for identity: String) async -> PreparedPlayer? {
        guard let staged = stagedPlayers.removeValue(forKey: identity),
              prepareTasks[identity]?.id == staged.preparationID else {
            return nil
        }

        prepareTasks[identity]?.task.cancel()
        prepareTasks[identity] = nil
        preparationTimeoutTasks.removeValue(forKey: identity)?.cancel()
        desiredIdentities.remove(identity)
        guard StoryPlaybackURLPolicy.canHandOff(expiresAt: staged.prepared.playbackExpiresAt) else {
            staged.prepared.player.cancelPendingPrerolls()
            staged.prepared.player.replaceCurrentItem(with: nil)
            staged.prepared.displaySurface.attach(nil)
            return nil
        }
        checkedOutPlayers[identity] = CheckedOutPlayer(staged.prepared.player)
        staged.prepared.player.cancelPendingPrerolls()
        staged.prepared.player.pause()
        MediaPerformance.mark(
            "video_player_pool_hit handoff=staged preroll=required url=\(staged.prepared.playbackURL.lastPathComponent)"
        )
        MediaPerformance.mark("video_prefetch phase=hit stage=staged")
        return staged.prepared
    }

    private func publishStagedPlayer(
        _ prepared: PreparedPlayer,
        for identity: String,
        preparationID: UUID,
        startedAt: Date,
        sourceURL: URL
    ) {
        guard prepareTasks[identity]?.id == preparationID,
              desiredIdentities.contains(identity) || acquiringIdentities.contains(identity) else {
            // A cancelled builder may publish after a newer owner has taken over.
            // Tear down only its own player, never a player already handed off.
            if checkedOutPlayers[identity]?.player !== prepared.player {
                prepared.player.cancelPendingPrerolls()
                prepared.player.pause()
                prepared.player.replaceCurrentItem(with: nil)
                prepared.displaySurface.attach(nil)
            }
            return
        }

        prioritize(prepared.player, identity: identity)
        stagedPlayers[identity] = StagedPlayer(
            preparationID: preparationID,
            prepared: prepared
        )
        MediaPerformance.measure(
            "video_player_staged url=\(sourceURL.lastPathComponent)",
            since: startedAt
        )
    }

    private func prioritize(_ player: AVPlayer, identity: String) {
        if #available(iOS 26.0, *) {
            player.networkResourcePriority = identity == activePreparationIdentity ? .high
                : (!speculativeWorkSuspended && !allowingNearestDuringStartup && identity == preferredPreparationIdentity ? .default : .low)
        }
    }

    static func retainsPreroll(wasPrerolled: Bool, neededSeek: Bool) -> Bool {
        wasPrerolled && !neededSeek
    }

    private static func seekToStart(_ player: AVPlayer) async -> Bool {
        await withCheckedContinuation { continuation in
            let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
            player.seek(
                to: .zero,
                toleranceBefore: .zero,
                toleranceAfter: tolerance
            ) { didFinish in
                continuation.resume(returning: didFinish)
            }
        }
    }

    private func finishPreparation(id: UUID, for identity: String) {
        guard prepareTasks[identity]?.id == id else {
            return
        }

        prepareTasks[identity] = nil
        preparationTimeoutTasks.removeValue(forKey: identity)?.cancel()
    }

    private func cancelPreparation(_ preparation: Preparation, for identity: String, reason: String = "cancelled") {
        guard prepareTasks[identity]?.id == preparation.id else {
            return
        }

        preparation.task.cancel()
        prepareTasks[identity] = nil
        preparationTimeoutTasks.removeValue(forKey: identity)?.cancel()
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - preparation.startedAt)
        MediaPerformance.mark("video_prefetch phase=abandon reason=\(reason) preparation_ms=\(Int(elapsed * 1_000))")
        stagedPlayers[identity]?.prepared.player.cancelPendingPrerolls()
        stagedPlayers[identity]?.prepared.player.pause()
        stagedPlayers[identity]?.prepared.player.replaceCurrentItem(with: nil)
        stagedPlayers[identity] = nil
    }

    private func logPoolWait(result: String, url: URL, startedAt: Date) {
        let waitMilliseconds = Int(max(0, Date().timeIntervalSince(startedAt) * 1_000))
        MediaPerformance.measure(
            "video_player_pool_wait result=\(result) wait_ms=\(waitMilliseconds) url=\(url.lastPathComponent)",
            since: startedAt
        )
    }

    private func prune(keeping desiredSet: Set<String>) {
        let retainedIdentities = desiredSet.union(acquiringIdentities)

        for identity in Array(prepareTasks.keys) where !retainedIdentities.contains(identity) {
            if let preparation = prepareTasks[identity] { cancelPreparation(preparation, for: identity, reason: "intent_changed") }
        }

        for identity in Array(stagedPlayers.keys) where !retainedIdentities.contains(identity) {
            stagedPlayers[identity]?.prepared.player.cancelPendingPrerolls()
            stagedPlayers[identity]?.prepared.player.pause()
            stagedPlayers[identity]?.prepared.player.replaceCurrentItem(with: nil)
            stagedPlayers[identity] = nil
        }

        for identity in Array(preparedPlayers.keys) where !retainedIdentities.contains(identity) {
            MediaPerformance.mark("video_prefetch phase=unused_ready preparation_ms=\(preparedPlayers[identity]?.preparationMilliseconds ?? 0)")
            preparedPlayers[identity]?.player.cancelPendingPrerolls()
            preparedPlayers[identity]?.player.pause()
            preparedPlayers[identity]?.player.replaceCurrentItem(with: nil)
            preparedPlayers[identity] = nil
        }

        // desiredSet is already bounded to the configured adjacent-player limit,
        // plus at most one transient active player awaiting handoff.
    }
}
