import SwiftUI

@MainActor
final class CreatorStatsScreenStore: ObservableObject {
    @Published var stats: CreatorStatsResponse.Stats?
    @Published var isLoading = false
    @Published var error: String?

    func load(api: APIClient, queryItems: [URLQueryItem] = []) async {
        isLoading = true
        error = nil
        do {
            let response: CreatorStatsResponse = try await api.get("/api/mobile/creator/stats", queryItems: queryItems)
            stats = response.stats
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}

struct CreatorStatsDashboardView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = CreatorStatsScreenStore()
    @State private var range = "Week"
    @State private var startDate = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var endDate = Date()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ExpoScreenHeader(
                    eyebrow: "Creator",
                    title: "Stats",
                    subtitle: "@\(auth.account?.handle ?? DesignFixtures.accountHandle)",
                    avatarUrl: auth.account?.avatarUrl ?? DesignFixtures.accountAvatar,
                    avatarName: auth.account?.displayName ?? DesignFixtures.accountName,
                    onBack: { dismiss() }
                )

                ExpoSegmentedControl(items: ["Day", "Week", "Month", "All"], selected: $range)

                if range == "All" {
                    customDateRangeControls
                }

                if store.isLoading && store.stats == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else if let error = store.error, store.stats == nil {
                    EmptyStateView(title: "Stats unavailable", message: error, systemImage: "chart.bar.xaxis")
                        .padding(.vertical, 36)
                } else if let stats = store.stats {
                    statsContent(stats)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .task(id: statsLoadKey) {
            await store.load(api: api, queryItems: rangeQueryItems)
        }
        .refreshable {
            await store.load(api: api, queryItems: rangeQueryItems)
        }
    }

    private var twoColumns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    }

    private var customDateRangeControls: some View {
        VStack(spacing: 12) {
            DatePicker("Start", selection: $startDate, displayedComponents: .date)
            DatePicker("End", selection: $endDate, in: startDate..., displayedComponents: .date)
        }
        .font(UBEYETypography.body)
        .creatorSection()
    }

    private func statsContent(_ stats: CreatorStatsResponse.Stats) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: twoColumns, spacing: 10) {
                ExpoMetricCard(title: "Followers", value: formattedNumber(stats.followerCount), subtitle: "\(formattedNumber(stats.followingCount)) following", systemImage: "person.2")
                ExpoMetricCard(title: "Views", value: formattedNumber(stats.totalViews), subtitle: "\(formattedNumber(stats.uniqueViewers)) unique", systemImage: "eye")
                ExpoMetricCard(title: "Completion", value: "\(stats.completionRate)%", subtitle: "\(formattedNumber(stats.completedViews)) complete", systemImage: "chart.xyaxis.line")
                ExpoMetricCard(title: "Comments", value: formattedNumber(stats.comments), subtitle: "\(formattedNumber(stats.replies)) replies", systemImage: "ellipsis.message")
            }

            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Earnings and payouts")
                            .font(UBEYETypography.sectionTitle)
                            .foregroundStyle(Color.ubeyeMuted)
                            .accessibilityAddTraits(.isHeader)
                        Text("Story earnings by ledger status.")
                            .font(UBEYETypography.secondary)
                            .foregroundStyle(Color.ubeyeMuted)
                    }
                    Spacer()
                    if let nextAvailableAt = stats.earnings.nextAvailableAt {
                        Text("Available \(shortDate(nextAvailableAt))")
                            .font(UBEYETypography.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.ubeyeSubtle, in: Capsule())
                    }
                }

                LazyVGrid(columns: twoColumns, spacing: 12) {
                    ledgerMetric("Total earned", ubeyeCurrency(stats.earnings.totalCents), "All ledger entries", "wallet.pass")
                    ledgerMetric("Pending", ubeyeCurrency(stats.earnings.pendingCents), "Under review or clearing", "hourglass")
                    ledgerMetric("Available", ubeyeCurrency(stats.earnings.availableCents), "Ready for payout", "checkmark")
                    ledgerMetric("Paid out", ubeyeCurrency(stats.earnings.paidCents), "Settled to Stripe", "creditcard")
                }
            }
            .creatorSection()
        }
    }

    private func ledgerMetric(_ title: String, _ value: String, _ subtitle: String, _ icon: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
                Spacer()
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .regular))
                    .frame(width: 30, height: 30)
                    .foregroundStyle(Color.ubeyeMuted)
                    .background(Color.ubeyeSubtle, in: Circle())
            }
            Text(value)
                .font(UBEYETypography.metric)
                .minimumScaleFactor(0.62)
            Text(subtitle)
                .font(UBEYETypography.caption)
                .foregroundStyle(Color.ubeyeMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
    }

    private var rangeQueryItems: [URLQueryItem] {
        let calendar = Calendar.current
        let now = Date()
        let from: Date
        let to: Date

        switch range {
        case "Day":
            from = calendar.startOfDay(for: now)
            to = now
        case "Week":
            from = calendar.date(byAdding: .day, value: -7, to: now) ?? now
            to = now
        case "Month":
            from = calendar.date(byAdding: .month, value: -1, to: now) ?? now
            to = now
        default:
            from = calendar.startOfDay(for: startDate)
            to = calendar.date(bySettingHour: 23, minute: 59, second: 59, of: endDate) ?? endDate
        }

        return [
            URLQueryItem(name: "from", value: ISO8601DateFormatter.ubeyeInternet.string(from: from)),
            URLQueryItem(name: "to", value: ISO8601DateFormatter.ubeyeInternet.string(from: to))
        ]
    }

    private var statsLoadKey: String {
        "\(range)-\(startDate.timeIntervalSince1970)-\(endDate.timeIntervalSince1970)"
    }

    private func formattedNumber(_ value: Int) -> String {
        value.formatted(.number)
    }

    private func shortDate(_ value: String) -> String {
        guard let date = ISO8601DateFormatter.ubeyeInternet.date(from: value) else {
            return value
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct EarningsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = CreatorStatsScreenStore()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ExpoScreenHeader(
                    eyebrow: "Creator",
                    title: "Earnings",
                    subtitle: "@\(auth.account?.handle ?? DesignFixtures.accountHandle)",
                    avatarUrl: auth.account?.avatarUrl ?? DesignFixtures.accountAvatar,
                    avatarName: auth.account?.displayName ?? DesignFixtures.accountName,
                    onBack: { dismiss() }
                )

                if store.isLoading && store.stats == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else if let error = store.error, store.stats == nil {
                    EmptyStateView(title: "Earnings unavailable", message: error, systemImage: "wallet.pass")
                        .padding(.vertical, 36)
                } else if let stats = store.stats {
                    earningsContent(stats)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .task {
            await store.load(api: api)
        }
        .refreshable {
            await store.load(api: api)
        }
    }

    private var twoColumns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    }

    private func earningsContent(_ stats: CreatorStatsResponse.Stats) -> some View {
        let headerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))

        return VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: twoColumns, spacing: 10) {
                ExpoMetricCard(title: "Available", value: ubeyeCurrency(stats.earnings.availableCents))
                ExpoMetricCard(title: "Pending", value: ubeyeCurrency(stats.earnings.pendingCents))
                ExpoMetricCard(title: "Paid", value: ubeyeCurrency(stats.earnings.paidCents))
                ExpoMetricCard(title: "Reversed", value: ubeyeCurrency(stats.earnings.reversedCents))
            }

            VStack(alignment: .leading, spacing: 0) {
                headerLayout {
                    Text("Story ledger")
                        .font(UBEYETypography.sectionTitle)
                        .foregroundStyle(Color.ubeyeMuted)
                        .accessibilityAddTraits(.isHeader)
                    if !dynamicTypeSize.isAccessibilitySize {
                        Spacer()
                    }
                    Text("\(ubeyeCurrency(stats.earnings.totalCents)) lifetime")
                        .font(UBEYETypography.caption)
                        .foregroundStyle(Color.ubeyeMuted)
                }
                .padding(.bottom, 10)
                Rectangle().fill(Color.ubeyeDivider).frame(height: 0.5)

                if stats.stories.isEmpty {
                    EmptyStateView(
                        title: "No story earnings",
                        message: "Story-level earnings appear here after posts receive eligible activity.",
                        systemImage: "wallet.pass"
                    )
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    ForEach(stats.stories) { story in
                        earningsStoryRow(story)
                        if story.id != stats.stories.last?.id {
                            Rectangle().fill(Color.ubeyeDivider).frame(height: 0.5)
                                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 68)
                        }
                    }
                }
            }
            .creatorSection()
        }
    }

    private func earningsStoryRow(_ story: CreatorStatsResponse.Stats.Story) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 14))

        return layout {
            ExpoStoryImage(url: StoryMediaURLPolicy.thumbnail(story.thumbnailUrl ?? story.mediaUrl))
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 5) {
                Text(storyTitle(story))
                    .font(UBEYETypography.rowTitle)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(formattedStoryDate(story.createdAt)) · \(story.views.formatted(.number)) views")
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
            }

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer()
            }

            VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 5) {
                Text(ubeyeCurrency(story.earningsCents))
                    .font(UBEYETypography.rowTitle)
                Text("\(ubeyeCurrency(story.paidEarningsCents)) paid")
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 16)
    }

    private func storyTitle(_ story: CreatorStatsResponse.Stats.Story) -> String {
        let trimmed = (story.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Story post" : trimmed
    }

    private func formattedStoryDate(_ value: String) -> String {
        guard let date = ISO8601DateFormatter.ubeyeInternet.date(from: value) else {
            return value
        }

        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct PayoutsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = PayoutsStore()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ExpoScreenHeader(
                    eyebrow: "Creator",
                    title: "Payouts",
                    subtitle: "@\(auth.account?.handle ?? DesignFixtures.accountHandle)",
                    avatarUrl: auth.account?.avatarUrl ?? DesignFixtures.accountAvatar,
                    avatarName: auth.account?.displayName ?? DesignFixtures.accountName,
                    onBack: { dismiss() }
                )

                if store.isLoading && store.stripe == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else if let error = store.error, store.stripe == nil {
                    EmptyStateView(title: "Payouts unavailable", message: error, systemImage: "creditcard")
                        .padding(.vertical, 36)
                } else if let stripe = store.stripe {
                    payoutsContent(stripe)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .task {
            await store.load(api: api)
        }
        .refreshable {
            await store.load(api: api)
        }
    }

    private var twoColumns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    }

    private func payoutsContent(_ stripe: StripeConnectStatusResponse) -> some View {
        let earnings = stripe.earnings
        let status = stripe.status
        let hasConnectedAccount = status?.connected == true

        return VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Payout account")
                        .font(UBEYETypography.caption)
                        .foregroundStyle(Color.ubeyeMuted)
                    Text(hasConnectedAccount ? "Connected" : "Set up on web")
                        .font(UBEYETypography.metric)
                    Text("Manage Stripe payout setup from ubeye.ai/creator/payouts on desktop.")
                        .font(UBEYETypography.secondary)
                        .foregroundStyle(Color.ubeyeMuted)
                }
                Spacer()
                Circle()
                    .fill(Color.ubeyeYellow)
                    .frame(width: 24, height: 24)
            }
            .creatorSection()

            LazyVGrid(columns: twoColumns, spacing: 10) {
                ExpoMetricCard(title: "Available", value: ubeyeCurrency(earnings?.availableCents))
                ExpoMetricCard(title: "Pending", value: ubeyeCurrency(earnings?.pendingCents))
                ExpoMetricCard(title: "Paid", value: ubeyeCurrency(earnings?.paidCents))
                ExpoMetricCard(title: "Reversed", value: ubeyeCurrency(earnings?.reversedCents))
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Payout setup is managed on web.", systemImage: "desktopcomputer")
                    .font(UBEYETypography.rowTitle)
                Text(hasConnectedAccount ? "Your connected account status is saved. UBEYE reviews approved earnings before settlement." : "Go to ubeye.ai/creator/payouts on desktop to connect Stripe.")
                    .font(UBEYETypography.secondary)
                    .foregroundStyle(Color.ubeyeMuted)
            }
            .creatorSection()
        }
    }
}

@MainActor
private final class PayoutsStore: ObservableObject {
    @Published var stripe: StripeConnectStatusResponse?
    @Published var isLoading = false
    @Published var error: String?

    func load(api: APIClient) async {
        isLoading = true
        error = nil
        do {
            stripe = try await api.get(
                "/api/mobile/stripe/connect/status"
            )
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}

struct FollowersView: View {
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = FollowersStore()
    @State private var selected = "Followers"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ExpoScreenHeader(
                    eyebrow: "Audience",
                    title: "Followers",
                    subtitle: "\(store.followers.count) followers · \(store.following.count) following",
                    onBack: { dismiss() }
                )

                ExpoSegmentedControl(items: ["Followers", "Following"], selected: $selected)

                if store.isLoading && store.followers.isEmpty && store.following.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else if let error = store.error {
                    EmptyStateView(title: "Followers unavailable", message: error, systemImage: "person.2")
                        .padding(.vertical, 36)
                } else if displayedProfiles.isEmpty {
                    EmptyStateView(
                        title: selected == "Followers" ? "No followers yet" : "Not following anyone yet",
                        message: selected == "Followers" ? "Followers will appear here." : "Creators you follow will appear here.",
                        systemImage: "person.2"
                    )
                    .padding(.vertical, 36)
                } else {
                    VStack(spacing: 0) {
                        ForEach(displayedProfiles) { profile in
                            followerRow(profile)
                            if profile.id != displayedProfiles.last?.id {
                                Rectangle().fill(Color.ubeyeDivider).frame(height: 0.5).padding(.leading, 60)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .task {
            await store.load(api: api)
        }
        .refreshable {
            await store.load(api: api)
        }
    }

    private var displayedProfiles: [FollowingProfile] {
        selected == "Followers" ? store.followers : store.following
    }

    private func followerRow(_ profile: FollowingProfile) -> some View {
        HStack(spacing: 12) {
            RemoteAvatar(url: profile.imageUrl, size: 48, name: profile.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name)
                    .font(UBEYETypography.rowTitle)
                Text("@\(profile.handle)")
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
            }
            Spacer()
            Text(selected == "Followers" ? "Follower" : "Following")
                .font(UBEYETypography.caption)
                .foregroundStyle(Color.ubeyeMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
    }
}

@MainActor
private final class FollowersStore: ObservableObject {
    @Published var followers: [FollowingProfile] = []
    @Published var following: [FollowingProfile] = []
    @Published var isLoading = false
    @Published var error: String?

    func load(api: APIClient) async {
        isLoading = true
        error = nil
        do {
            let response: FollowProfilesResponse = try await api.get("/api/mobile/follows/profiles")
            followers = response.followers
            following = response.following
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}

@MainActor
final class MyStoryStatsStore: ObservableObject {
    @Published var stats: CreatorStatsResponse.Stats?
    @Published var isLoading = false
    @Published var error: String?

    func load(api: APIClient) async {
        isLoading = true
        error = nil
        do {
            let response: CreatorStatsResponse = try await api.get(
                "/api/mobile/creator/stats",
                queryItems: [
                    URLQueryItem(name: "stories", value: "active"),
                    URLQueryItem(name: "includeStoryComments", value: "true")
                ]
            )
            stats = response.stats
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}

struct MyStoryStatsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = MyStoryStatsStore()
    @State private var selectedIndex = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ExpoScreenHeader(
                    eyebrow: "Creator",
                    title: "My Story Stats",
                    subtitle: "@\(auth.account?.handle ?? DesignFixtures.accountHandle)",
                    avatarUrl: auth.account?.avatarUrl ?? DesignFixtures.accountAvatar,
                    avatarName: auth.account?.displayName ?? DesignFixtures.accountName,
                    onBack: { dismiss() }
                )

                if store.isLoading && store.stats == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else if let error = store.error, store.stats == nil {
                    EmptyStateView(title: "Story stats unavailable", message: error, systemImage: "chart.bar.xaxis")
                        .padding(.vertical, 36)
                } else if let stats = store.stats, stats.stories.isEmpty {
                    EmptyStateView(
                        title: "No active stories",
                        message: "Post a story and this screen will show active story views, completion, replies, comments, and earnings.",
                        systemImage: "photo.stack"
                    )
                    .padding(.vertical, 36)
                } else if let stats = store.stats {
                    selectedStoryContent(stats)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .task {
            await store.load(api: api)
            selectNewestStory()
        }
        .refreshable {
            await store.load(api: api)
            selectNewestStory()
        }
    }

    private func selectedStoryContent(_ stats: CreatorStatsResponse.Stats) -> some View {
        let stories = orderedStories(stats)
        let selectedStory = stories[min(selectedIndex, max(stories.count - 1, 0))]

        return VStack(alignment: .leading, spacing: 18) {
            storyCarousel(stories)
            storyPager(stories)
            storySummary(story: selectedStory, stats: stats)
            individualStats(story: selectedStory)
            storyComments(story: selectedStory)
        }
    }

    private func storyCarousel(_ stories: [CreatorStatsResponse.Stats.Story]) -> some View {
        ZStack {
            if selectedIndex > 0 {
                MyStoryStatsSidePreview(story: stories[selectedIndex - 1], side: .left)
            }

            if selectedIndex < stories.count - 1 {
                MyStoryStatsSidePreview(story: stories[selectedIndex + 1], side: .right)
            }

            TabView(selection: $selectedIndex) {
                ForEach(Array(stories.enumerated()), id: \.element.id) { index, story in
                    MyStoryStatsMediaCard(story: story, isActive: index == selectedIndex)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .animation(.easeInOut(duration: 0.2), value: selectedIndex)
            .frame(height: 526)
            .padding(.horizontal, 28)
        }
        .frame(height: 526)
        .clipped()
    }

    private func storyPager(_ stories: [CreatorStatsResponse.Stats.Story]) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))

        return layout {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    selectedIndex = max(0, selectedIndex - 1)
                }
            } label: {
                Label("Previous", systemImage: "chevron.left")
                    .font(UBEYETypography.button)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minWidth: 88, maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 46)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.ubeyeDivider, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .disabled(selectedIndex == 0)
            .opacity(selectedIndex == 0 ? 0.45 : 1)

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer()
            }

            VStack(spacing: 2) {
                Text("\(selectedIndex + 1)/\(stories.count)")
                    .font(UBEYETypography.rowTitle)
                    .foregroundStyle(Color.ubeyeInk)
                Text("Swipe")
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
            }

            if !dynamicTypeSize.isAccessibilitySize {
                Spacer()
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    selectedIndex = min(stories.count - 1, selectedIndex + 1)
                }
            } label: {
                Label("Next", systemImage: "chevron.right")
                    .font(UBEYETypography.button)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minWidth: 88, maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 46)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.ubeyeDivider, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .disabled(selectedIndex == stories.count - 1)
            .opacity(selectedIndex == stories.count - 1 ? 0.45 : 1)
        }
    }

    private func storySummary(story: CreatorStatsResponse.Stats.Story, stats: CreatorStatsResponse.Stats) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(spacing: 10))

        return layout {
            summaryPill(title: "Stories", value: "\(stats.totalStories)")
            summaryPill(title: "Live", value: "\(stats.liveStories)")
            summaryPill(title: "All views", value: abbreviatedNumber(stats.totalViews))
        }
        .padding(.vertical, 12)
    }

    private func summaryPill(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(UBEYETypography.caption)
                .foregroundStyle(Color.ubeyeMuted)
            Text(value)
                .font(UBEYETypography.rowTitle)
                .foregroundStyle(Color.ubeyeInk)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func individualStats(story: CreatorStatsResponse.Stats.Story) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Individual stats")
                        .font(UBEYETypography.sectionTitle)
                        .foregroundStyle(Color.ubeyeMuted)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(story.status.lowercased()) · \(formattedStoryDate(story.createdAt))")
                        .font(UBEYETypography.secondary)
                        .foregroundStyle(Color.ubeyeMuted)
                }
                Spacer()
                Text(story.assetKind.rawValue.capitalized)
                    .font(UBEYETypography.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .foregroundStyle(Color.ubeyeMuted)
                    .background(Color.ubeyeSubtle, in: Capsule())
            }

            LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                ExpoMetricCard(
                    title: "Views",
                    value: formattedNumber(story.views),
                    subtitle: "\(formattedNumber(story.uniqueViewers)) unique",
                    systemImage: "eye",
                    background: Color.ubeyeSubtle
                )
                ExpoMetricCard(
                    title: "Completion",
                    value: "\(story.completionRate)%",
                    subtitle: "\(formattedNumber(story.completedViews)) complete",
                    systemImage: "chart.xyaxis.line",
                    background: Color.ubeyeSubtle
                )
                ExpoMetricCard(
                    title: "Replies",
                    value: formattedNumber(story.replies),
                    subtitle: "\(formattedNumber(story.comments)) comments",
                    systemImage: "ellipsis.message",
                    background: Color.ubeyeSubtle
                )
                ExpoMetricCard(
                    title: "Earned",
                    value: ubeyeCurrency(story.earningsCents),
                    subtitle: "\(ubeyeCurrency(story.paidEarningsCents)) paid",
                    systemImage: "dollarsign",
                    background: Color.ubeyeSubtle
                )
                ExpoMetricCard(
                    title: "Avg watch",
                    value: "\(story.averageViewedSeconds.formatted(.number.precision(.fractionLength(1))))s",
                    subtitle: "per view",
                    systemImage: "timer",
                    background: Color.ubeyeSubtle
                )
                ExpoMetricCard(
                    title: "Pending",
                    value: ubeyeCurrency(story.pendingEarningsCents),
                    subtitle: "earnings review",
                    systemImage: "hourglass",
                    background: Color.ubeyeSubtle
                )
            }
        }
        .creatorSection()
    }

    private func storyComments(story: CreatorStatsResponse.Stats.Story) -> some View {
        let comments = story.commentItems
        let commentCount = max(story.comments + story.replies, comments.count)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Story comments")
                    .font(UBEYETypography.sectionTitle)
                    .foregroundStyle(Color.ubeyeMuted)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(formattedNumber(commentCount))
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.ubeyeSubtle, in: Capsule())
            }

            if comments.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 18, weight: .regular))
                        .frame(width: 34, height: 34)
                        .foregroundStyle(Color.ubeyeMuted)
                        .background(Color.ubeyeSubtle, in: Circle())

                    VStack(alignment: .leading, spacing: 3) {
                        Text("No comments yet")
                            .font(UBEYETypography.rowTitle)
                            .foregroundStyle(Color.ubeyeInk)
                        Text("Comments for this story will appear here.")
                            .font(UBEYETypography.caption)
                            .foregroundStyle(Color.ubeyeMuted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
            } else {
                VStack(spacing: 0) {
                    ForEach(comments) { comment in
                        MyStoryStatsCommentRow(comment: comment)
                        if comment.id != comments.last?.id {
                            Rectangle()
                                .fill(Color.ubeyeDivider)
                                .frame(height: 0.5)
                                .padding(.leading, 50)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .creatorSection()
    }

    private func formattedStoryDate(_ value: String) -> String {
        guard let date = ISO8601DateFormatter.ubeyeInternet.date(from: value) else {
            return value
        }

        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private func formattedNumber(_ value: Int) -> String {
        value.formatted(.number)
    }

    private func abbreviatedNumber(_ value: Int) -> String {
        value.formatted(.number.notation(.compactName))
    }

    private func orderedStories(_ stats: CreatorStatsResponse.Stats) -> [CreatorStatsResponse.Stats.Story] {
        stats.stories.sorted { left, right in
            storyDate(left) < storyDate(right)
        }
    }

    private func storyDate(_ story: CreatorStatsResponse.Stats.Story) -> Date {
        ISO8601DateFormatter.ubeyeInternet.date(from: story.createdAt) ?? .distantPast
    }

    private func selectNewestStory() {
        guard let stats = store.stats else {
            return
        }

        selectedIndex = max(orderedStories(stats).count - 1, 0)
    }
}

private struct MyStoryStatsMediaCard: View {
    let story: CreatorStatsResponse.Stats.Story
    var isActive = true

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black.opacity(0.92)

            MyStoryStatsMedia(story: story)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            LinearGradient(
                colors: [.clear, .black.opacity(0.78)],
                startPoint: .center,
                endPoint: .bottom
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            statusBadge
                .position(x: 56, y: 34)

            if story.assetKind == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 22, weight: .medium))
                    .frame(width: 58, height: 58)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.32), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 1))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(storyTitle)
                    .font(UBEYETypography.title)
                    .lineLimit(2)
                    .minimumScaleFactor(0.82)
                Text(formattedDate)
                    .font(UBEYETypography.rowTitle)
            }
            .foregroundStyle(.white)
            .padding(24)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 506)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.white.opacity(0.86), lineWidth: 1.5)
        )
        .shadow(color: .black.opacity(isActive ? 0.10 : 0.05), radius: isActive ? 12 : 6, x: 0, y: isActive ? 6 : 3)
        .padding(.vertical, 10)
    }

    private var statusBadge: some View {
        Text(story.status.capitalized)
            .font(UBEYETypography.caption)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundStyle(.white)
            .background(.black.opacity(0.34), in: Capsule())
    }

    private var storyTitle: String {
        let trimmed = (story.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Story post" : trimmed
    }

    private var formattedDate: String {
        guard let date = ISO8601DateFormatter.ubeyeInternet.date(from: story.createdAt) else {
            return story.createdAt
        }

        return date.formatted(.dateTime.month(.wide).day().hour().minute())
    }
}

private struct MyStoryStatsMedia: View {
    let story: CreatorStatsResponse.Stats.Story

    var body: some View {
        CachedAsyncImage(url: story.assetKind == .video ? story.thumbnailUrl ?? story.mediaUrl : story.mediaUrl) { image in
            image
                .resizable()
                .scaledToFit()
        } placeholder: {
            LinearGradient(
                colors: [Color.ubeyeSubtle, Color.ubeyeMuted.opacity(0.22)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MyStoryStatsSidePreview: View {
    enum Side {
        case left
        case right
    }

    let story: CreatorStatsResponse.Stats.Story
    let side: Side

    var body: some View {
        ZStack {
            MyStoryStatsMedia(story: story)
            LinearGradient(
                colors: [.black.opacity(0.32), .black.opacity(0.12)],
                startPoint: side == .left ? .leading : .trailing,
                endPoint: side == .left ? .trailing : .leading
            )
        }
        .frame(width: 118, height: 472)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.white.opacity(0.7), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 8, x: 0, y: 4)
        .scaleEffect(0.94)
        .opacity(0.78)
        .offset(x: side == .left ? -164 : 164, y: 8)
    }
}

private struct MyStoryStatsCommentRow: View {
    let comment: CreatorStatsResponse.Stats.Story.Comment

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RemoteAvatar(url: comment.actor.imageUrl, size: 38, name: comment.actor.name)

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(comment.actor.name)
                        .font(UBEYETypography.rowTitle)
                        .foregroundStyle(Color.ubeyeInk)
                        .lineLimit(1)
                    Text("@\(comment.actor.handle)")
                        .font(UBEYETypography.caption)
                        .foregroundStyle(Color.ubeyeMuted)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(myStoryStatsCommentTime(comment.createdAt))
                        .font(UBEYETypography.caption)
                        .foregroundStyle(Color.ubeyeMuted)
                        .lineLimit(1)
                }

                Text(commentText)
                    .font(UBEYETypography.secondary)
                    .foregroundStyle(Color.ubeyeInk)
                    .fixedSize(horizontal: false, vertical: true)

                if let mediaUrl = comment.mediaThumbnailUrl ?? comment.mediaUrl {
                    CachedAsyncImage(url: mediaUrl) { image in
                        image
                            .resizable()
                            .scaledToFill()
                    } placeholder: {
                        Color.ubeyeSubtle
                    }
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .padding(.vertical, 12)
    }

    private var commentText: String {
        let trimmed = comment.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return trimmed.isEmpty ? "Comment" : trimmed
    }
}

private func myStoryStatsCommentTime(_ value: String) -> String {
    guard let date = ISO8601DateFormatter.ubeyeInternet.date(from: value) else {
        return value
    }

    return date.formatted(.dateTime.hour().minute())
}

private extension ISO8601DateFormatter {
    static let ubeyeInternet: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

struct CreatorDetailUnavailableView: View {
    @Environment(\.dismiss) private var dismiss
    let creator: FixtureCreator

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 18, weight: .regular))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white)
                        .background(Color.black.opacity(0.25), in: Circle())
                }
                .buttonStyle(.plain)

                Spacer()

                Image(systemName: "bell")
                    .font(.system(size: 18, weight: .regular))
                    .frame(width: 44, height: 44)
                    .background(Color.black.opacity(0.25), in: Circle())
                Image(systemName: "arrowshape.turn.up.right")
                    .font(.system(size: 18, weight: .regular))
                    .frame(width: 44, height: 44)
                    .background(Color.black.opacity(0.25), in: Circle())
                Image(systemName: "ellipsis")
                    .font(.system(size: 18, weight: .regular))
                    .frame(width: 44, height: 44)
                    .background(Color.black.opacity(0.25), in: Circle())
            }
            .padding(16)
            .padding(.top, 8)

            Spacer()
            Text("Creator unavailable")
                .font(UBEYETypography.title)
            Spacer()
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.ubeyeNavy.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

private extension View {
    func creatorSection() -> some View {
        padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.ubeyeDivider)
                    .frame(height: 0.5)
                    .accessibilityHidden(true)
            }
    }
}
