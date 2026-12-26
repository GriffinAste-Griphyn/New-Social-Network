import Combine
import SwiftUI

@MainActor
final class FeedStore: ObservableObject {
    @Published private var sourceFeed: MobileFeedResponse?
    private var deletions: StoryDeletionStore?
    private var deletionObservation: AnyCancellable?
    var feed: MobileFeedResponse? {
        get { sourceFeed.map { deletions?.filtering($0) ?? $0 } }
        set { sourceFeed = newValue }
    }

    func observeDeletions(_ store: StoryDeletionStore) {
        guard deletions !== store else { return }
        deletions = store
        deletionObservation = store.$revision.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    @Published var isLoading = false
    @Published private(set) var isLoadingNextPage = false
    @Published var error: String?
    @Published private(set) var refreshError: String?
    @Published private(set) var nextPageError: String?
    @Published private(set) var authenticationFailed = false
    private var storyStackPrefetchTask: Task<Void, Never>?
    private var lastNetworkLoadAt: Date?
    private var feedSessionIdentity: String?
    private weak var feedAPI: APIClient?
    private var uploadedStoryOverrides: [StoryUploadResponse] = []
    private let foregroundRefreshCooldown: TimeInterval = 45
    private var loadGeneration = 0
    private var activeRefreshTask: Task<Void, Never>?
    private var activeRefreshToken: UUID?

    private let readCachedFeed: @MainActor (APIClient) async -> MobileFeedResponse?

    init(readCachedFeed: @escaping @MainActor (APIClient) async -> MobileFeedResponse? = { api in
        await api.cachedMobileFeed(allowExpired: true)
    }) {
        self.readCachedFeed = readCachedFeed
    }

    func load(
        api: APIClient,
        mediaEngine: MediaEngine,
        showsLoading: Bool = true,
        useDiskCache: Bool = true
    ) async {
        observeDeletions(api.storyDeletions)
        let namespace = api.feedSessionIdentity
        if let previous = feedSessionIdentity, previous != namespace {
            sourceFeed = nil
            uploadedStoryOverrides.removeAll()
            lastNetworkLoadAt = nil
            storyStackPrefetchTask?.cancel()
        }
        feedSessionIdentity = namespace
        feedAPI = api
        loadGeneration &+= 1
        let generation = loadGeneration

        if showsLoading, feed == nil {
            isLoading = true
        }
        error = nil
        refreshError = nil
        authenticationFailed = false
        if useDiskCache, let snapshot = api.memoryCachedMobileFeed, snapshot.limit == 20 {
            if feed == nil {
                let candidate = feedApplyingUploadedStoryOverrides(to: snapshot.response)
                commitFeedImmediately(candidate, source: "memory")
                isLoading = false
                mediaEngine.preheat(feed: candidate, priority: .visible)
                restoreInitialStoryStacks(ids: storyStackPrefetchIds(from: candidate),
                    api: api, mediaEngine: mediaEngine, refresh: false)
            }
            if snapshot.isFresh() {
                if lastNetworkLoadAt != nil, lastNetworkLoadAt != snapshot.receivedAt {
                    let candidate = feedApplyingUploadedStoryOverrides(to: snapshot.response)
                    presentRefreshedFeed(candidate, source: "memory", generation: generation, mediaEngine: mediaEngine)
                }
                lastNetworkLoadAt = snapshot.receivedAt
                reconcileCompactUploadOverrides(in: snapshot.response, generation: generation, api: api, mediaEngine: mediaEngine)
                return
            }
        }
        // Disk IO and the network race independently. A late disk result must
        // never replace fresh data or cross an account/session transition.
        let restoreTask = Task { @MainActor [weak self] in
            guard let self, useDiskCache, feed == nil else { return }
            let interval = MediaPerformance.beginInterval("feed_disk_restore source=disk")
            guard let cached = await readCachedFeed(api),
                  isCurrentLoad(generation), api.feedSessionIdentity == namespace,
                  feed == nil else {
                MediaPerformance.cancelInterval(interval, reason: "miss_or_superseded")
                return
            }
            let candidate = feedApplyingUploadedStoryOverrides(to: cached)
            commitFeedImmediately(candidate, source: "disk")
            isLoading = false
            MediaPerformance.endInterval(interval, event: "feed_disk_restore source=disk")
            mediaEngine.preheat(feed: candidate, priority: .visible)
            restoreInitialStoryStacks(ids: storyStackPrefetchIds(from: candidate),
                api: api, mediaEngine: mediaEngine, refresh: false)
        }
        defer { restoreTask.cancel() }
        let networkInterval = MediaPerformance.beginInterval("feed_load source=network")
        do {
            let response = try await api.mobileFeed(forceRefresh: !useDiskCache)
            guard isCurrentLoad(generation), api.feedSessionIdentity == namespace else {
                return
            }
            restoreTask.cancel()
            lastNetworkLoadAt = api.memoryCachedMobileFeed?.receivedAt ?? Date()
            let candidate = feedApplyingUploadedStoryOverrides(to: response)
            let responseStoryIds = storyStackPrefetchIds(from: candidate)
            mediaEngine.prepareInitialStoryStacks(
                ids: responseStoryIds,
                embeddedStacks: candidate.initialStoryStacks
            )

            // New metadata must not wait for unrelated thumbnails. Image views
            // keep unchanged media and enforce their own image/overlay generation.
            presentRefreshedFeed(candidate, source: "network", generation: generation, mediaEngine: mediaEngine)
            MediaPerformance.endInterval(networkInterval, event: "feed_load source=network")
            restoreInitialStoryStacks(
                ids: storyStackPrefetchIds(from: candidate),
                api: api,
                mediaEngine: mediaEngine,
                refresh: true
            )
            scheduleStoryStackPrefetch(
                ids: storyStackPrefetchIds(from: candidate),
                api: api,
                mediaEngine: mediaEngine,
                refresh: true
            )
            reconcileCompactUploadOverrides(in: response, generation: generation, api: api, mediaEngine: mediaEngine)
        } catch {
            guard isCurrentLoad(generation) else {
                return
            }
            MediaPerformance.cancelInterval(networkInterval, reason: "failed")
            if error.isCancellation {
                isLoading = false
                return
            }
            if let statusCode = (error as? APIClientError)?.statusCode {
                authenticationFailed = statusCode == 401 || statusCode == 403
            }
            await restoreTask.value
            guard isCurrentLoad(generation), api.feedSessionIdentity == namespace else { return }
            if feed == nil {
                self.error = error.localizedDescription
            } else {
                MediaPerformance.mark("feed_refresh_failed")
                refreshError = error.localizedDescription
            }
        }
        if showsLoading, isCurrentLoad(generation) {
            isLoading = false
        }
    }

    func refreshIfStale(api: APIClient, mediaEngine: MediaEngine) async {
        if let snapshot = api.memoryCachedMobileFeed, snapshot.isFresh(),
           lastNetworkLoadAt != snapshot.receivedAt {
            await load(api: api, mediaEngine: mediaEngine, showsLoading: false)
            return
        }
        guard shouldRefreshAfterForeground else {
            if let feed {
                restoreInitialStoryStacks(
                    ids: storyStackPrefetchIds(from: feed),
                    api: api,
                    mediaEngine: mediaEngine,
                    refresh: false
                )
            }
            return
        }

        await refresh(api: api, mediaEngine: mediaEngine)
    }

    func refresh(api: APIClient, mediaEngine: MediaEngine) async {
        if let activeRefreshTask {
            await activeRefreshTask.value
            return
        }

        let token = UUID()
        activeRefreshToken = token
        let task = Task { @MainActor [weak self, api, mediaEngine] in
            guard let self else {
                return
            }
            await self.load(
                api: api,
                mediaEngine: mediaEngine,
                showsLoading: false,
                useDiskCache: false
            )
        }
        activeRefreshTask = task
        await task.value

        if activeRefreshToken == token {
            activeRefreshTask = nil
            activeRefreshToken = nil
        }
    }

    func loadNextPage(api: APIClient, mediaEngine: MediaEngine) async {
        guard !isLoadingNextPage,
              let current = sourceFeed,
              let cursor = current.nextCursor,
              !cursor.isEmpty else {
            return
        }

        let generation = loadGeneration
        let namespace = api.feedSessionIdentity
        isLoadingNextPage = true
        nextPageError = nil
        defer { isLoadingNextPage = false }

        do {
            let page = try await api.mobileFeedPage(cursor: cursor)
            guard isCurrentLoad(generation), api.feedSessionIdentity == namespace,
                  let current = sourceFeed, current.nextCursor == cursor else { return }
            let existingStories = current.followingTimelineStories ?? current.followingStories
            let existingHandles = Set(existingStories.map(\.handle))
            let appendedStories = page.followingTimelineStories.filter { !existingHandles.contains($0.handle) }
            let mergedStories = existingStories + appendedStories

            feed = MobileFeedResponse(
                ok: current.ok,
                session: current.session,
                followingProfiles: current.followingProfiles,
                followingStories: current.followingStories,
                followingTimelineStories: mergedStories,
                nextCursor: page.nextCursor,
                discoverTiles: current.discoverTiles,
                initialStoryStacks: current.initialStoryStacks,
                suggestedAccounts: current.suggestedAccounts,
                myStory: current.myStory,
                initialPlaybackDescriptors: current.initialPlaybackDescriptors
            )
            appendedStories.forEach { story in
                mediaEngine.prefetchStoryStacks(
                    ids: [story.id],
                    api: api,
                    priority: .background,
                    limit: 1
                )
            }
        } catch {
            MediaPerformance.mark("feed_refresh_failed source=next_page")
            nextPageError = error.localizedDescription
        }
    }

    func warmStoryOpen(storyId: String, in feed: MobileFeedResponse, api: APIClient, mediaEngine: MediaEngine) {
        let ids = storyStackPrefetchIds(from: feed)
        let adjacentIds = adjacentStoryIds(to: storyId, in: ids)
        mediaEngine.warmStoryOpen(storyId: storyId, adjacentIds: adjacentIds, api: api)
    }

    func registerUploadedStory(_ response: StoryUploadResponse) {
        saveUploadedStoryOverride(response)
        guard let current = sourceFeed else {
            return
        }

        feed = feedWithUploadedStory(response, in: current)
    }

    private func saveUploadedStoryOverride(_ response: StoryUploadResponse) {
        uploadedStoryOverrides.removeAll { $0.storyId == response.storyId }
        uploadedStoryOverrides.append(response)
    }

    private func feedApplyingUploadedStoryOverrides(to current: MobileFeedResponse) -> MobileFeedResponse {
        guard !uploadedStoryOverrides.isEmpty else {
            return current
        }

        let resolvedStoryIds = Set(
            current.myStory.items.compactMap { story in
                story.isProcessingVideo ? nil : story.id
            }
        )
        uploadedStoryOverrides.removeAll { response in
            resolvedStoryIds.contains(response.storyId)
        }

        return uploadedStoryOverrides.reduce(current) { partialFeed, response in
            feedWithUploadedStory(response, in: partialFeed)
        }
    }

    private func reconcileCompactUploadOverrides(
        in response: MobileFeedResponse, generation: Int, api: APIClient, mediaEngine: MediaEngine
    ) {
        guard response.myStory.hasMoreItems == true, !uploadedStoryOverrides.isEmpty else { return }
        // The compact preview cannot confirm older uploaded IDs. Reuse normal
        // own-stack prefetch after presentation instead of treating absence as
        // deletion, or retaining an older override as the latest story forever.
        let namespace = api.feedSessionIdentity
        api.prefetchStoryStacks(ids: ["my-story"], refresh: true, limit: 1, required: true) { [weak self, weak api] stack in
            guard let self, let api, isCurrentLoad(generation), api.feedSessionIdentity == namespace else { return }
            let ready = Set(stack.story.items.filter { !$0.isProcessingVideo }.map(\.id))
            let previousCount = uploadedStoryOverrides.count
            uploadedStoryOverrides.removeAll { ready.contains($0.storyId) }
            guard uploadedStoryOverrides.count != previousCount else { return }
            presentRefreshedFeed(feedApplyingUploadedStoryOverrides(to: response), source: "upload_reconciled",
                generation: generation, mediaEngine: mediaEngine)
        }
    }

    private func commitFeedImmediately(_ candidate: MobileFeedResponse, source: String) {
        let isInitialCommit = feed == nil
        withTransaction(Transaction(animation: nil)) { feed = candidate }
        MediaPerformance.mark("feed_media_commit source=\(source) initial=\(isInitialCommit)")
    }

    private func presentRefreshedFeed(
        _ candidate: MobileFeedResponse,
        source: String,
        generation: Int,
        mediaEngine: MediaEngine
    ) {
        guard isCurrentLoad(generation) else { return }
        // Callers resolve server data and upload overrides once. Reapplying to
        // a locally augmented candidate would mistake its override for server
        // confirmation before the compact own-stack reconciliation completes.
        commitFeedImmediately(candidate, source: source)
        mediaEngine.preheat(feed: deletions?.filtering(candidate) ?? candidate, priority: .visible)
    }

    private func isCurrentLoad(_ generation: Int) -> Bool {
        !Task.isCancelled && loadGeneration == generation
            && (feedSessionIdentity == nil || feedAPI?.feedSessionIdentity == feedSessionIdentity)
    }

    private func feedWithUploadedStory(_ response: StoryUploadResponse, in current: MobileFeedResponse) -> MobileFeedResponse {
        let thumbnailUrl =
            response.asset.renditions?.playback.thumbnailUrl ??
            response.asset.thumbnailUrl ??
            (response.asset.assetKind == .image ? response.asset.renditions?.playback.mediaUrl ?? response.asset.mediaUrl : nil)
        if let thumbnailUrl {
            MediaImageCache.shared.preheat([thumbnailUrl], limit: 1)
        }

        let pendingStory = StoryCard(
            id: response.storyId,
            creator: current.myStory.owner.name,
            handle: current.myStory.owner.handle,
            assetKind: response.asset.assetKind,
            mediaUrl: response.asset.renditions?.playback.mediaUrl ?? response.asset.mediaUrl,
            thumbnailUrl: thumbnailUrl,
            placeholderUrl: response.asset.renditions?.playback.placeholderUrl ?? response.asset.placeholderUrl ?? thumbnailUrl,
            renditions: response.asset.renditions,
            title: response.asset.assetKind == .video && response.processingStatus != "ready"
                ? "Video processing"
                : "Story",
            processingStatus: response.processingStatus,
            textOverlays: response.textOverlays ?? [],
            durationSeconds: response.asset.assetKind == .video ? 10 : nil,
            lastUploadedAt: nil,
            progressPercent: nil,
            timelineSegmentCount: nil
        )
        let myStoryItems = (current.myStory.items.filter { $0.id != response.storyId } + [pendingStory])
        let myStory = MyStorySummary(
            owner: current.myStory.owner,
            hasActiveStory: true,
            liveCount: max(current.myStory.liveCount, myStoryItems.count),
            latestThumbnailUrl: thumbnailUrl,
            latestAssetKind: response.asset.assetKind,
            latestTextOverlays: response.textOverlays ?? [],
            expiresSoonLabel: current.myStory.expiresSoonLabel,
            items: myStoryItems,
            hasMoreItems: current.myStory.hasMoreItems,
            latestUploadedAt: current.myStory.latestUploadedAt
        )

        return MobileFeedResponse(
            ok: current.ok,
            session: current.session,
            followingProfiles: current.followingProfiles,
            followingStories: current.followingStories,
            followingTimelineStories: current.followingTimelineStories,
            nextCursor: current.nextCursor,
            discoverTiles: current.discoverTiles,
            initialStoryStacks: current.initialStoryStacks,
            suggestedAccounts: current.suggestedAccounts,
            myStory: myStory,
            initialPlaybackDescriptors: current.initialPlaybackDescriptors
        )
    }

    private var shouldRefreshAfterForeground: Bool {
        guard let lastNetworkLoadAt else {
            return true
        }

        return Date().timeIntervalSince(lastNetworkLoadAt) >= foregroundRefreshCooldown
    }

    private func storyStackPrefetchIds(from feed: MobileFeedResponse) -> [String] {
        var ids: [String] = []

        if feed.myStory.hasActiveStory {
            ids.append("my-story")
        }

        ids.append(contentsOf: feed.verticalFollowingStories.prefix(8).map(\.id))
        ids.append(contentsOf: feed.discoverTiles.prefix(8).map { $0.activeStoryId ?? $0.id })

        return ids
    }

    private func restoreInitialStoryStacks(ids: [String], api: APIClient, mediaEngine: MediaEngine, refresh: Bool) {
        let initialIds = Array(ids.prefix(4))
        guard !initialIds.isEmpty else {
            return
        }

        mediaEngine.restoreAndPrefetchStoryStacks(
            ids: initialIds,
            api: api,
            priority: .visible,
            refresh: refresh,
            limit: 4
        )
    }

    private func scheduleStoryStackPrefetch(ids: [String], api: APIClient, mediaEngine: MediaEngine, refresh: Bool) {
        storyStackPrefetchTask?.cancel()
        storyStackPrefetchTask = Task { @MainActor [weak self, api, mediaEngine] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else {
                return
            }

            mediaEngine.prefetchStoryStacks(
                ids: ids,
                api: api,
                priority: .background,
                refresh: refresh
            )
            self?.storyStackPrefetchTask = nil
        }
    }

    private func adjacentStoryIds(to storyId: String, in ids: [String]) -> [String] {
        guard let index = ids.firstIndex(of: storyId) else {
            return Array(ids.prefix(3).filter { $0 != storyId })
        }

        var seen = Set<Int>()
        return [index + 1, index + 2, index - 1]
            .filter { candidate in
                ids.indices.contains(candidate) && seen.insert(candidate).inserted
            }
            .map { ids[$0] }
    }

    func removeDeletedStory(_ storyId: String) {
        uploadedStoryOverrides.removeAll { $0.storyId == storyId }

        guard let current = sourceFeed else {
            return
        }

        let followingStories = current.followingStories.filter { $0.id != storyId }
        let followingTimelineStories = current.followingTimelineStories?.filter { $0.id != storyId }
        let discoverTiles = current.discoverTiles.filter { tile in
            tile.id != storyId && tile.activeStoryId != storyId
        }
        let initialStoryStacks = current.initialStoryStacks?.filter { key, response in
            key != storyId && !response.story.items.contains { $0.id == storyId }
        }
        let myStory = current.myStory.removingStories(ids: [storyId])

        feed = MobileFeedResponse(
            ok: current.ok,
            session: current.session,
            followingProfiles: current.followingProfiles,
            followingStories: followingStories,
            followingTimelineStories: followingTimelineStories,
            nextCursor: current.nextCursor,
            discoverTiles: discoverTiles,
            initialStoryStacks: initialStoryStacks,
            suggestedAccounts: current.suggestedAccounts,
            myStory: myStory,
            initialPlaybackDescriptors: current.initialPlaybackDescriptors?.filter { $0.stackId != storyId && $0.item.id != storyId }
        )
    }
}

struct HomeView: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var mediaEngine: MediaEngine
    @EnvironmentObject private var pendingStoryUploads: PendingStoryUploadStore
    @EnvironmentObject private var storyUploadNotice: StoryUploadNoticeStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isTabActive) private var isTabActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var refreshController = TabRefreshController()
    @ObservedObject private var resourceMonitor = UBEYEResourceMonitor.shared
    var uploadedStoryRegistrations: [StoryUploadResponse] = []
    var onCreateStory: () -> Void = {}
    var onSearchTap: () -> Void = {}
    var onDiscoverTap: () -> Void = {}
    var onPendingUploadRetried: (StoryUploadResponse) -> Void = { _ in }
    @StateObject private var store = FeedStore()
    @EnvironmentObject private var deletions: StoryDeletionStore
    @AppStorage("ubeye.home.hideFloatingAsk") private var askHidden = false
    @State private var showingAsk = false
    @State private var selectedStory: StoryRoute?
    @State private var selectedDiscoverCreator: DiscoverCreator?
    @State private var selectedFailedUpload: PendingStoryUpload?
    @State private var navigationPath = NavigationPath()
    @SceneStorage("ubeye.home-scroll-anchor") private var homeScrollAnchor: String?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    header
                        .id("home-feed-top")

                    if let refreshError = store.refreshError, store.feed != nil {
                        InlineNotice(message: "Couldn’t refresh. \(refreshError)", isError: true)
                    }

                    if store.isLoading && store.feed == nil {
                        HomeFeedLoadingSkeleton()
                    } else if let error = store.error, store.feed == nil {
                        EmptyStateView(title: "Could not load stories", message: error, systemImage: "wifi.exclamationmark")
                    }

                    if let feed = store.feed {
                        let displayFeed = pendingStoryUploads.feedByMergingPendingUploads(into: feed)

                        followingStoriesSection(displayFeed)
                            .id("home-following")

                        discoverSection(displayFeed)
                            .id("home-discover")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 104)
                .scrollTargetLayout()
            }
            .storyViewportPreheating(enabled: isTabActive && scenePhase == .active && selectedStory == nil,
                candidates: viewportCandidates) { owner, candidates, direction, velocity in
                mediaEngine.updatePredictiveStoryIntent(owner: owner, ids: candidates.map(\.storyId),
                    imageURLs: candidates.compactMap(\.imageURL), api: api,
                    direction: direction >= 0 ? .forward : .backward, velocityItemsPerSecond: velocity)
            } onDeactivate: { owner in
                mediaEngine.releasePredictiveStoryIntent(owner: owner)
            }
            .scrollPosition(id: $homeScrollAnchor, anchor: .top)
            .refreshable {
                await store.refresh(api: api, mediaEngine: mediaEngine)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .ubeyeScreen()
            .overlay(alignment: .bottom) {
                if showsFloatingAsk {
                    floatingAsk.transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .sheet(isPresented: $showingAsk) { AskPicker() }
            .onChange(of: pendingUploadFailureKey, initial: true) { _, failureKey in
                guard failureKey != nil,
                      let upload = pendingStoryUploads.latestVisibleUpload,
                      upload.isFailed else {
                    return
                }

                storyUploadNotice.showFailed(message: upload.displayErrorMessage)
            }
            .activeTabRefresh(refreshController) { force in
                if store.feed == nil { await store.load(api: api, mediaEngine: mediaEngine) }
                else if force { await store.load(api: api, mediaEngine: mediaEngine, showsLoading: false, useDiskCache: false) }
                else { await store.refreshIfStale(api: api, mediaEngine: mediaEngine) }
            }
            .onChange(of: store.authenticationFailed) { _, authenticationFailed in
                guard authenticationFailed else {
                    return
                }

                auth.handleAuthenticationFailure(api: api)
            }
            .task(id: uploadedStoryRegistrationKey) {
                applyUploadedStoryRegistrations()
            }
            .onReceive(NotificationCenter.default.publisher(for: .followingQueueDidChange)) { _ in
                api.invalidateStoryStacks()
                refreshController.request()
            }
            .onReceive(NotificationCenter.default.publisher(for: .storyAvailabilityDidChange)) { _ in
                refreshController.request()
            }
            .onReceive(NotificationCenter.default.publisher(for: .storyUploadDidRegister)) { notification in
                guard let response = notification.object as? StoryUploadResponse else {
                    return
                }

                store.registerUploadedStory(response)
                if response.processingStatus == "ready" {
                    refreshController.request()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .storyUploadDidComplete)) { _ in
                // Readiness can arrive before the feed catches up. Keep the
                // upload override until a feed response contains that story.
                api.invalidateStoryStacks(ids: ["my-story"])
                refreshController.request()
            }
            .onReceive(NotificationCenter.default.publisher(for: .storyDidDelete)) { notification in
                let storyId = notification.object as? String
                if let storyId {
                    store.removeDeletedStory(storyId)
                }

                api.invalidateMobileFeedCache()
                api.invalidateStoryStacks(ids: ["my-story"] + [storyId].compactMap { $0 })
                refreshController.request()
            }
            .onReceive(NotificationCenter.default.publisher(for: .appTabReselected)) { notification in
                guard notification.object as? String == AppTab.home.rawValue else {
                    return
                }

                navigationPath = NavigationPath()
                homeScrollAnchor = "home-feed-top"
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                    scrollProxy.scrollTo("home-feed-top", anchor: .top)
                }
                refreshController.request()
            }
            .fullScreenCover(item: $selectedStory) { route in
                StoryStackViewer(route: route)
            }
            .fullScreenCover(item: $selectedDiscoverCreator) { creator in
                DiscoverCreatorProfileView(
                    creator: creator,
                    isFollowing: false,
                    onFollow: {
                        await followDiscoverCreator(creator)
                    }
                )
            }
            .alert(item: $selectedFailedUpload) { upload in
                Alert(
                    title: Text("Story upload failed"),
                    message: Text(upload.displayErrorMessage),
                    primaryButton: .default(Text("Retry")) {
                        retryPendingUpload(upload)
                    },
                    secondaryButton: .destructive(Text("Remove")) {
                        pendingStoryUploads.remove(id: upload.id)
                        if pendingStoryUploads.latestVisibleUpload == nil {
                            storyUploadNotice.state = nil
                        }
                    }
                )
            }
            }
        }
    }

    private var uploadedStoryRegistrationKey: String {
        uploadedStoryRegistrations.map(\.storyId).joined(separator: ",")
    }

    private var preservesUploadThumbnail: Bool {
        switch storyUploadNotice.state {
        case .posting, .processing, .delayed, .posted: true
        default: false
        }
    }

    private var pendingUploadFailureKey: String? {
        guard let upload = pendingStoryUploads.latestVisibleUpload,
              upload.isFailed else {
            return nil
        }

        return "\(upload.id)|\(upload.retryCount)|\(upload.errorMessage ?? "")"
    }

    private func applyUploadedStoryRegistrations() {
        for response in uploadedStoryRegistrations {
            store.registerUploadedStory(response)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            UBEYEWordmark(compact: true)
                .accessibilityHidden(true)
            Text("UBEYE")
                .font(UBEYETypography.title)
                .tracking(1.2)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if askHidden {
                Button {
                    setAskHidden(false)
                } label: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 21))
                        .foregroundStyle(Color.ubeyeRed)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show floating Ask bar")
            }
            CircleIconButton(systemImage: "magnifyingglass", action: onSearchTap)
                .accessibilityLabel("Search users")
            TopAvatarSpacer()
        }
    }

    private func setAskHidden(_ hidden: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            askHidden = hidden
        }
    }

    // Upload actions and time-sensitive Undo share the same space above the tab bar.
    private var showsFloatingAsk: Bool {
        !askHidden && storyUploadNotice.state == nil &&
        pendingStoryUploads.latestVisibleUpload == nil && pendingStoryUploads.latestBatchSummary == nil &&
        deletions.undoableEntry == nil && deletions.failedEntry == nil
    }

    private var floatingAsk: some View {
        HStack(spacing: 0) {
            Button { showingAsk = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.title2)
                        .foregroundStyle(Color.ubeyeRed)
                    ViewThatFits(in: .horizontal) {
                        Text("Ask \(Text("@someone").foregroundStyle(Color.ubeyeRed)) \(Text("anything…").foregroundStyle(Color.ubeyeMuted))")
                            .fixedSize()
                        Text("Ask \(Text("@someone").foregroundStyle(Color.ubeyeRed))")
                            .fixedSize()
                        Text("Ask")
                    }
                    .font(UBEYETypography.body)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Ask someone anything")
            .accessibilityHint("Choose a handle or manage your own.")

            Button { setAskHidden(true) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.ubeyeMuted)
                    .frame(width: 28, height: 28)
                    .background(Color.ubeyeSubtle, in: Circle())
                    .frame(width: 48, height: 52)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Hide floating Ask bar")
            .accessibilityHint("Use the sparkles button at the top of Home to bring it back.")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.ubeyeInk)
        .background(Color.ubeyePanel, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.ubeyeBorder, lineWidth: 0.5).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.13), radius: 12, y: 4)
        .padding(.horizontal, UBEYEMetrics.screenInset)
        .padding(.bottom, UBEYEMetrics.bottomBarHeight + 12)
    }

    private func followingStoriesSection(_ feed: MobileFeedResponse) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink {
                FollowingManagementView()
            } label: {
                SectionHeader(title: "Following", actionTitle: nil, showsChevron: true)
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    MyStoryHomeCard(
                        myStory: feed.myStory,
                        pendingUpload: pendingStoryUploads.latestVisibleUpload,
                        preservesUploadThumbnail: preservesUploadThumbnail,
                        onPress: {
                            guard feed.myStory.hasActiveStory else {
                                return
                            }
                            store.warmStoryOpen(
                                storyId: "my-story",
                                in: feed,
                                api: api,
                                mediaEngine: mediaEngine
                            )
                        }
                    ) {
                        if let pendingUpload = pendingStoryUploads.latestVisibleUpload, pendingUpload.isFailed {
                            selectedFailedUpload = pendingUpload
                        } else if feed.myStory.hasActiveStory {
                            store.warmStoryOpen(
                                storyId: "my-story",
                                in: feed,
                                api: api,
                                mediaEngine: mediaEngine
                            )
                            selectedStory = StoryRoute(id: "my-story", source: .ownStory)
                        } else if pendingStoryUploads.latestVisibleUpload == nil {
                            onCreateStory()
                        }
                    }
                    .storyViewportCandidate("home-own")

                    ForEach(feed.followingStories) { story in
                        StoryThumb(
                            story: story,
                            onPress: {
                                store.warmStoryOpen(
                                    storyId: story.id,
                                    in: feed,
                                    api: api,
                                    mediaEngine: mediaEngine
                                )
                            }
                        ) {
                            store.warmStoryOpen(
                                storyId: story.id,
                                in: feed,
                                api: api,
                                mediaEngine: mediaEngine
                            )
                            selectedStory = StoryRoute(id: story.id, source: .homeFollowing)
                        }
                        .storyViewportCandidate("home-following:" + story.id)
                    }
                }
                .padding(.trailing, UBEYEMetrics.screenInset)
            }
            .frame(height: HomeStoryCardMetrics.height)

            if feed.followingStories.isEmpty && feed.followingProfiles.isEmpty {
                Text("Follow people you want in your story feed.")
                    .font(.subheadline)
                    .foregroundStyle(Color.ubeyeMuted)
            }
        }
    }

    private func retryPendingUpload(_ upload: PendingStoryUpload) {
        UBEYEFeedback.impact(.medium)
        storyUploadNotice.showPosting()
        Task {
            do {
                let response = try await pendingStoryUploads.retry(id: upload.id, api: api)
                UBEYEFeedback.success()
                onPendingUploadRetried(response)
            } catch {
                UBEYEFeedback.error()
                MediaPerformance.mark("pending_story_upload_retry_failed id=\(upload.id)")
                storyUploadNotice.showFailed(
                    message: pendingStoryUploads.upload(id: upload.id)?.displayErrorMessage
                        ?? error.localizedDescription
                )
            }
        }
    }

    @ViewBuilder
    private func discoverSection(_ feed: MobileFeedResponse) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onDiscoverTap) {
                SectionHeader(title: "Discover", actionTitle: nil, showsChevron: true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .accessibilityLabel("Open Discover")
            .zIndex(1)

            if !feed.discoverTiles.isEmpty {
                DiscoverGrid(
                    tiles: feed.discoverTiles,
                    onPress: prewarmDiscoverTile,
                    onTap: openDiscoverTile
                )
                .zIndex(0)
            }
        }
    }

    private var viewportCandidates: [StoryViewportCandidate] {
        guard let feed = store.feed else { return [] }
        return feed.followingStories.map {
            StoryViewportCandidate(key: "home-following:" + $0.id, storyId: $0.id, group: "following",
                imageURL: $0.playbackPlaceholderUrl ?? $0.playbackThumbnailUrl)
        } + feed.discoverTiles.map {
            StoryViewportCandidate(key: "discover:" + $0.id, storyId: $0.activeStoryId ?? $0.id,
                group: "discover", imageURL: $0.cardThumbnailUrl)
        }
    }

    private func openDiscoverTile(_ tile: DiscoverTile) {
        let storyId = tile.activeStoryId ?? tile.id
        if let feed = store.feed {
            store.warmStoryOpen(
                storyId: storyId,
                in: feed,
                api: api,
                mediaEngine: mediaEngine
            )
        }
        selectedStory = StoryRoute(id: storyId, source: .discover)
    }

    private func prewarmDiscoverTile(_ tile: DiscoverTile) {
        let storyId = tile.activeStoryId ?? tile.id
        guard let feed = store.feed else {
            return
        }
        store.warmStoryOpen(
            storyId: storyId,
            in: feed,
            api: api,
            mediaEngine: mediaEngine
        )
    }

    private func followDiscoverCreator(_ creator: DiscoverCreator) async -> Bool {
        struct Body: Encodable {
            let creatorId: String
        }

        do {
            let _: BasicOkResponse = try await api.post(
                "/api/mobile/follows",
                body: Body(creatorId: creator.id)
            )
            NotificationCenter.default.post(name: .followingQueueDidChange, object: nil)
            await store.load(api: api, mediaEngine: mediaEngine)
            return true
        } catch {
            store.error = error.localizedDescription
            return false
        }
    }

}

private struct HomeFeedLoadingSkeleton: View {
    private let discoverColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Following", actionTitle: nil, showsChevron: true)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(0..<4, id: \.self) { _ in
                            HomeStoryCardLoadingSkeleton()
                        }
                    }
                    .padding(.trailing, UBEYEMetrics.screenInset)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Discover", actionTitle: nil, showsChevron: true)

                LazyVGrid(columns: discoverColumns, spacing: 10) {
                    ForEach(0..<4, id: \.self) { _ in
                        HomeDiscoverCardLoadingSkeleton()
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading stories")
    }
}

enum HomeStoryCardMetrics {
    static let height: CGFloat = 192
    static let width = height * StoryMediaContract.aspectRatio
}

private struct HomeStoryCardLoadingSkeleton: View {
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            UBEYESkeletonBlock()

            VStack(alignment: .leading, spacing: 8) {
                UBEYESkeletonLine(width: 72, height: 10)
                UBEYESkeletonLine(width: 48, height: 10)
            }
            .padding(12)
        }
        .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
        .ubeyeMediaCardChrome()
    }
}

private struct HomeDiscoverCardLoadingSkeleton: View {
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            UBEYESkeletonBlock()

            VStack(alignment: .leading, spacing: 8) {
                UBEYESkeletonLine(width: 86, height: 10)
                UBEYESkeletonLine(width: 56, height: 10)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 252)
        .ubeyeMediaCardChrome()
    }
}

struct SectionHeader: View {
    let title: String
    let actionTitle: String?
    var showsChevron = false

    var body: some View {
        HStack {
            Text(title)
                .font(UBEYETypography.body)
                .foregroundStyle(Color.ubeyeInk)
                .accessibilityAddTraits(.isHeader)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(Color.ubeyeMuted)
            }
            Spacer()
            if let actionTitle {
                Text(actionTitle)
                    .font(UBEYETypography.smallButton)
                    .foregroundStyle(Color.ubeyeRed)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.top, 4)
    }
}

// Keep the image and its overlays together while the local upload URL changes
// to a server thumbnail that may still be processing.
@MainActor
final class MyStoryThumbnailLoader: ObservableObject {
    struct Request: Hashable {
        let ownerID: String
        let url: URL?
        let overlays: [StoryTextOverlay]?
        let hasContent: Bool
        let processingStatus: String?
    }

    struct Presentation {
        let request: Request
        let image: UIImage
    }

    @Published private(set) var displayed: Presentation?
    private var requested: Request?
    private var loader = StableImageLoader()
    private let imageRequest = MediaImageRequest()
    private var generation = 0

    func updatePurpose(_ purpose: MediaImageRequestPurpose) {
        imageRequest.updatePurpose(purpose)
    }

    func presentation(for request: Request) -> Presentation? {
        guard request.hasContent, displayed?.request.ownerID == request.ownerID else { return nil }
        return displayed
    }

    func load(
        _ request: Request,
        retryDelays: [Duration] = [.milliseconds(450), .seconds(1), .seconds(2)],
        imageLoader: (@MainActor (URL) async -> UIImage?)? = nil
    ) async {
        generation &+= 1
        let currentGeneration = generation
        if requested?.ownerID != request.ownerID || !request.hasContent {
            displayed = nil
            loader = StableImageLoader()
        }
        requested = request
        // An empty feed can arrive between removing the pending upload and
        // registering its server story. Preserve the preview across that gap.
        guard request.hasContent, let url = request.url else { return }
        let currentLoader = loader
        let loadImage = imageLoader ?? { [imageRequest] url in
            await MediaImageCache.shared.loadImage(for: url, request: imageRequest)
        }
        await currentLoader.load(url: url, retryDelays: retryDelays, imageLoader: loadImage)
        guard !Task.isCancelled, generation == currentGeneration,
              let image = currentLoader.image(for: url) else { return }
        displayed = Presentation(request: request, image: image)
    }
}

struct MyStoryHomeCard: View {
    @EnvironmentObject private var mediaEngine: MediaEngine
    @Environment(\.storyViewportImagePurposes) private var imagePurposes

    private var imagePurpose: MediaImageRequestPurpose {
        imagePurposes.map { $0["home-own"] ?? .deferred } ?? .visible
    }
    let myStory: MyStorySummary
    var pendingUpload: PendingStoryUpload?
    var preservesUploadThumbnail = false
    var onPress: () -> Void = {}
    let action: () -> Void
    @StateObject private var thumbnailLoader = MyStoryThumbnailLoader()

    private var thumbnailRequest: MyStoryThumbnailLoader.Request {
        .init(ownerID: myStory.owner.id, url: myStory.cardThumbnailUrl,
              overlays: myStory.cardTextOverlays,
              hasContent: myStory.hasActiveStory || pendingUpload != nil || preservesUploadThumbnail,
              processingStatus: myStory.items.last?.processingStatus)
    }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                Group {
                    if let thumbnail = thumbnailLoader.presentation(for: thumbnailRequest) {
                        ZStack(alignment: .bottomLeading) {
                            StoryCardThumbnailImage(image: Image(uiImage: thumbnail.image))
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.72)],
                                startPoint: .center,
                                endPoint: .bottom
                            )
                            if let overlays = thumbnail.request.overlays, !overlays.isEmpty {
                                StoryThumbnailOverlayView(overlays: overlays, fontSize: 6, horizontalPadding: 3.5, verticalPadding: 2)
                                    .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
                            }
                        }
                    } else if thumbnailRequest.hasContent {
                        StoryCardPlaceholder()
                    } else {
                        ZStack {
                            Color.ubeyeBorder.opacity(0.25)
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(Color.ubeyeRed)
                                .offset(y: -12)
                        }
                    }
                }
                .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                if isAwaitingReady {
                    Color.black.opacity(0.08)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .allowsHitTesting(false)
                }

                if pendingUpload?.isFailed == true {
                    failedUploadBadge
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(9)
                }

                HStack(spacing: 7) {
                    if thumbnailRequest.hasContent {
                        Circle()
                            .fill(Color.ubeyeRed)
                            .frame(width: 8, height: 8)
                    }
                    Text(thumbnailRequest.hasContent ? "My Story" : "Add story")
                        .font(UBEYETypography.button)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .minimumScaleFactor(0.65)
                }
                .foregroundStyle(thumbnailRequest.hasContent ? Color.white : Color.ubeyeInk)
                .padding(8)
            }
            .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
            .ubeyeMediaCardChrome()
        }
        .buttonStyle(.plain)
        .task(id: thumbnailRequest) {
            thumbnailLoader.updatePurpose(imagePurpose)
            await thumbnailLoader.load(thumbnailRequest)
        }
        .onChange(of: imagePurpose) { _, purpose in thumbnailLoader.updatePurpose(purpose) }
        .storyPressPrewarm(onPress, onCancel: { mediaEngine.cancelTouchedStoryPreparation() })
        .accessibilityLabel(cardAccessibilityLabel)
        .accessibilityHint(
            myStory.hasActiveStory
                ? "Opens your story playback."
                : "Create a new story."
        )
    }

    private var isAwaitingReady: Bool {
        pendingUpload?.isFailed == false || myStory.items.last?.isProcessingVideo == true
    }

    private var cardAccessibilityLabel: String {
        if let pendingUpload {
            if pendingUpload.isFailed {
                return "My Story, upload failed"
            }
            return "My Story, upload in progress"
        }
        if myStory.items.last?.isProcessingVideo == true {
            return "My Story, video processing"
        }
        return myStory.hasActiveStory ? "Play My Story" : "Add story"
    }

    private var failedUploadBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13, weight: .medium))
            Text("Upload failed")
                .font(UBEYETypography.caption)
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .frame(minHeight: 28)
        .background(.black.opacity(0.54), in: Capsule())
        .overlay(
            Capsule()
                .stroke(.white.opacity(0.16), lineWidth: 1)
        )
    }

}

struct StoryCardPlaceholder: View {
    var body: some View {
        UBEYESkeletonBlock()
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.74)], startPoint: .center, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }
}

struct StoryThumb: View {
    @EnvironmentObject private var mediaEngine: MediaEngine
    @Environment(\.storyViewportImagePurposes) private var imagePurposes
    let story: StoryCard
    var onPress: () -> Void = {}
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                CachedAsyncImage(url: story.cardThumbnailUrl,
                    requestPurpose: imagePurposes.map { $0["home-following:" + story.id] ?? .deferred } ?? .visible) { image in
                    ZStack(alignment: .bottomLeading) {
                        StoryCardThumbnailImage(image: image)
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.78)],
                            startPoint: .center,
                            endPoint: .bottom
                        )
                        if let overlays = story.textOverlays, !overlays.isEmpty {
                            StoryThumbnailOverlayView(overlays: overlays, fontSize: 6, horizontalPadding: 3.5, verticalPadding: 2)
                                .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
                        }
                    }
                } placeholder: {
                    StoryCardPlaceholder()
                }
                .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text(story.handle.isEmpty ? story.creator : story.handle)
                    .font(UBEYETypography.button)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .padding(8)
                    .frame(
                        width: HomeStoryCardMetrics.width,
                        height: HomeStoryCardMetrics.height,
                        alignment: .bottomLeading
                    )
            }
            .frame(width: HomeStoryCardMetrics.width, height: HomeStoryCardMetrics.height)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .ubeyeMediaCardChrome()
        }
        .buttonStyle(.plain)
        .storyPressPrewarm(onPress, onCancel: { mediaEngine.cancelTouchedStoryPreparation() })
        .accessibilityLabel("\(story.creator)'s story")
    }
}

struct StoryCardThumbnailImage: View {
    let image: Image

    var body: some View {
        Color.black
            .overlay {
                image
                    .resizable()
                    .scaledToFit()
            }
            .clipped()
    }
}

struct DiscoverGrid: View {
    @EnvironmentObject private var mediaEngine: MediaEngine
    @Environment(\.storyViewportImagePurposes) private var imagePurposes
    let tiles: [DiscoverTile]
    var onAppear: (DiscoverTile) -> Void = { _ in }
    var onPress: (DiscoverTile) -> Void = { _ in }
    let onTap: (DiscoverTile) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(tiles) { tile in
                Button {
                    onTap(tile)
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        CachedAsyncImage(url: tile.cardThumbnailUrl,
                            requestPurpose: imagePurposes.map { $0["discover:" + tile.id] ?? .deferred } ?? .visible) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            DiscoverCardSkeleton()
                        }
                        .frame(height: 252)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        LinearGradient(
                            colors: [.clear, .black.opacity(0.76)],
                            startPoint: .center,
                            endPoint: .bottom
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 0) {
                            Text(tile.title)
                                .font(UBEYETypography.rowTitle)
                                .lineLimit(3)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                    .foregroundStyle(.white)
                    .ubeyeMediaCardChrome()
                }
                .buttonStyle(.plain)
                .storyPressPrewarm({ onPress(tile) }, onCancel: { mediaEngine.cancelTouchedStoryPreparation() })
                .id(tile.id)
                .storyViewportCandidate("discover:" + tile.id)
                .onAppear {
                    onAppear(tile)
                }
            }
        }
    }

}

private struct DiscoverCardSkeleton: View {
    var body: some View {
        ZStack {
            UBEYESkeletonBlock()

            VStack(alignment: .leading, spacing: 8) {
                UBEYESkeletonLine(width: 78, height: 10)
                UBEYESkeletonLine(width: 52, height: 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(12)
        }
        .accessibilityHidden(true)
    }
}

struct SuggestedAccountCard: View {
    let account: SuggestedAccount

    var body: some View {
        HStack(spacing: 12) {
            RemoteAvatar(url: account.imageUrl, size: 48, name: account.name)

            VStack(alignment: .leading, spacing: 3) {
                Text(account.name)
                    .font(UBEYETypography.rowTitle)
                    .lineLimit(1)
                Text("@\(account.handle) - \(account.reason)")
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
                    .lineLimit(1)
                Text(account.monetization)
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeRed)
                    .lineLimit(1)
            }

            Spacer()

            UBEYEPill(title: account.storyStreak, systemImage: "flame.fill", tint: .ubeyeRed)
        }
        .padding(12)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.ubeyeDivider)
                .frame(height: 0.5)
                .padding(.leading, 72)
                .accessibilityHidden(true)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
