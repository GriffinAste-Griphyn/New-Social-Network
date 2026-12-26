import SwiftUI

@MainActor
final class DiscoverStore: ObservableObject {
    @Published var query = ""
    @Published var profiles: [FollowingProfile] = []
    @Published var followedIds = Set<String>()
    @Published var isLoading = false
    @Published var error: String?
    @Published private(set) var nextCursor: String?
    @Published private(set) var pageFailed = false
    private var searchGeneration = 0
    private var isLoadingPage = false

    func load(api: APIClient) async {
        async let search: Void = search(api: api)
        async let follows: Void = loadFollows(api: api)
        _ = await (search, follows)
    }

    func search(api: APIClient) async {
        searchGeneration += 1
        let generation = searchGeneration
        let submittedQuery = query
        isLoading = true
        isLoadingPage = false
        nextCursor = nil
        pageFailed = false
        defer { if generation == searchGeneration { isLoading = false } }
        error = nil
        do {
            let response = try await fetchProfiles(api: api, query: submittedQuery)
            guard generation == searchGeneration, query == submittedQuery, !Task.isCancelled else {
                return
            }
            profiles = response.profiles
            nextCursor = response.nextCursor

            // Show the first page immediately and get a head start on the next one.
            // Further pages load when the directory footer comes into view.
            if let cursor = nextCursor {
                isLoading = false
                await loadMore(api: api, cursor: cursor)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == searchGeneration, query == submittedQuery, !Task.isCancelled else {
                return
            }
            if !error.isCancellation { self.error = error.localizedDescription }
        }
    }

    func loadMore(api: APIClient, cursor: String) async {
        guard !isLoading, !isLoadingPage, nextCursor == cursor,
              query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let generation = searchGeneration
        let submittedQuery = query
        isLoadingPage = true
        pageFailed = false
        defer { if generation == searchGeneration { isLoadingPage = false } }

        do {
            let response = try await fetchProfiles(api: api, query: submittedQuery, after: cursor)
            guard generation == searchGeneration, query == submittedQuery, !Task.isCancelled else { return }
            let existingIDs = Set(profiles.map(\.id))
            profiles.append(contentsOf: response.profiles.filter { !existingIDs.contains($0.id) })
            nextCursor = response.nextCursor
        } catch {
            guard generation == searchGeneration, query == submittedQuery, !Task.isCancelled else { return }
            if !error.isCancellation { pageFailed = true }
        }
    }

    private func fetchProfiles(api: APIClient, query: String, after: String? = nil) async throws -> DiscoverSearchResponse {
        var queryItems = [URLQueryItem(name: "q", value: query)]
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            queryItems.append(URLQueryItem(name: "directory", value: "1"))
            if let after { queryItems.append(URLQueryItem(name: "after", value: after)) }
        }
        return try await api.get("/api/mobile/discover/search", queryItems: queryItems)
    }

    func loadFollows(api: APIClient) async {
        do {
            let response: FollowStateResponse = try await api.get("/api/mobile/follows")
            followedIds = Set(response.followedCreatorIds)
        } catch {
            if !error.isCancellation { self.error = error.localizedDescription }
        }
    }

    func follow(creatorId: String, api: APIClient) async -> Bool {
        let actionScope = api.accountScope
        struct Body: Encodable {
            let creatorId: String
        }

        if followedIds.contains(creatorId) {
            return true
        }

        followedIds.insert(creatorId)
        error = nil
        UBEYEFeedback.selection()

        do {
            let _: BasicOkResponse = try await api.post("/api/mobile/follows", body: Body(creatorId: creatorId))
            NotificationCenter.default.post(name: .followingQueueDidChange, object: nil)
            UBEYEFeedback.success()
            return true
        } catch {
            if !NetworkQualityMonitor.shared.isConnected {
                PendingSocialActionQueue.shared.enqueue(.follow, targetId: creatorId, accountScope: actionScope)
                return true
            }
            followedIds.remove(creatorId)
            self.error = error.localizedDescription
            UBEYEFeedback.error()
            return false
        }
    }
}

struct DiscoverCreator: Identifiable, Hashable {
    let id: String
    let name: String
    let handle: String
    let imageUrl: URL?
    let activeStoryId: String?
    let isFollowing: Bool

    var hasActiveStory: Bool {
        activeStoryId != nil
    }
}

private enum DiscoverDestination: Identifiable {
    case profile(DiscoverCreator)

    var id: String {
        switch self {
        case .profile(let creator):
            return "profile-\(creator.id)"
        }
    }
}

struct DiscoverView: View {
    @EnvironmentObject private var api: APIClient
    @Environment(\.isTabActive) private var isTabActive
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var refreshController = TabRefreshController()
    @EnvironmentObject private var mediaEngine: MediaEngine
    @Environment(\.dismiss) private var dismiss
    var searchFocusRequest = 0
    var embedsInNavigationStack = true
    var showsBackButton = false
    @StateObject private var store = DiscoverStore()
    @State private var destination: DiscoverDestination?
    @State private var selectedStory: StoryRoute?
    @State private var handledSearchFocusRequest = 0
    @State private var navigationPath = NavigationPath()
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        if embedsInNavigationStack {
            NavigationStack(path: $navigationPath) {
                content
            }
        } else {
            content
        }
    }

    private var content: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                    .id("discover-top")

                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(Color.ubeyeMuted)
                    TextField("Search users", text: $store.query)
                        .font(UBEYETypography.body)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isSearchFocused)
                        .onSubmit {
                            Task { await store.search(api: api) }
                        }

                    if !store.query.isEmpty {
                        Button {
                            store.query = ""
                            isSearchFocused = false
                            Task {
                                await store.search(api: api)
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 17, weight: .regular))
                                .foregroundStyle(Color.ubeyeMuted)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .background(Color.ubeyeSubtle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if let error = store.error {
                    InlineNotice(message: error, isError: true)
                }

                if store.isLoading && displayedCreators.isEmpty {
                    DiscoverSearchLoadingSkeleton()
                } else if displayedCreators.isEmpty {
                    EmptyStateView(
                        title: store.query.isEmpty ? "No accounts yet" : "No accounts found",
                        message: store.query.isEmpty
                            ? "Users with active profiles will appear here as the community grows."
                            : "Try another name or handle.",
                        systemImage: "person.crop.circle.badge.questionmark"
                    )
                } else {
                    DiscoverCreatorList(creators: displayedCreators, onProfile: { destination = .profile($0) }, onStory: openStory) {
                        if let cursor = store.nextCursor,
                           isTabActive, scenePhase == .active,
                           store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if store.pageFailed {
                                Button("Retry loading users") {
                                    Task { await store.loadMore(api: api, cursor: cursor) }
                                }
                                .buttonStyle(.bordered)
                            } else {
                                ProgressView("Loading more users")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .task(id: cursor) { await store.loadMore(api: api, cursor: cursor) }
                            }
                        }
                    }
                }
            }
            .padding(16)
            .padding(.bottom, 22)
        }
        .scrollIndicators(.hidden)
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .activeTabRefresh(refreshController) { _ in await store.loadFollows(api: api) }
        .task(id: "\(isTabActive && scenePhase == .active)|\(store.query)") {
            guard isTabActive, scenePhase == .active else { return }
            if !store.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await store.search(api: api)
        }
        .task(id: "\(isTabActive)|\(searchFocusRequest)") {
            guard isTabActive else { isSearchFocused = false; return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusSearchIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .followingQueueDidChange)) { _ in
            refreshController.request()
        }
        .onReceive(NotificationCenter.default.publisher(for: .appTabReselected)) { notification in
            guard notification.object as? String == AppTab.discover.rawValue else {
                return
            }

            navigationPath = NavigationPath()
            isSearchFocused = false
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                scrollProxy.scrollTo("discover-top", anchor: .top)
            }
        }
        .fullScreenCover(item: $selectedStory) { route in
            StoryStackViewer(route: route)
        }
        .fullScreenCover(item: $destination) { destination in
            switch destination {
            case .profile(let creator):
                DiscoverCreatorProfileView(
                    creator: creator,
                    isFollowing: store.followedIds.contains(creator.id),
                    onFollow: {
                        await store.follow(creatorId: creator.id, api: api)
                    }
                )
            }
        }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            if showsBackButton {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .regular))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .foregroundStyle(Color.ubeyeInk)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
            }

            Text("Discover")
                .font(UBEYETypography.title)
                .foregroundStyle(Color.ubeyeInk)

            Spacer()
            TopAvatarSpacer()
        }
    }

    private func focusSearchIfNeeded() {
        guard searchFocusRequest > handledSearchFocusRequest else {
            return
        }

        handledSearchFocusRequest = searchFocusRequest
        isSearchFocused = true
    }

    private var displayedCreators: [DiscoverCreator] {
        store.profiles.map { profile in
            DiscoverCreator(
                id: profile.id,
                name: profile.name,
                handle: profile.handle,
                imageUrl: profile.imageUrl,
                activeStoryId: profile.activeStoryId,
                isFollowing: store.followedIds.contains(profile.id)
            )
        }
    }

    private func openStory(_ storyId: String) {
        warmStory(storyId)
        selectedStory = StoryRoute(id: storyId, source: .discover)
    }

    private func warmStory(_ storyId: String) {
        mediaEngine.warmStoryOpen(storyId: storyId, adjacentIds: [], api: api)
    }
}

private struct DiscoverSearchLoadingSkeleton: View {
    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<4, id: \.self) { index in
                DiscoverCreatorRowLoadingSkeleton(showsActionPill: index.isMultiple(of: 2))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading users")
    }
}

private struct DiscoverCreatorRowLoadingSkeleton: View {
    var showsActionPill = false

    var body: some View {
        HStack(spacing: 12) {
            UBEYESkeletonCircle(size: 46)

            VStack(alignment: .leading, spacing: 8) {
                UBEYESkeletonLine(width: 128, height: 13)
                UBEYESkeletonLine(width: 86, height: 10)
            }

            Spacer(minLength: 12)

            if showsActionPill {
                UBEYESkeletonBlock(cornerRadius: 15)
                    .frame(width: 78, height: 30)
            }

            UBEYESkeletonLine(width: 10, height: 14)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 74)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.ubeyeDivider)
                .frame(height: 0.5)
                .padding(.leading, 70)
                .accessibilityHidden(true)
        }
    }
}

private struct DiscoverCreatorList<Footer: View>: View {
    let creators: [DiscoverCreator]
    let onProfile: (DiscoverCreator) -> Void
    let onStory: (String) -> Void
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        LazyVStack(spacing: 10) {
            ForEach(creators) { creator in
                DiscoverCreatorRow(creator: creator, onProfile: { onProfile(creator) }, onStory: onStory)
            }
            footer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct DiscoverCreatorRow: View {
    let creator: DiscoverCreator

    let onProfile: () -> Void
    let onStory: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let storyId = creator.activeStoryId {
                Button { onStory(storyId) } label: {
                    RemoteAvatar(url: creator.imageUrl, size: 46, name: creator.name)
                        .overlay(Circle().stroke(Color.ubeyeRed, lineWidth: 2).padding(-3))
                }
                .accessibilityLabel("Watch \(creator.name)’s story")
            }

            Button(action: onProfile) {
                HStack(spacing: 12) {
                    if !creator.hasActiveStory {
                        RemoteAvatar(url: creator.imageUrl, size: 46, name: creator.name)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(creator.name)
                            .font(UBEYETypography.rowTitle)
                            .foregroundStyle(Color.ubeyeInk)
                            .lineLimit(1)

                        Text("@\(creator.handle)")
                            .font(UBEYETypography.secondary)
                            .foregroundStyle(Color.ubeyeMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 12)

                    if creator.isFollowing {
                        Text("Following")
                            .font(UBEYETypography.caption)
                            .foregroundStyle(Color.ubeyeMuted)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 30)
                            .background(Color.ubeyeSubtle, in: Capsule())
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(Color.ubeyeMuted)
                }
                .frame(minHeight: 74)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 74)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.ubeyeDivider)
                .frame(height: 0.5)
                .padding(.leading, 70)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

struct DiscoverCreatorProfileView: View {
    @Environment(\.dismiss) private var dismiss
    private let name: String
    private let handle: String
    private let imageURL: URL?
    private let activeStoryID: String?
    private let creatorID: String?
    private let isFollowing: Bool
    private let onFollow: (() async -> Bool)?
    private var returningToAsk = false

    init(creator: DiscoverCreator, isFollowing: Bool, returningToAsk: Bool = false, onFollow: (() async -> Bool)?) {
        self.returningToAsk = returningToAsk
        name = creator.name
        handle = creator.handle
        imageURL = creator.imageUrl
        activeStoryID = creator.activeStoryId
        creatorID = creator.id
        self.isFollowing = isFollowing
        self.onFollow = onFollow
    }

    init(owner: MobileAccount, hasActiveStory: Bool) {
        name = owner.displayName
        handle = owner.handle
        imageURL = owner.avatarUrl
        activeStoryID = hasActiveStory ? "my-story" : nil
        creatorID = nil
        isFollowing = false
        onFollow = nil
    }

    @State private var askingHandle = false
    @State private var isSubmitting = false
    @State private var didFollow = false
    @State private var followFailed = false
    @State private var story: StoryRoute?

    private var following: Bool { isFollowing || didFollow }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 19))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close profile")
                Spacer()
                if let onFollow {
                    followButton(action: onFollow)
                }
            }
            .padding(.horizontal, UBEYEMetrics.screenInset)
            .padding(.top, 12)

            ScrollView {
                VStack(spacing: 16) {
                    if let activeStoryID {
                        Button {
                            story = StoryRoute(id: activeStoryID, source: creatorID == nil ? .ownStory : .discover)
                        } label: {
                            avatar.overlay(Circle().stroke(Color.ubeyeRed, lineWidth: 2).padding(-4))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Watch \(name)’s story")
                    } else {
                        avatar
                    }
                    VStack(spacing: 5) {
                        Text(name).font(UBEYETypography.title)
                        Text("@\(handle)")
                            .font(UBEYETypography.secondary)
                            .foregroundStyle(Color.ubeyeMuted)
                    }
                    .multilineTextAlignment(.center)

                    ProfileAskButton(handle: handle, isOwner: creatorID == nil) {
                        if returningToAsk { dismiss() } else { askingHandle = true }
                    }

                    if followFailed {
                        InlineNotice(message: "Couldn’t follow this account. Try again.", isError: true)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 8)
                .padding(.bottom, creatorID == nil ? 16 : 22)

                ProfileVideos(creatorID: creatorID)
            }
            .scrollIndicators(.hidden)
        }
        .foregroundStyle(Color.ubeyeInk)
        .ubeyeScreen()
        .fullScreenCover(isPresented: $askingHandle) {
            HandleWebWorkspace(asking: AskTarget(handle: handle, creatorID: creatorID ?? "self"))
        }
        .fullScreenCover(item: $story) { StoryStackViewer(route: $0) }
    }

    private func followButton(action: @escaping () async -> Bool) -> some View {
        Button {
            guard !following, !isSubmitting else { return }
            isSubmitting = true
            followFailed = false
            Task {
                didFollow = await action()
                followFailed = !didFollow
                isSubmitting = false
            }
        } label: {
            HStack(spacing: 6) {
                if isSubmitting {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: following ? "checkmark" : "plus")
                        .font(UBEYETypography.caption)
                        .accessibilityHidden(true)
                }
                Text(following ? "Following" : "Follow")
                    .font(UBEYETypography.button)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .foregroundStyle(following ? Color.ubeyeInk : .white)
            .background(following ? Color.ubeyeSubtle : Color.ubeyeInk, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(following || isSubmitting)
    }

    private var avatar: some View {
        RemoteAvatar(url: imageURL, size: 96, name: name)
            .overlay(Circle().stroke(Color.ubeyeDivider, lineWidth: 0.5))
    }
}

private struct ProfileAskButton: View {
    let handle: String
    let isOwner: Bool
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    private var detail: String {
        isOwner ? "Preview how AI answers about you" : "Your questions. Their answers."
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "sparkles")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(Color.ubeyeRed)
                        .frame(width: 40, height: 40)
                }

                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        Text("Ask @\(handle)").fixedSize()
                        Text("Ask a question")
                    }
                    .font(UBEYETypography.rowTitle)
                    Text(detail)
                        .font(UBEYETypography.smallButton)
                        .foregroundStyle(Color.ubeyeMuted)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.up.right")
                    .font(UBEYETypography.button)
            }
            .foregroundStyle(Color.ubeyeInk)
            .padding(.vertical, 13)
            .padding(.leading, 14)
            .padding(.trailing, 18)
            .background(Color.ubeyeSubtle, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ask @\(handle)")
        .accessibilityHint(Text(detail))
    }
}

#if DEBUG
#Preview("Ask on a public profile") {
    VStack(spacing: 20) {
        ProfileAskButton(handle: "bright", isOwner: false) {}
        ProfileAskButton(handle: "griffin", isOwner: true) {}
        ProfileAskButton(handle: "alongcreatorhandle", isOwner: false) {}
            .dynamicTypeSize(.accessibility2)
    }
    .padding(.horizontal, 28)
}
#endif

struct CreatorRow: View {
    let profile: FollowingProfile
    let isFollowing: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            RemoteAvatar(url: profile.imageUrl, size: 52, name: profile.name)

            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name)
                    .font(UBEYETypography.rowTitle)
                Text("@\(profile.handle)")
                    .font(UBEYETypography.secondary)
                    .foregroundStyle(Color.ubeyeMuted)
            }

            Spacer()

            Button(isFollowing ? "Following" : "Follow", action: action)
                .font(UBEYETypography.smallButton)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .foregroundStyle(isFollowing ? Color.ubeyeInk : .white)
                .background(isFollowing ? Color.ubeyeSubtle : Color.ubeyeRed)
                .clipShape(Capsule())
        }
        .foregroundStyle(Color.ubeyeInk)
        .padding(12)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.ubeyeDivider)
                .frame(height: 0.5)
                .padding(.leading, 76)
                .accessibilityHidden(true)
        }
    }
}
