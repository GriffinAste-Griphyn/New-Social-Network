import Combine
import AVKit
import CryptoKit
import SwiftUI
import UIKit

@MainActor
final class StoryStackStore: ObservableObject {
    @Published private var sourceStack: StoryStack?
    private var deletions: StoryDeletionStore?
    private var deletionObservation: AnyCancellable?
    var stack: StoryStack? {
        get { sourceStack.map { deletions?.filtering($0) ?? $0 } }
        set { sourceStack = newValue }
    }

    func observeDeletions(_ store: StoryDeletionStore) {
        guard deletions !== store else { return }
        deletions = store
        deletionObservation = store.$revision.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    @Published private(set) var isPreviewStack = false
    private var loadGeneration = 0
    @Published var isLoading = false
    @Published var error: String?
    @Published private(set) var loadErrorStatusCode: Int?
    var isStoryUnavailable: Bool { loadErrorStatusCode == 404 || loadErrorStatusCode == 410 }
    @Published var replyText = "" {
        didSet {
            persistActiveReplyDraft()
        }
    }
    @Published var replyConfirmation: String?
    @Published var reportConfirmation: String?
    @Published var isSendingReply = false
    @Published var isPerformingAction = false
    @Published var followedIds = Set<String>()
    @Published var locallyUnfollowedIds = Set<String>()
    @Published private(set) var reactedStoryIds = Set<String>()
    @Published private(set) var sendingReactionIds = Set<String>()
    @Published var storyReplies: [String: [StoryInteractionEvent]] = [:]
    @Published var repliesError: String?
    @Published var loadingRepliesStoryId: String?
    @Published private(set) var storyViewerPages: [String: StoryViewerPageState] = [:]
    @Published private(set) var viewerErrors: [String: String] = [:]
    @Published private(set) var loadingViewersStoryId: String?
    @Published private(set) var loadingMoreViewersStoryId: String?

    private var impressionStartedAt = Date()
    private var lastImpressionStoryId: String?
    private struct ImpressionReport: Equatable {
        let viewedMs: Int
        let completed: Bool
    }
    private var impressionReports: [String: ImpressionReport] = [:]
    private var activeReplyDraftStoryId: String?
    private var isRestoringReplyDraft = false
    private let replyDraftDefaults = UserDefaults.standard

    func load(
        storyId: String,
        api: APIClient,
        mediaEngine: MediaEngine,
        pendingUploads: PendingStoryUploadStore? = nil,
        account: MobileAccount? = nil
    ) async {
        loadGeneration += 1
        let generation = loadGeneration
        let accountIdentity = api.feedSessionIdentity
        observeDeletions(api.storyDeletions)
        isLoading = true
        loadErrorStatusCode = nil
        if stack == nil, let cached = api.memoryCachedStoryStack(storyId: storyId) {
            let displayStack = pendingUploads?.storyStackByMergingPendingUploads(into: cached.story, account: account) ?? cached.story
            let activeIndex = applyLoadedStack(displayStack)
            prepareVisibleMedia(stack ?? displayStack, around: activeIndex, mediaEngine: mediaEngine)
        }
        if stack == nil, let descriptor = api.initialPlaybackDescriptor(storyId: storyId) {
            // Display synchronously before disk work. A descriptor is an opening
            // frame, never a complete cached stack or a known final boundary.
            isPreviewStack = true
            let activeIndex = applyLoadedStack(descriptor.story)
            prepareVisibleMedia(descriptor.story, around: activeIndex, mediaEngine: mediaEngine)
        }
        if stack == nil || isPreviewStack,
           let cached = await api.cachedStoryStackForDisplay(storyId: storyId) {
            guard generation == loadGeneration, accountIdentity == api.feedSessionIdentity, !Task.isCancelled else { return }
            let displayStack = pendingUploads?.storyStackByMergingPendingUploads(into: cached.story, account: account) ?? cached.story
            let activeIndex = applyLoadedStack(displayStack)
            prepareVisibleMedia(stack ?? displayStack, around: activeIndex, mediaEngine: mediaEngine)
            isPreviewStack = false
        } else if stack == nil,
                  storyId == "my-story",
                  let pendingStack = pendingUploads?.storyStackByMergingPendingUploads(into: nil, account: account) {
            let activeIndex = applyLoadedStack(pendingStack)
            prepareVisibleMedia(stack ?? pendingStack, around: activeIndex, mediaEngine: mediaEngine)
        }
        guard generation == loadGeneration, accountIdentity == api.feedSessionIdentity, !Task.isCancelled else { return }
        isLoading = stack == nil || isPreviewStack
        error = nil
        do {
            let response = try await api.storyStack(storyId: storyId, refresh: true)
            guard generation == loadGeneration, accountIdentity == api.feedSessionIdentity, !Task.isCancelled else { return }
            let displayStack = pendingUploads?.storyStackByMergingPendingUploads(into: response.story, account: account) ?? response.story
            let activeIndex = applyLoadedStack(displayStack)
            prepareVisibleMedia(stack ?? displayStack, around: activeIndex, mediaEngine: mediaEngine)
            isPreviewStack = false
        } catch {
            guard generation == loadGeneration, accountIdentity == api.feedSessionIdentity, !Task.isCancelled else { return }
            loadErrorStatusCode = (error as? APIClientError)?.statusCode
            if let status = loadErrorStatusCode, [401, 403, 404, 410].contains(status) {
                // A fresh missing/unauthorized response supersedes every cached
                // stack, including full stacks restored from disk or memory.
                stack = nil
                isPreviewStack = false
                api.invalidateStoryStacks(ids: [storyId])
                if isStoryUnavailable {
                    api.invalidateMobileFeedCache()
                    NotificationCenter.default.post(name: .storyAvailabilityDidChange, object: storyId)
                }
            }
            if storyId == "my-story",
               let pendingStack = pendingUploads?.storyStackByMergingPendingUploads(into: sourceStack, account: account) {
                let activeIndex = applyLoadedStack(pendingStack)
                prepareVisibleMedia(stack ?? pendingStack, around: activeIndex, mediaEngine: mediaEngine)
                self.error = nil
            } else {
                self.error = error.localizedDescription
            }
        }
        isLoading = false
    }

    private func prepareVisibleMedia(_ stack: StoryStack, around index: Int, mediaEngine: MediaEngine) {
        let item = stack.items[safe: index]
        // The destination is required work. Marking it as speculative lets the
        // buffering notification cancel its staged player before viewer checkout.
        mediaEngine.prepare(stack: stack, around: index,
                            activeIdentity: item?.isPlayableVideo == true ? item?.playbackIdentity : nil)
    }

    private func applyLoadedStack(_ nextStack: StoryStack) -> Int {
        stack = nextStack
        let items = stack?.items ?? []
        // A network refresh can finish after navigation. Preserve the current
        // destination and its reply draft instead of promoting the first story.
        let activeIndex = items.firstIndex { $0.id == lastImpressionStoryId } ?? 0
        if let item = items[safe: activeIndex] {
            markActiveItem(item)
        }
        return activeIndex
    }

    func applyPendingUploads(
        pendingUploads: PendingStoryUploadStore,
        account: MobileAccount?,
        mediaEngine: MediaEngine,
        around index: Int
    ) {
        guard stack != nil || !pendingUploads.visibleUploads.isEmpty else {
            return
        }
        guard let mergedStack = pendingUploads.storyStackByMergingPendingUploads(into: sourceStack, account: account) else {
            return
        }

        let previousMediaIdentities = stack?.items.map(\.playbackIdentity) ?? []
        let nextMediaIdentities = mergedStack.items.map(\.playbackIdentity)
        stack = mergedStack
        if lastImpressionStoryId == nil {
            lastImpressionStoryId = mergedStack.items.first?.id
            impressionStartedAt = Date()
        }
        if StoryStackRefreshPolicy.mediaTopologyChanged(
            previousIdentities: previousMediaIdentities,
            nextIdentities: nextMediaIdentities
        ) {
            prepareVisibleMedia(stack ?? mergedStack, around: index, mediaEngine: mediaEngine)
        }
    }

    func loadFollows(api: APIClient) async {
        do {
            let response: FollowStateResponse = try await api.get("/api/mobile/follows")
            followedIds = Set(response.followedCreatorIds)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func markActiveItem(_ item: StoryStackItem) {
        activateReplyDraft(for: item.id)
        if lastImpressionStoryId != item.id {
            impressionStartedAt = Date()
            lastImpressionStoryId = item.id
        }
    }

    func recordImpression(item: StoryStackItem, completed: Bool, api: APIClient) async {
        guard !PendingStoryUploadStore.isPendingStoryId(item.id) else {
            return
        }

        let viewedMs = max(0, Int(Date().timeIntervalSince(impressionStartedAt) * 1000))
        let previous = impressionReports[item.id]
        if previous?.completed == true {
            return
        }
        if !completed {
            guard viewedMs >= 1_000 else {
                return
            }
            if let previous, viewedMs - previous.viewedMs < 5_000 {
                return
            }
        }

        let report = ImpressionReport(viewedMs: viewedMs, completed: completed)
        impressionReports[item.id] = report
        do {
            try await api.recordStoryImpression(
                storyId: item.id,
                viewedMs: viewedMs,
                completed: completed
            )
        } catch {
            if impressionReports[item.id] == report {
                impressionReports[item.id] = previous
            }
        }
    }

    func sendReply(item: StoryStackItem, api: APIClient) async {
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }

        isSendingReply = true
        UBEYEFeedback.impact(.light)
        error = nil
        replyConfirmation = nil
        do {
            let _: StoryInteractionResponse = try await api.sendStoryReply(storyId: item.id, body: trimmed, reaction: nil)
            replyText = ""
            replyConfirmation = "Message sent"
            UBEYEFeedback.success()
        } catch {
            self.error = error.localizedDescription
            UBEYEFeedback.error()
        }
        isSendingReply = false
    }

    private func activateReplyDraft(for storyId: String) {
        guard activeReplyDraftStoryId != storyId else {
            return
        }

        activeReplyDraftStoryId = storyId
        isRestoringReplyDraft = true
        replyText = replyDraftDefaults.string(forKey: replyDraftKey(for: storyId)) ?? ""
        isRestoringReplyDraft = false
    }

    private func persistActiveReplyDraft() {
        guard !isRestoringReplyDraft, let activeReplyDraftStoryId else {
            return
        }

        let key = replyDraftKey(for: activeReplyDraftStoryId)
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            replyDraftDefaults.removeObject(forKey: key)
        } else {
            replyDraftDefaults.set(replyText, forKey: key)
        }
    }

    private func replyDraftKey(for storyId: String) -> String {
        "ubeye.story-reply-draft.\(storyId)"
    }

    func clearReplyConfirmation() {
        replyConfirmation = nil
    }

    func clearReportConfirmation() {
        reportConfirmation = nil
    }

    func loadReplies(item: StoryStackItem, api: APIClient, force: Bool = false) async {
        if !force, storyReplies[item.id] != nil {
            return
        }

        loadingRepliesStoryId = item.id
        repliesError = nil
        defer {
            if loadingRepliesStoryId == item.id {
                loadingRepliesStoryId = nil
            }
        }

        do {
            let response: StoryInteractionInboxResponse = try await api.get("/api/mobile/stories/\(item.id)/interactions")
            storyReplies[item.id] = response.interactions
        } catch {
            repliesError = error.localizedDescription
        }
    }

    func loadViewers(item: StoryStackItem, api: APIClient, force: Bool = false) async {
        if !force, storyViewerPages[item.id] != nil {
            return
        }

        loadingViewersStoryId = item.id
        viewerErrors.removeValue(forKey: item.id)
        defer {
            if loadingViewersStoryId == item.id {
                loadingViewersStoryId = nil
            }
        }

        do {
            let response = try await api.storyViewers(storyId: item.id)
            storyViewerPages[item.id] = StoryViewerPageState(
                viewers: response.viewers,
                totalViewers: response.totalViewers,
                totalViews: response.totalViews,
                nextCursor: response.nextCursor
            )
        } catch {
            viewerErrors[item.id] = error.localizedDescription
        }
    }

    func loadMoreViewers(item: StoryStackItem, api: APIClient) async {
        guard loadingMoreViewersStoryId != item.id,
              let page = storyViewerPages[item.id],
              let cursor = page.nextCursor else {
            return
        }

        loadingMoreViewersStoryId = item.id
        viewerErrors.removeValue(forKey: item.id)
        defer {
            if loadingMoreViewersStoryId == item.id {
                loadingMoreViewersStoryId = nil
            }
        }

        do {
            let response = try await api.storyViewers(
                storyId: item.id,
                cursor: cursor
            )
            var updatedPage = storyViewerPages[item.id] ?? page
            let existingViewerIds = Set(updatedPage.viewers.map(\.id))
            updatedPage.viewers.append(
                contentsOf: response.viewers.filter { !existingViewerIds.contains($0.id) }
            )
            updatedPage.totalViewers = response.totalViewers
            updatedPage.totalViews = response.totalViews
            updatedPage.nextCursor = response.nextCursor
            storyViewerPages[item.id] = updatedPage
        } catch {
            viewerErrors[item.id] = error.localizedDescription
        }
    }

    func sendReaction(_ reaction: String, item: StoryStackItem, api: APIClient) async {
        let actionScope = api.accountScope
        guard !sendingReactionIds.contains(item.id) else {
            return
        }

        reactedStoryIds.insert(item.id)
        sendingReactionIds.insert(item.id)
        error = nil
        defer { sendingReactionIds.remove(item.id) }
        do {
            let _: StoryInteractionResponse = try await api.sendStoryReply(storyId: item.id, body: nil, reaction: reaction)
        } catch {
            if !NetworkQualityMonitor.shared.isConnected {
                PendingSocialActionQueue.shared.enqueue(
                    .reaction,
                    targetId: item.id,
                    value: reaction,
                    accountScope: actionScope
                )
                return
            }
            reactedStoryIds.remove(item.id)
            self.error = error.localizedDescription
        }
    }

    func followCreator(api: APIClient) async {
        let actionScope = api.accountScope
        guard let creatorId = stack?.creatorId else {
            return
        }

        struct Body: Encodable {
            let creatorId: String
        }

        isPerformingAction = true
        error = nil
        defer { isPerformingAction = false }

        followedIds.insert(creatorId)
        locallyUnfollowedIds.remove(creatorId)
        UBEYEFeedback.selection()

        do {
            let _: BasicOkResponse = try await api.post("/api/mobile/follows", body: Body(creatorId: creatorId))
            NotificationCenter.default.post(name: .followingQueueDidChange, object: nil)
            UBEYEFeedback.success()
        } catch {
            if !NetworkQualityMonitor.shared.isConnected {
                PendingSocialActionQueue.shared.enqueue(.follow, targetId: creatorId, accountScope: actionScope)
                return
            }
            followedIds.remove(creatorId)
            self.error = error.localizedDescription
            UBEYEFeedback.error()
        }
    }

    func unfollowCreator(api: APIClient) async {
        let actionScope = api.accountScope
        guard let creatorId = stack?.creatorId else {
            return
        }

        struct Body: Encodable {
            let creatorId: String
        }

        isPerformingAction = true
        error = nil
        defer { isPerformingAction = false }

        followedIds.remove(creatorId)
        locallyUnfollowedIds.insert(creatorId)
        UBEYEFeedback.selection()

        do {
            let _: BasicOkResponse = try await api.delete("/api/mobile/follows", body: Body(creatorId: creatorId))
            NotificationCenter.default.post(name: .followingQueueDidChange, object: nil)
            UBEYEFeedback.success()
        } catch {
            if !NetworkQualityMonitor.shared.isConnected {
                PendingSocialActionQueue.shared.enqueue(.unfollow, targetId: creatorId, accountScope: actionScope)
                return
            }
            followedIds.insert(creatorId)
            locallyUnfollowedIds.remove(creatorId)
            self.error = error.localizedDescription
            UBEYEFeedback.error()
        }
    }

    func report(item: StoryStackItem, reason: StoryReportReason, details: String?, api: APIClient) async -> Bool {
        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            let _: SafetyReportResponse = try await api.submitReport(
                targetKind: "story",
                targetId: item.id,
                reason: reason.rawValue,
                details: details
            )
            api.invalidateStoryStacks(ids: [item.id, stack?.id].compactMap { $0 })
            api.invalidateMobileFeedCache()
            reportConfirmation = "Story reported"
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func blockCreator(api: APIClient) async -> Bool {
        guard let creatorId = stack?.creatorId else {
            return false
        }

        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            try await api.blockUser(userId: creatorId, reason: "Blocked from story viewer")
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

struct EmptyPayload: Encodable {}
