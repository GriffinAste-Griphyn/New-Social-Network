import Foundation

enum SocialAssetKind: String, Codable, Hashable {
    case image
    case video
}

struct MobileAccount: Codable, Equatable {
    let email: String
    var displayName: String
    var handle: String
    var avatarUrl: URL?
    let mobileToken: String
}

struct MobileAuthUser: Codable {
    let email: String
    let displayName: String?
    let handle: String?
    let avatarUrl: URL?
}

struct AuthResponse: Codable {
    let ok: Bool
    let user: MobileAuthUser
    let profileComplete: Bool
    let mobileToken: String
}

struct SignupResponse: Codable {
    let ok: Bool
    let pendingEmail: String
    let message: String?
}

struct BasicOkResponse: Codable {
    let ok: Bool
}

struct MobilePerformanceEventUpload: Codable, Sendable {
    let name: String
    let durationMs: Int?
    let metadata: [String: String]
    let clientCreatedAt: String
}

enum NotificationPreferenceType: String, Codable, CaseIterable, Identifiable {
    case creatorStories = "creator_stories"
    case replies
    case follows

    var id: String { rawValue }

    var title: String {
        switch self {
        case .creatorStories:
            "Story posts"
        case .replies:
            "Replies"
        case .follows:
            "New followers"
        }
    }

    var subtitle: String {
        switch self {
        case .creatorStories:
            "When creators you follow post a story"
        case .replies:
            "When someone replies to your stories"
        case .follows:
            "When someone follows your profile"
        }
    }

    var icon: String {
        switch self {
        case .creatorStories:
            "play.rectangle.on.rectangle"
        case .replies:
            "bubble.left.and.bubble.right"
        case .follows:
            "person.crop.circle.badge.plus"
        }
    }
}

struct NotificationPreference: Codable, Identifiable, Equatable {
    let type: NotificationPreferenceType
    var enabled: Bool

    var id: NotificationPreferenceType { type }
}

struct NotificationPreferencesResponse: Codable {
    let ok: Bool
    let preferences: [NotificationPreference]
}

struct SessionPreview: Codable {
    let displayName: String
    let handle: String
}

struct FollowingProfile: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let handle: String
    let imageUrl: URL?
    let activeStoryId: String?
    let hasActiveStory: Bool?
}

struct StoryTextOverlay: Codable, Hashable, Identifiable {
    let id: String
    let label: String
    let positionX: Double
    let positionY: Double
    let kind: String?
    let href: URL?
    let sourceInteractionId: String?
    let sourceActorName: String?
    let sourceActorHandle: String?
    let sourceActorAvatarUrl: URL?
}

struct StoryMediaRendition: Codable, Hashable {
    var mediumUrl: URL? = nil
    let mediaUrl: URL
    let thumbnailUrl: URL?
    let placeholderUrl: URL?
    let storageProvider: String?
    let storageKey: String?
    let contentType: String?
    let byteSize: Int?
    let checksum: String?
    let width: Int?
    let height: Int?
    let durationMs: Int?
    let processingStatus: String?
}

struct StoryMediaRenditions: Codable, Hashable {
    let playback: StoryMediaRendition
    let original: StoryMediaRendition?
}

struct QuotedStoryReply: Codable, Identifiable, Hashable {
    let id: String
    let actorName: String
    let actorHandle: String
    let actorAvatarUrl: URL?
    let message: String
}

struct StoryPosterDelivery: Codable, Hashable {
    let thumbnailUrl: URL?
    let cardUrl: URL?
    let displayUrl: URL?
    let expiresAt: String?

    private enum CodingKeys: String, CodingKey { case thumbnailUrl, cardUrl, displayUrl, expiresAt }
}

extension StoryPosterDelivery {
    init(from decoder: Decoder) throws {
        // Optional acceleration metadata must never make the canonical feed fail
        // to decode, including during mixed-version backend rollouts.
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        thumbnailUrl = try? values?.decode(URL.self, forKey: .thumbnailUrl)
        cardUrl = try? values?.decode(URL.self, forKey: .cardUrl)
        displayUrl = try? values?.decode(URL.self, forKey: .displayUrl)
        expiresAt = try? values?.decode(String.self, forKey: .expiresAt)
    }
}

struct StoryCard: Codable, Identifiable, Hashable {
    var posterDelivery: StoryPosterDelivery? = nil
    let id: String
    let creator: String
    let handle: String
    let assetKind: SocialAssetKind
    let mediaUrl: URL
    let thumbnailUrl: URL?
    let placeholderUrl: URL?
    let renditions: StoryMediaRenditions?
    let title: String
    let processingStatus: String?
    let textOverlays: [StoryTextOverlay]?
    let durationSeconds: Double?
    let lastUploadedAt: String?
    let progressPercent: Double?
    let timelineSegmentCount: Int?
}

extension StoryCard {
    private var activeVideoRendition: StoryMediaRendition? {
        if assetKind == .video,
           processingStatus != nil,
           processingStatus != "ready",
           let original = renditions?.original {
            return original
        }
        return renditions?.playback
    }

    var playbackMediaUrl: URL {
        activeVideoRendition?.mediaUrl ?? mediaUrl
    }

    var playbackThumbnailUrl: URL? {
        activeVideoRendition?.thumbnailUrl ?? renditions?.playback.thumbnailUrl ?? thumbnailUrl
    }

    var cardThumbnailUrl: URL? {
        // Feed cards must stay thumbnail-first. Falling back to the playback
        // canvas for legacy image thumbnails multiplies network and decode work
        // during feed preheating; corrected framing belongs in the derivative.
        return StoryMediaURLPolicy.thumbnail(playbackThumbnailUrl ?? playbackMediaUrl)
    }

    var playbackMediumUrl: URL? {
        assetKind == .image ? renditions?.playback.mediumUrl : nil
    }

    var playbackPlaceholderUrl: URL? {
        activeVideoRendition?.placeholderUrl ?? placeholderUrl ?? playbackThumbnailUrl
    }

    var isProcessingVideo: Bool {
        assetKind == .video &&
            processingStatus != nil &&
            processingStatus != "ready" &&
            renditions?.original == nil
    }

    var hasVideoProcessingFailed: Bool {
        assetKind == .video && processingStatus == "error"
    }

    var isPlayableVideo: Bool {
        assetKind == .video && !isProcessingVideo
    }

    var playbackIdentity: String {
        stablePlaybackIdentity(
            storyId: id,
            rendition: activeVideoRendition
        )
    }

    var playbackSource: StoryVideoPlaybackSource {
        StoryVideoPlaybackSource(
            identity: playbackIdentity,
            url: playbackMediaUrl,
            durationSeconds: durationSeconds,
            pixelWidth: activeVideoRendition?.width,
            pixelHeight: activeVideoRendition?.height
        )
    }
}

struct DiscoverTile: Codable, Identifiable, Hashable {
    var posterDelivery: StoryPosterDelivery? = nil
    let id: String
    let assetKind: SocialAssetKind?
    let imageUrl: URL?
    let thumbnailUrl: URL?
    let title: String
    let subtitle: String?
    let activeStoryId: String?
    let hasActiveStory: Bool?

    var cardThumbnailUrl: URL? {
        StoryMediaURLPolicy.card(thumbnailUrl ?? imageUrl)
    }
}

struct SuggestedAccount: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let handle: String
    let imageUrl: URL?
    let storyStreak: String
    let reason: String
    let monetization: String
}

struct MyStorySummary: Codable, Hashable {
    struct Owner: Codable, Hashable {
        let id: String
        let name: String
        let handle: String
        let imageUrl: URL?
    }

    let owner: Owner
    let hasActiveStory: Bool
    let liveCount: Int
    let latestThumbnailUrl: URL?
    let latestAssetKind: SocialAssetKind?
    let latestTextOverlays: [StoryTextOverlay]?
    let expiresSoonLabel: String?
    let items: [StoryCard]
    // Compact startup includes a preview, while the viewer loads its full stack.
    var hasMoreItems: Bool? = nil
    var latestUploadedAt: String? = nil
}

extension MyStorySummary {
    func removingStories(ids: Set<String>) -> MyStorySummary {
        let remaining = items.filter { !ids.contains($0.id) }
        let removedCount = items.count - remaining.count
        guard removedCount > 0 else { return self }
        let count = hasMoreItems == true ? max(0, liveCount - removedCount) : remaining.count
        let latest = remaining.last
        return MyStorySummary(owner: owner, hasActiveStory: count > 0, liveCount: count,
            latestThumbnailUrl: latest?.cardThumbnailUrl, latestAssetKind: latest?.assetKind,
            latestTextOverlays: latest?.textOverlays ?? [],
            expiresSoonLabel: count > 0 ? expiresSoonLabel : nil, items: remaining,
            hasMoreItems: hasMoreItems.map { _ in count > remaining.count },
            latestUploadedAt: latest?.lastUploadedAt)
    }

    var cardThumbnailUrl: URL? {
        items.last?.cardThumbnailUrl ?? StoryMediaURLPolicy.thumbnail(latestThumbnailUrl)
    }

    var cardTextOverlays: [StoryTextOverlay]? {
        // Derive both fields from the same story, including partial feed updates.
        // A story with no text must not inherit the summary's previous overlays.
        if let item = items.last { return item.textOverlays }
        return latestTextOverlays
    }
}

struct MobileFeedPageResponse: Decodable {
    var initialPlaybackDescriptors: [InitialPlaybackDescriptor]? = nil
    let ok: Bool
    let followingTimelineStories: [StoryCard]
    let nextCursor: String?
    var mediaConfig: MobileMediaConfigResponse.Media? = nil
}

struct MobileFeedResponse: Codable {
    let ok: Bool
    let session: SessionPreview
    let followingProfiles: [FollowingProfile]
    let followingStories: [StoryCard]
    let followingTimelineStories: [StoryCard]?
    let nextCursor: String?
    let discoverTiles: [DiscoverTile]
    let initialStoryStacks: [String: StoryStackResponse]?
    let suggestedAccounts: [SuggestedAccount]
    let myStory: MyStorySummary
    var initialPlaybackDescriptors: [InitialPlaybackDescriptor]? = nil
    var mediaConfig: MobileMediaConfigResponse.Media? = nil
}

extension MobileFeedResponse {
    var verticalFollowingStories: [StoryCard] {
        followingTimelineStories ?? followingStories
    }
}

struct FollowStateResponse: Codable {
    let ok: Bool
    let followedCreatorIds: [String]
}

struct FollowProfilesResponse: Codable {
    let ok: Bool
    let followers: [FollowingProfile]
    let following: [FollowingProfile]
}

struct DiscoverSearchResponse: Codable {
    let ok: Bool
    let profiles: [FollowingProfile]
    let nextCursor: String?
}

struct CreatorStatsResponse: Codable {
    struct Earnings: Codable {
        let totalCents: Int?
        let pendingCents: Int?
        let approvedCents: Int?
        let paidCents: Int?
        let reversedCents: Int?
        let availableCents: Int?
        let nextAvailableAt: String?
    }

    struct Stats: Codable {
        struct Story: Codable, Identifiable, Hashable {
            struct Comment: Codable, Identifiable, Hashable {
                struct Actor: Codable, Hashable {
                    let id: String
                    let name: String
                    let handle: String
                    let imageUrl: URL?
                }

                let id: String
                let storyId: String
                let actor: Actor
                let body: String?
                let mediaUrl: URL?
                let mediaThumbnailUrl: URL?
                let mediaAssetKind: SocialAssetKind?
                let createdAt: String
            }

            let id: String
            let assetKind: SocialAssetKind
            let mediaUrl: URL
            let thumbnailUrl: URL?
            let caption: String?
            let status: String
            let createdAt: String
            let expiresAt: String
            let views: Int
            let uniqueViewers: Int
            let completedViews: Int
            let completionRate: Int
            let averageViewedSeconds: Double
            let comments: Int
            let replies: Int
            let earningsCents: Int
            let pendingEarningsCents: Int
            let paidEarningsCents: Int
            let commentItems: [Comment]

            private enum CodingKeys: String, CodingKey {
                case id
                case assetKind
                case mediaUrl
                case thumbnailUrl
                case caption
                case status
                case createdAt
                case expiresAt
                case views
                case uniqueViewers
                case completedViews
                case completionRate
                case averageViewedSeconds
                case comments
                case replies
                case earningsCents
                case pendingEarningsCents
                case paidEarningsCents
                case commentItems
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)

                id = try container.decode(String.self, forKey: .id)
                assetKind = try container.decode(SocialAssetKind.self, forKey: .assetKind)
                mediaUrl = try container.decode(URL.self, forKey: .mediaUrl)
                thumbnailUrl = try container.decodeIfPresent(URL.self, forKey: .thumbnailUrl)
                caption = try container.decodeIfPresent(String.self, forKey: .caption)
                status = try container.decode(String.self, forKey: .status)
                createdAt = try container.decode(String.self, forKey: .createdAt)
                expiresAt = try container.decode(String.self, forKey: .expiresAt)
                views = try container.decode(Int.self, forKey: .views)
                uniqueViewers = try container.decode(Int.self, forKey: .uniqueViewers)
                completedViews = try container.decode(Int.self, forKey: .completedViews)
                completionRate = try container.decode(Int.self, forKey: .completionRate)
                averageViewedSeconds = try container.decode(Double.self, forKey: .averageViewedSeconds)
                comments = try container.decode(Int.self, forKey: .comments)
                replies = try container.decode(Int.self, forKey: .replies)
                earningsCents = try container.decode(Int.self, forKey: .earningsCents)
                pendingEarningsCents = try container.decode(Int.self, forKey: .pendingEarningsCents)
                paidEarningsCents = try container.decode(Int.self, forKey: .paidEarningsCents)
                commentItems = try container.decodeIfPresent([Comment].self, forKey: .commentItems) ?? []
            }
        }

        let followerCount: Int
        let followingCount: Int
        let totalStories: Int
        let liveStories: Int
        let expiredStories: Int
        let removedStories: Int
        let totalViews: Int
        let uniqueViewers: Int
        let completedViews: Int
        let completionRate: Int
        let averageViewedSeconds: Double
        let totalViewedSeconds: Int
        let comments: Int
        let replies: Int
        let earnings: Earnings
        let stories: [Story]
    }

    let ok: Bool
    let stats: Stats
}

struct StripeConnectStatusResponse: Codable {
    struct Status: Codable {
        let connected: Bool?
        let chargesEnabled: Bool?
        let payoutsEnabled: Bool?
        let onboardingUrl: URL?
        let dashboardUrl: URL?
        let requirementsDue: [String]?
    }

    let ok: Bool
    let status: Status?
    let earnings: CreatorStatsResponse.Earnings?
}

/// A scoped opening preview, never a complete stack or pagination result.
struct InitialPlaybackDescriptor: Codable, Hashable {
    let viewerId: String
    let stackId: String
    let owner: MyStorySummary.Owner
    let item: StoryStackItem
    let expiresAt: String

    func isValid(viewerId: String, now: Date = Date()) -> Bool {
        self.viewerId == viewerId && !stackId.isEmpty &&
            StoryPlaybackURLPolicy.date(expiresAt).map { $0 > now } == true &&
            (item.assetKind != .video || item.isPlayableVideo)
    }

    var story: StoryStack {
        StoryStack(id: stackId, creatorId: owner.id, creator: owner.name,
                   handle: owner.handle, avatarUrl: owner.imageUrl, items: [item])
    }
}

struct StoryStackResponse: Codable {
    let ok: Bool
    let story: StoryStack
}

struct StoryStack: Codable, Identifiable, Hashable {
    let id: String
    let creatorId: String
    let creator: String
    let handle: String
    let avatarUrl: URL?
    let items: [StoryStackItem]
}

struct StoryStackItem: Codable, Identifiable, Hashable {
    var posterDelivery: StoryPosterDelivery? = nil
    struct Stats: Codable, Hashable {
        let views: Int
        let uniqueViewers: Int
        let completedViews: Int
        let completionRate: Double
        let averageViewedSeconds: Double
        let comments: Int
        let replies: Int
        let earningsCents: Int
    }

    let id: String
    let assetKind: SocialAssetKind
    let mediaUrl: URL
    let thumbnailUrl: URL?
    let placeholderUrl: URL?
    let renditions: StoryMediaRenditions?
    let title: String
    let processingStatus: String?
    let textOverlays: [StoryTextOverlay]?
    let postedAt: String
    let durationSeconds: Double?
    let captionVerticalPercent: Double?
    let stats: Stats?
    var expiresAt: String? = nil
    var adaptiveMediaUrl: URL? = nil
    var playbackExpiresAt: String? = nil
}

extension StoryStackItem {
    var playbackVideoContentMode: StoryImageContentMode {
        StoryVideoFramingPolicy.contentMode(
            width: activeVideoRendition?.width,
            height: activeVideoRendition?.height
        )
    }

    private var activeVideoRendition: StoryMediaRendition? {
        if assetKind == .video,
           processingStatus != nil,
           processingStatus != "ready",
           let original = renditions?.original {
            return original
        }
        return renditions?.playback
    }

    var playbackMediaUrl: URL {
        activeVideoRendition?.mediaUrl ?? mediaUrl
    }

    var playbackThumbnailUrl: URL? {
        activeVideoRendition?.thumbnailUrl ?? renditions?.playback.thumbnailUrl ?? thumbnailUrl
    }

    var playbackMediumUrl: URL? {
        assetKind == .image ? renditions?.playback.mediumUrl : nil
    }

    var playbackPlaceholderUrl: URL? {
        activeVideoRendition?.placeholderUrl ?? placeholderUrl ?? playbackThumbnailUrl
    }

    var isProcessingVideo: Bool {
        assetKind == .video &&
            processingStatus != nil &&
            processingStatus != "ready" &&
            renditions?.original == nil
    }

    var hasVideoProcessingFailed: Bool {
        assetKind == .video && processingStatus == "error"
    }

    var isPlayableVideo: Bool {
        assetKind == .video && !isProcessingVideo
    }

    var playbackIdentity: String {
        stablePlaybackIdentity(
            storyId: id,
            rendition: activeVideoRendition
        )
    }

    var playbackSource: StoryVideoPlaybackSource {
        StoryVideoPlaybackSource(
            identity: playbackIdentity,
            url: playbackMediaUrl,
            durationSeconds: durationSeconds,
            pixelWidth: activeVideoRendition?.width,
            pixelHeight: activeVideoRendition?.height,
            adaptiveURL: adaptiveMediaUrl,
            playbackExpiresAt: playbackExpiresAt.flatMap(StoryPlaybackURLPolicy.date)
        )
    }
}

private func stablePlaybackIdentity(
    storyId: String,
    rendition: StoryMediaRendition?
) -> String {
    if let storageKey = rendition?.storageKey?.trimmingCharacters(in: .whitespacesAndNewlines),
       !storageKey.isEmpty {
        return "storage:\(storageKey)"
    }

    if let checksum = rendition?.checksum?.trimmingCharacters(in: .whitespacesAndNewlines),
       !checksum.isEmpty {
        return "checksum:\(checksum)"
    }

    return "story:\(storyId)"
}

struct StoryInteractionResponse: Codable {
    struct Asset: Codable {
        let assetKind: SocialAssetKind
        let mediaUrl: URL
        let thumbnailUrl: URL?
        let placeholderUrl: URL?
        let renditions: StoryMediaRenditions?
    }

    let ok: Bool
    let asset: Asset?
}

struct StoryInteractionInboxResponse: Codable {
    let ok: Bool
    let interactions: [StoryInteractionEvent]
    let sentInteractions: [SentStoryInteractionEvent]
}

struct StoryViewersResponse: Codable {
    let ok: Bool
    let viewers: [StoryViewerProfile]
    let totalViewers: Int
    let totalViews: Int
    let nextCursor: String?
}

struct StoryViewerProfile: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let handle: String
    let imageUrl: URL?
    let viewCount: Int
    let lastViewedAt: String
}

struct StoryInteractionEvent: Codable, Identifiable, Hashable {
    struct Story: Codable, Hashable {
        let assetKind: SocialAssetKind
        let mediaUrl: URL
        let thumbnailUrl: URL?
        let placeholderUrl: URL?
    }

    struct Actor: Codable, Hashable {
        let id: String
        let name: String
        let handle: String
        let imageUrl: URL?
    }

    let id: String
    let storyId: String
    let creatorId: String
    let story: Story
    let actor: Actor
    let kind: String
    let body: String?
    let reaction: String?
    let mediaUrl: URL?
    let mediaThumbnailUrl: URL?
    let mediaAssetKind: SocialAssetKind?
    let createdAt: String
}

struct SentStoryInteractionEvent: Codable, Identifiable, Hashable {
    struct Target: Codable, Hashable {
        let id: String
        let name: String
        let handle: String
        let imageUrl: URL?
    }

    let id: String
    let storyId: String
    let creatorId: String
    let story: StoryInteractionEvent.Story
    let actor: StoryInteractionEvent.Actor
    let target: Target
    let kind: String
    let body: String?
    let reaction: String?
    let mediaUrl: URL?
    let mediaThumbnailUrl: URL?
    let mediaAssetKind: SocialAssetKind?
    let createdAt: String
}

struct StoryImpressionResponse: Codable {
    let ok: Bool
}

struct SafetyReportResponse: Codable {
    let ok: Bool
    let reportId: String
}

struct AvatarUploadResponse: Codable {
    let ok: Bool
    let user: MobileAuthUser
}

struct AvatarCrop: Codable, Equatable {
    let originX: Double
    let originY: Double
    let width: Double
    let height: Double
}

struct AvatarSourceResponse: Codable {
    let ok: Bool
    let sourceUrl: URL?
    let fallbackAvatarUrl: URL?
}

struct BlockedProfilesResponse: Codable {
    struct BlockedProfile: Codable, Identifiable, Hashable {
        let id: String
        let name: String?
        let handle: String?
        let imageUrl: URL?
    }

    let ok: Bool
    let blocked: [BlockedProfile]
}

struct StoryUploadResponse: Codable {
    struct Asset: Codable {
        let assetKind: SocialAssetKind
        let mediaUrl: URL
        let thumbnailUrl: URL?
        let placeholderUrl: URL?
        let renditions: StoryMediaRenditions?
    }

    let ok: Bool
    let storyId: String
    let asset: Asset
    let processingStatus: String?
    let providerStatus: String?
    let providerPctComplete: Int?
    let fullQualityReady: Bool?
    let providerError: String?
    let lastCheckedAt: String?
    let readyAt: String?
    let moderationStatus: String?
    let moderationReason: String?
    let textOverlays: [StoryTextOverlay]?
}

struct ImageUploadPart: Codable, Hashable {
    let pathname: String
    let uploadUrl: URL
    let clientToken: String
    let contentType: String
    let maxSizeBytes: Int64
    let access: String?
    let provider: String?

    init(
        pathname: String,
        uploadUrl: URL,
        clientToken: String,
        contentType: String,
        maxSizeBytes: Int64,
        access: String?,
        provider: String? = nil
    ) {
        self.pathname = pathname
        self.uploadUrl = uploadUrl
        self.clientToken = clientToken
        self.contentType = contentType
        self.maxSizeBytes = maxSizeBytes
        self.access = access
        self.provider = provider
    }
}

struct ImageUploadResponse: Codable, Hashable {
    let ok: Bool
    let storageProvider: String?
    let basePathname: String
    var uploadSessionId: String? = nil
    let source: ImageUploadPart?
    let display: ImageUploadPart?
    let thumbnail: ImageUploadPart?
}

struct BlobUploadResult: Codable {
    let url: URL
    let downloadUrl: URL?
    let pathname: String
    let contentType: String?
    let contentDisposition: String?
    let etag: String?
}

struct PreparedImageDerivativeUpload: Codable, Hashable {
    let pathname: String
    let contentType: String
    let byteSize: Int64
    let checksum: String
    let width: Int?
    let height: Int?
}

struct MobileMediaConfigResponse: Codable {
    struct Media: Codable {
        struct LimitPair: Codable {
            let constrained: Int
            let standard: Int
        }

        struct BitRatePair: Codable {
            let constrained: Double
            let standard: Double
        }

        struct Resolution: Codable {
            let width: Double
            let height: Double
        }

        struct ResolutionPair: Codable {
            let constrained: Resolution
            let standard: Resolution
        }

        let version: String
        let rolloutProfile: String?
        let startupMode: String?
        let startupExperiment: String?
        let blobUploadsAvailable: Bool?
        let profilePhotoUploadsAvailable: Bool?
        let storyImageUploadsAvailable: Bool?
        let imageDerivativeUploadEnabled: Bool
        let qoeAccessLogSampleRate: Double
        var uploadExperiment: String? = nil
        var adaptiveUploadEncodingEnabled: Bool? = nil
        var adaptiveUploadChunksEnabled: Bool? = nil
        let uploadChunkBytes: Int
        let blobMultipartThresholdBytes: LimitPair?
        let blobMultipartPartBytes: LimitPair?
        let blobMultipartConcurrency: LimitPair?
        let mediaFileCacheMaxBytes: Int
        let imagePreheatLimit: LimitPair
        let stackPreheatLimit: LimitPair
        let preparedPlayerLimit: LimitPair
        let persistentVideoPreheatLimit: LimitPair
        let offlineHLSPreheatLimit: LimitPair
        let offlineHLSCacheMaxAssets: Int
        let startupStreamingPeakBitRate: BitRatePair
        let startupStreamingMaximumResolution: ResolutionPair
        let preparedStreamingPeakBitRate: BitRatePair?
        let preparedStreamingMaximumResolution: ResolutionPair?
    }

    let ok: Bool
    let media: Media
}

struct VideoUploadResponse: Codable, Hashable {
    let ok: Bool
    let uid: String
    let uploadSessionId: String?
    let uploadUrl: URL
    let uploadProtocol: String?
    let poster: ImageUploadPart?
    var source: ImageUploadPart? = nil
    var freshUpload: Bool? = nil

    var supportsDirectVideoUpload: Bool {
        switch uploadProtocol {
        case "tus":
            return true
        case "vercel-blob":
            return source != nil
        default:
            return false
        }
    }
}

struct StoryStatusResponse: Codable {
    struct Story: Codable {
        let id: String
        let status: String
        let processingStatus: String
        let hasOriginalRendition: Bool?
        let providerStatus: String?
        let providerPctComplete: Int?
        let fullQualityReady: Bool?
        let providerError: String?
        let isLive: Bool
        let pollAfterMs: Int?
        let moderationStatus: String?
        let moderationReason: String?
    }

    let ok: Bool
    let story: Story
}

enum StoryReadinessResult: Equatable {
    case live
    case processingFailed
    case underReview(String?)
    case rejected(String?)
    case timedOut
}

enum StoryReadinessPolicy {
    static func terminalResult(for story: StoryStatusResponse.Story) -> StoryReadinessResult? {
        if story.isLive {
            return .live
        }
        if story.processingStatus == "error" || story.providerStatus == "error" {
            return .processingFailed
        }
        if story.moderationStatus == "rejected" {
            return .rejected(story.moderationReason)
        }
        if story.moderationStatus == "flagged" {
            return .underReview(story.moderationReason)
        }
        return nil
    }
}

enum StoryReadinessPollingPolicy {
    static func delayMilliseconds(
        requestedMilliseconds: Int?,
        attempt: Int
    ) -> Int {
        let fallbackMilliseconds: Int
        switch attempt {
        case 0..<6:
            fallbackMilliseconds = 750
        case 6..<16:
            fallbackMilliseconds = 1_500
        default:
            fallbackMilliseconds = 3_000
        }
        return min(max(requestedMilliseconds ?? fallbackMilliseconds, 500), 10_000)
    }
}

struct APIErrorEnvelope: Decodable {
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case error
    }

    private struct NestedError: Decodable {
        let message: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let message = try? container.decode(String.self, forKey: .error) {
            error = message
            return
        }

        error = try? container.decode(NestedError.self, forKey: .error).message
    }
}
