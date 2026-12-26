import PhotosUI
import SwiftUI
import UIKit

@MainActor
final class ProfileStore: ObservableObject {
    @Published var stats: CreatorStatsResponse?
    @Published var stripe: StripeConnectStatusResponse?
    @Published var error: String?

    func load(api: APIClient) async {
        do {
            async let statsResponse: CreatorStatsResponse = api.get("/api/mobile/creator/stats")
            async let stripeResponse: StripeConnectStatusResponse = api.get(
                "/api/mobile/stripe/connect/status"
            )
            stats = try await statsResponse
            stripe = try await stripeResponse
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct ProfileView: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var push: PushNotificationStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = ProfileStore()
    @State private var avatarPickerItem: PhotosPickerItem?
    @State private var isShowingAvatarPicker = false
    @State private var isUploadingAvatar = false
    @State private var isShowingDeleteConfirmation = false
    @State private var activeCover: ProfileCover?
    @State private var activeSheet: ProfileSheet?
    @State private var showingStats = false
    @State private var showingEarnings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    profileSheetHeader
                    profileHeader

                    if let error = store.error {
                        InlineNotice(message: error, isError: true)
                    }

                    accountActions
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .toolbar(.hidden, for: .navigationBar)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.ubeyePanel.ignoresSafeArea())
            .foregroundStyle(Color.ubeyeInk)
            .task {
                await api.refreshMediaConfigIfNeeded(force: true)
                await auth.refreshAccount(api: api)
                await store.load(api: api)
            }
            .refreshable {
                await api.refreshMediaConfigIfNeeded(force: true)
                await auth.refreshAccount(api: api)
                await store.load(api: api)
            }
            .onChange(of: avatarPickerItem) { _, item in
                Task { await uploadAvatar(item) }
            }
        }
        .photosPicker(isPresented: $isShowingAvatarPicker, selection: $avatarPickerItem, matching: .images)
        .alert(
            "Delete this account?",
            isPresented: $isShowingDeleteConfirmation,
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Delete account", role: .destructive) {
                Task { await deleteAccount() }
            }
        } message: {
            Text("This deletes your account and personal profile data from UBEYE. Some records may be retained where required for security, legal, fraud prevention, payment, tax, or accounting reasons.")
        }
        .fullScreenCover(item: $activeCover) { destination in
            switch destination {
            case .myHandle:
                HandleWorkspace()
            case .publicProfile:
                if let account = auth.account {
                    DiscoverCreatorProfileView(owner: account, hasActiveStory: hasActiveStory)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .adjustAvatar:
                AvatarRepositionSheet(
                    currentAvatarUrl: auth.account?.avatarUrl,
                    displayName: auth.account?.displayName ?? DesignFixtures.accountName,
                    onSaved: applyAvatarResponse
                )
                .environmentObject(api)
            }
        }
    }

    private var profileSheetHeader: some View {
        HStack {
            Text("Account")
                .font(UBEYETypography.title)
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(Color.ubeyeInk)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close account")
        }
    }

    private var profileHeader: some View {
        let account = auth.account
        let photoChangesAvailable = MediaControlConfig.shared.profilePhotoUploadsAvailable
        let existingPhotoUnavailable = !MediaControlConfig.shared.blobUploadsAvailable &&
            (account?.avatarUrl?.path.hasPrefix("/api/profile-avatar-media/avatars/") == true ||
             account?.avatarUrl?.host?.hasSuffix(".blob.vercel-storage.com") == true)
        let photoAdjustmentsAvailable = photoChangesAvailable && !existingPhotoUnavailable &&
            account?.avatarUrl != nil

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Menu {
                    Button("Choose photo", systemImage: "photo") {
                        isShowingAvatarPicker = true
                    }
                    Button("Adjust photo", systemImage: "crop") {
                        activeSheet = .adjustAvatar
                    }
                    .disabled(!photoAdjustmentsAvailable)
                } label: {
                    RemoteAvatar(url: account?.avatarUrl, size: 64, name: account?.displayName ?? DesignFixtures.accountName)
                        .overlay(alignment: .bottomTrailing) {
                            if photoChangesAvailable {
                                Group {
                                    if isUploadingAvatar {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "camera.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color.ubeyeInk)
                                    }
                                }
                                .frame(width: 26, height: 26)
                                .background(Color.ubeyeSubtle, in: Circle())
                                .overlay(Circle().stroke(Color.ubeyePanel, lineWidth: 2))
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isUploadingAvatar ? "Updating photo…" : "Edit photo")
                .disabled(isUploadingAvatar || !photoChangesAvailable)

                VStack(alignment: .leading, spacing: 3) {
                    Text(account?.displayName ?? DesignFixtures.accountName)
                        .font(UBEYETypography.title)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("@\(account?.handle ?? DesignFixtures.accountHandle)")
                        .font(UBEYETypography.secondary)
                        .foregroundStyle(Color.ubeyeMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !photoChangesAvailable {
                InlineNotice(
                    message: "Profile photo changes are temporarily unavailable. Please try again later.",
                    isError: true
                )
            } else if existingPhotoUnavailable {
                InlineNotice(
                    message: "Your previous photo is temporarily unavailable. Upload a new photo to restore your profile picture.",
                    isError: true
                )
            }
        }
        .padding(.bottom, 4)
    }

    private var accountActions: some View {
        VStack(spacing: 0) {
            Button { activeCover = .myHandle } label: {
                AccountRow(icon: "sparkles", title: "My Handle")
            }
            Button { activeCover = .publicProfile } label: {
                AccountRow(icon: "person.crop.circle", title: "Profile & videos")
            }
            .accessibilityHint("View your public profile and upload videos")
            NavigationLink(destination: FollowersView()) {
                AccountRow(icon: "person.2", title: "Followers", subtitle: followerSummary)
            }

            Button { showingStats.toggle() } label: {
                AccountRow(icon: "chart.bar", title: "Stats", expanded: showingStats)
            }
            .accessibilityValue(showingStats ? "Expanded" : "Collapsed")
            if showingStats {
                VStack(spacing: 0) {
                    NavigationLink(destination: CreatorStatsDashboardView()) {
                        AccountRow(icon: "chart.bar.xaxis", title: "Creator stats")
                    }
                    NavigationLink(destination: MyStoryStatsView()) {
                        AccountRow(icon: "photo.stack", title: "Story stats")
                    }
                }
                .padding(.leading, 40)
            }

            Button { showingEarnings.toggle() } label: {
                AccountRow(icon: "wallet.pass", title: "Earnings", subtitle: availableBalanceSummary, expanded: showingEarnings)
            }
            .accessibilityValue(showingEarnings ? "Expanded" : "Collapsed")
            if showingEarnings {
                VStack(spacing: 0) {
                    NavigationLink(destination: EarningsView()) {
                        AccountRow(icon: "list.bullet.rectangle", title: "Balance & activity")
                    }
                    NavigationLink(destination: PayoutsView()) {
                        AccountRow(icon: "creditcard", title: "Payouts", subtitle: paidBalanceSummary)
                    }
                }
                .padding(.leading, 40)
            }

            NavigationLink(destination: accountSettings) {
                AccountRow(icon: "gearshape", title: "Settings", showsDivider: false)
            }
        }
        .buttonStyle(.plain)
    }

    private var privacyAndSafety: some View {
        AccountDetailPage(title: "Privacy & safety", backLabel: "Back to settings") {
            AccountSection(title: "Privacy") {
                NavigationLink(destination: BlockedAccountsView()) {
                    AccountRow(icon: "person.crop.circle.badge.xmark", title: "Blocked accounts")
                }
                Link(destination: LegalDocuments.privacyPolicyURL) {
                    AccountRow(icon: "hand.raised", title: "Privacy Policy")
                }
                Link(destination: LegalDocuments.communityGuidelinesURL) {
                    AccountRow(icon: "person.2.badge.gearshape", title: "Community Guidelines", showsDivider: false)
                }
            }
        }
    }

    private var accountSettings: some View {
        AccountDetailPage(title: "Settings") {
            if let error = store.error {
                InlineNotice(message: error, isError: true)
            }

            AccountSection(title: "Preferences") {
                NavigationLink(destination: NotificationSettingsView()) {
                    AccountRow(icon: "bell", title: "Notifications", subtitle: push.isRegistered ? nil : push.lastError)
                }
                .accessibilityHint(notificationSubtitle)
                NavigationLink(destination: privacyAndSafety) {
                    AccountRow(icon: "checkmark.shield", title: "Privacy & safety", showsDivider: false)
                }
            }

            AccountSection(title: "Help & information") {
                Link(destination: supportURL) {
                    AccountRow(icon: "envelope", title: "Contact support", subtitle: "griffin@ubeye.ai")
                }
                Link(destination: LegalDocuments.termsURL) {
                    AccountRow(icon: "doc.text", title: "Terms of Service", showsDivider: false)
                }
            }

            AccountSection(title: "Account") {
                Button {
                    auth.signOut(api: api)
                } label: {
                    AccountRow(icon: "rectangle.portrait.and.arrow.right", title: "Sign out")
                }
                Button {
                    isShowingDeleteConfirmation = true
                } label: {
                    AccountRow(icon: "trash", title: "Delete account", subtitle: "Permanently remove this account", tint: .ubeyeRed, showsDivider: false)
                }
            }
        }
    }

    private var supportURL: URL {
        URL(string: "mailto:griffin@ubeye.ai?subject=UBEYE%20Support") ?? URL(string: "mailto:griffin@ubeye.ai")!
    }

    private var notificationSubtitle: String {
        if push.isRegistered {
            return "Choose story, reply, and follower alerts"
        }

        return push.lastError ?? "Enable and choose alert types"
    }

    private var hasActiveStory: Bool {
        store.stats?.stats.stories.contains { story in
            guard story.status == "live",
                  let expiry = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(story.expiresAt)
            else { return false }
            return expiry > .now
        } ?? false
    }

    private var followerSummary: String? {
        guard let stats = store.stats?.stats else { return nil }
        return "\(stats.followerCount.formatted()) followers · \(stats.followingCount.formatted()) following"
    }

    private var availableBalanceSummary: String? {
        guard let earnings = store.stripe?.earnings ?? store.stats?.stats.earnings else { return nil }
        return "\(ubeyeCurrency(earnings.availableCents)) available"
    }

    private var paidBalanceSummary: String? {
        guard let earnings = store.stripe?.earnings ?? store.stats?.stats.earnings else { return nil }
        return "\(ubeyeCurrency(earnings.paidCents)) paid out"
    }

    private func uploadAvatar(_ item: PhotosPickerItem?) async {
        guard let item,
              let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            return
        }

        isUploadingAvatar = true
        do {
            let response = try await api.uploadAvatar(image: image)
            applyAvatarResponse(response)
        } catch {
            store.error = error.localizedDescription
        }
        isUploadingAvatar = false
    }

    private func applyAvatarResponse(_ response: AvatarUploadResponse) {
        auth.updateAccount({ account in
            if let displayName = response.user.displayName {
                account.displayName = displayName
            }
            if let handle = response.user.handle {
                account.handle = handle
            }
            account.avatarUrl = response.user.avatarUrl
        }, api: api)
    }

    private func deleteAccount() async {
        do {
            try await api.deleteAccount()
            auth.signOut(api: api)
        } catch {
            store.error = error.localizedDescription
        }
    }
}

private struct AccountSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(UBEYETypography.sectionTitle)
                .foregroundStyle(Color.ubeyeMuted)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                content
            }
            .buttonStyle(.plain)
        }
    }
}

private struct AccountRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var tint: Color = .ubeyeInk
    var showsDivider = true
    var expanded: Bool? = nil

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .regular))
                .frame(width: 24)
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(UBEYETypography.rowTitle)
                    .foregroundStyle(tint)
                if let subtitle {
                    Text(subtitle)
                        .font(UBEYETypography.caption)
                        .foregroundStyle(Color.ubeyeMuted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: expanded == nil ? "chevron.right" : expanded == true ? "chevron.up" : "chevron.down")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Color.ubeyeMuted)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if showsDivider {
                Rectangle()
                    .fill(Color.ubeyeDivider)
                    .frame(height: 0.5)
                    .padding(.leading, 40)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct AccountDetailPage<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var backLabel = "Back to account"
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(spacing: 8) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 19, weight: .regular))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(backLabel)

                    Text(title)
                        .font(UBEYETypography.title)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                }

                content
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .toolbar(.hidden, for: .navigationBar)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.ubeyePanel.ignoresSafeArea())
        .foregroundStyle(Color.ubeyeInk)
    }
}

private enum ProfileCover: Identifiable {
    case myHandle
    case publicProfile

    var id: Self { self }
}

private enum ProfileSheet: Identifiable {
    case adjustAvatar

    var id: String {
        switch self {
        case .adjustAvatar:
            "adjustAvatar"
        }
    }
}

private struct NotificationSettingsView: View {
    @EnvironmentObject private var api: APIClient
    @EnvironmentObject private var push: PushNotificationStore
    @State private var preferences = NotificationSettingsView.defaultPreferences()
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        AccountDetailPage(title: "Notifications", backLabel: "Back to settings") {
            permissionCard

            if let error {
                InlineNotice(message: error, isError: true)
            }

            preferenceList
        }
        .task {
            await loadPreferences()
        }
        .refreshable {
            await loadPreferences()
        }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: push.isRegistered ? "bell.badge" : "bell")
                    .font(.system(size: 21, weight: .regular))
                    .frame(width: 24, height: 24)
                    .foregroundStyle(Color.ubeyeInk)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(push.isRegistered ? "Device alerts enabled" : "Device alerts off")
                        .font(UBEYETypography.rowTitle)
                    Text(push.isRegistered ? "UBEYE can send alerts to this phone" : "Turn on alerts before receiving selected types")
                        .font(UBEYETypography.caption)
                        .foregroundStyle(Color.ubeyeMuted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !push.isRegistered {
                Button {
                    Task { await push.requestAuthorizationAndRegister(api: api) }
                } label: {
                    Label("Enable notifications", systemImage: "bell.badge")
                        .font(UBEYETypography.button)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(.white)
                        .background(Color.ubeyeNavy, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var preferenceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Alert types")
                    .font(UBEYETypography.sectionTitle)
                    .foregroundStyle(Color.ubeyeMuted)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                VStack(spacing: 0) {
                    ForEach(preferences) { preference in
                        notificationPreferenceRow(preference)
                        if preference.id != preferences.last?.id {
                            Rectangle()
                                .fill(Color.ubeyeDivider)
                                .frame(height: 0.5)
                                .padding(.leading, 40)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
    }

    private func notificationPreferenceRow(_ preference: NotificationPreference) -> some View {
        HStack(spacing: 16) {
            Image(systemName: preference.type.icon)
                .font(.system(size: 21, weight: .regular))
                .frame(width: 24)
                .foregroundStyle(Color.ubeyeInk)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(preference.type.title)
                    .font(UBEYETypography.rowTitle)
                    .foregroundStyle(Color.ubeyeInk)
                Text(preference.type.subtitle)
                    .font(UBEYETypography.caption)
                    .foregroundStyle(Color.ubeyeMuted)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle(
                preference.type.title,
                isOn: Binding(
                    get: { preference.enabled },
                    set: { isEnabled in
                        updatePreference(preference.type, enabled: isEnabled)
                    }
                )
            )
            .labelsHidden()
            .frame(minHeight: 44)
            .fixedSize()
            .disabled(isSaving)
        }
        .padding(.vertical, 12)
        .frame(minHeight: 56)
    }

    private func loadPreferences() async {
        isLoading = true
        error = nil

        do {
            let response = try await api.notificationPreferences()
            preferences = Self.normalized(response.preferences)
        } catch {
            self.error = error.localizedDescription
        }

        isLoading = false
    }

    private func updatePreference(_ type: NotificationPreferenceType, enabled: Bool) {
        guard let index = preferences.firstIndex(where: { $0.type == type }) else {
            return
        }

        let previousPreferences = preferences
        preferences[index].enabled = enabled

        Task {
            await savePreferences(previousPreferences: previousPreferences)
        }
    }

    private func savePreferences(previousPreferences: [NotificationPreference]) async {
        isSaving = true
        error = nil

        do {
            let response = try await api.updateNotificationPreferences(preferences)
            preferences = Self.normalized(response.preferences)
        } catch {
            preferences = previousPreferences
            self.error = error.localizedDescription
        }

        isSaving = false
    }

    private static func defaultPreferences() -> [NotificationPreference] {
        NotificationPreferenceType.allCases.map { type in
            NotificationPreference(type: type, enabled: true)
        }
    }

    private static func normalized(_ storedPreferences: [NotificationPreference]) -> [NotificationPreference] {
        var values = Dictionary(
            uniqueKeysWithValues: defaultPreferences().map { preference in
                (preference.type, preference.enabled)
            }
        )

        storedPreferences.forEach { preference in
            values[preference.type] = preference.enabled
        }

        return NotificationPreferenceType.allCases.map { type in
            NotificationPreference(type: type, enabled: values[type] ?? true)
        }
    }
}

private struct AvatarRepositionSheet: View {
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    let currentAvatarUrl: URL?
    let displayName: String
    let onSaved: (AvatarUploadResponse) -> Void

    @State private var sourceImage: UIImage?
    @State private var fallbackAvatarUrl: URL?
    @State private var zoom = 1.0
    @State private var offset = CGSize.zero
    @State private var committedOffset = CGSize.zero
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var error: String?

    private var editorSize: CGFloat {
        min(max(UIScreen.main.bounds.width - 48, 240), 300)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 64)
                    } else if let sourceImage {
                        VStack(spacing: 18) {
                            AvatarCropEditor(
                                image: sourceImage,
                                viewportSize: editorSize,
                                zoom: $zoom,
                                offset: $offset,
                                committedOffset: $committedOffset
                            )

                            VStack(alignment: .leading, spacing: 8) {
                                Text("Zoom")
                                    .font(UBEYETypography.sectionTitle)
                                    .foregroundStyle(Color.ubeyeMuted)
                                Slider(
                                    value: Binding(
                                        get: { zoom },
                                        set: { nextZoom in
                                            zoom = nextZoom
                                            let clamped = clampedAvatarOffset(
                                                offset,
                                                image: sourceImage,
                                                viewportSize: editorSize,
                                                zoom: nextZoom
                                            )
                                            offset = clamped
                                            committedOffset = clamped
                                        }
                                    ),
                                    in: 1...3
                                )
                            }

                            VStack(alignment: .leading, spacing: 12) {
                                AvatarPositionControl(
                                    title: "Horizontal",
                                    systemImage: "arrow.left.and.right",
                                    value: Binding(
                                        get: { Double(offset.width) },
                                        set: { nextValue in
                                            let clamped = clampedAvatarOffset(
                                                CGSize(width: CGFloat(nextValue), height: offset.height),
                                                image: sourceImage,
                                                viewportSize: editorSize,
                                                zoom: zoom
                                            )
                                            offset = clamped
                                            committedOffset = clamped
                                        }
                                    ),
                                    limit: Double(
                                        avatarOffsetLimits(
                                            for: sourceImage,
                                            viewportSize: editorSize,
                                            zoom: zoom
                                        ).width
                                    )
                                )

                                AvatarPositionControl(
                                    title: "Vertical",
                                    systemImage: "arrow.up.and.down",
                                    value: Binding(
                                        get: { Double(offset.height) },
                                        set: { nextValue in
                                            let clamped = clampedAvatarOffset(
                                                CGSize(width: offset.width, height: CGFloat(nextValue)),
                                                image: sourceImage,
                                                viewportSize: editorSize,
                                                zoom: zoom
                                            )
                                            offset = clamped
                                            committedOffset = clamped
                                        }
                                    ),
                                    limit: Double(
                                        avatarOffsetLimits(
                                            for: sourceImage,
                                            viewportSize: editorSize,
                                            zoom: zoom
                                        ).height
                                    )
                                )
                            }

                            Button {
                                Task { await saveCrop(sourceImage) }
                            } label: {
                                Label(isSaving ? "Saving..." : "Save position", systemImage: "checkmark")
                                    .font(UBEYETypography.button)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .frame(minHeight: 48)
                                    .foregroundStyle(.white)
                                    .background(Color.ubeyeNavy, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isSaving)
                        }
                    } else {
                        VStack(spacing: 14) {
                            RemoteAvatar(
                                url: fallbackAvatarUrl ?? currentAvatarUrl,
                                size: 96,
                                name: displayName
                            )

                            Text("Choose the original profile photo once, then you can reposition it here.")
                                .font(UBEYETypography.body)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(Color.ubeyeMuted)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    }

                    if let error {
                        InlineNotice(message: error, isError: true)
                    }
                }
                .padding(20)
            }
            .ubeyeScreen()
            .navigationTitle("Adjust photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .font(UBEYETypography.button)
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
            .task {
                await loadSourceImage()
            }
        }
    }

    private func loadSourceImage() async {
        isLoading = true
        error = nil

        do {
            let source = try await api.getAvatarSource()
            fallbackAvatarUrl = source.fallbackAvatarUrl

            guard let sourceUrl = source.sourceUrl else {
                sourceImage = nil
                isLoading = false
                return
            }

            let (data, _) = try await URLSession.shared.data(from: sourceUrl)
            guard let image = UIImage(data: data) else {
                throw APIClientError.invalidResponse
            }

            sourceImage = image
            zoom = 1
            offset = .zero
            committedOffset = .zero
        } catch {
            self.error = error.localizedDescription
        }

        isLoading = false
    }

    private func saveCrop(_ image: UIImage) async {
        isSaving = true
        error = nil

        do {
            let response = try await api.repositionAvatar(
                crop: avatarCrop(
                    for: image,
                    viewportSize: editorSize,
                    zoom: zoom,
                    offset: offset
                )
            )
            onSaved(response)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }

        isSaving = false
    }
}

private struct AvatarCropEditor: View {
    let image: UIImage
    let viewportSize: CGFloat
    @Binding var zoom: Double
    @Binding var offset: CGSize
    @Binding var committedOffset: CGSize

    var body: some View {
        ZStack {
            Color.black.opacity(0.9)

            Image(uiImage: image)
                .resizable()
                .frame(width: renderedSize.width, height: renderedSize.height)
                .offset(offset)

            Circle()
                .stroke(.white, lineWidth: 3)
                .shadow(color: .black.opacity(0.25), radius: 10)

            Circle()
                .stroke(.white.opacity(0.55), lineWidth: 1)
                .padding(viewportSize / 3)
        }
        .frame(width: viewportSize, height: viewportSize)
        .clipShape(Circle())
        .contentShape(Circle())
        .gesture(
            DragGesture()
                .onChanged { value in
                    let proposed = CGSize(
                        width: committedOffset.width + value.translation.width,
                        height: committedOffset.height + value.translation.height
                    )
                    offset = clampedAvatarOffset(
                        proposed,
                        image: image,
                        viewportSize: viewportSize,
                        zoom: zoom
                    )
                }
                .onEnded { _ in
                    let clamped = clampedAvatarOffset(
                        offset,
                        image: image,
                        viewportSize: viewportSize,
                        zoom: zoom
                    )
                    offset = clamped
                    committedOffset = clamped
                }
        )
        .frame(maxWidth: .infinity)
    }

    private var renderedSize: CGSize {
        let pixels = avatarImagePixelSize(image)
        let scale = avatarDisplayScale(
            for: image,
            viewportSize: viewportSize,
            zoom: zoom
        )

        return CGSize(width: pixels.width * scale, height: pixels.height * scale)
    }
}

private struct AvatarPositionControl: View {
    let title: String
    let systemImage: String
    @Binding var value: Double
    let limit: Double

    private var range: ClosedRange<Double> {
        limit > 0 ? -limit...limit : -1...1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(UBEYETypography.sectionTitle)
                .foregroundStyle(Color.ubeyeMuted)
            Slider(value: $value, in: range)
                .disabled(limit <= 0)
        }
    }
}

private func avatarImagePixelSize(_ image: UIImage) -> CGSize {
    if let cgImage = image.cgImage {
        return CGSize(width: cgImage.width, height: cgImage.height)
    }

    return image.size
}

private func avatarDisplayScale(
    for image: UIImage,
    viewportSize: CGFloat,
    zoom: Double
) -> CGFloat {
    let pixels = avatarImagePixelSize(image)
    let baseScale = max(viewportSize / pixels.width, viewportSize / pixels.height)

    return baseScale * CGFloat(zoom)
}

private func avatarOffsetLimits(
    for image: UIImage,
    viewportSize: CGFloat,
    zoom: Double
) -> CGSize {
    let pixels = avatarImagePixelSize(image)
    let scale = avatarDisplayScale(for: image, viewportSize: viewportSize, zoom: zoom)

    return CGSize(
        width: max(0, ((pixels.width * scale) - viewportSize) / 2),
        height: max(0, ((pixels.height * scale) - viewportSize) / 2)
    )
}

private func clampedAvatarOffset(
    _ proposed: CGSize,
    image: UIImage,
    viewportSize: CGFloat,
    zoom: Double
) -> CGSize {
    let limits = avatarOffsetLimits(for: image, viewportSize: viewportSize, zoom: zoom)

    return CGSize(
        width: min(max(proposed.width, -limits.width), limits.width),
        height: min(max(proposed.height, -limits.height), limits.height)
    )
}

private func avatarCrop(
    for image: UIImage,
    viewportSize: CGFloat,
    zoom: Double,
    offset: CGSize
) -> AvatarCrop {
    let pixels = avatarImagePixelSize(image)
    let scale = avatarDisplayScale(for: image, viewportSize: viewportSize, zoom: zoom)
    let cropSize = min(pixels.width, pixels.height, viewportSize / scale)
    let centerX = pixels.width / 2 - (offset.width / scale)
    let centerY = pixels.height / 2 - (offset.height / scale)
    let originX = min(max(0, centerX - cropSize / 2), pixels.width - cropSize)
    let originY = min(max(0, centerY - cropSize / 2), pixels.height - cropSize)

    return AvatarCrop(
        originX: Double(originX),
        originY: Double(originY),
        width: Double(cropSize),
        height: Double(cropSize)
    )
}

private typealias BlockedAccountProfile = BlockedProfilesResponse.BlockedProfile

@MainActor
private final class BlockedAccountsStore: ObservableObject {
    @Published var blocked: [BlockedAccountProfile] = []
    @Published var unblockingIds = Set<String>()
    @Published var isLoading = false
    @Published var error: String?

    func load(api: APIClient) async {
        isLoading = true
        error = nil
        do {
            let response = try await api.listBlockedProfiles()
            blocked = response.blocked
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    func unblock(_ profile: BlockedAccountProfile, api: APIClient) async {
        unblockingIds.insert(profile.id)
        error = nil
        defer {
            unblockingIds.remove(profile.id)
        }

        do {
            try await api.unblockUser(userId: profile.id)
            blocked.removeAll { $0.id == profile.id }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct BlockedAccountsView: View {
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = BlockedAccountsStore()
    @State private var pendingUnblock: BlockedAccountProfile?
    @State private var isConfirmingUnblock = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                if let error = store.error {
                    InlineNotice(message: error, isError: true)
                }

                content
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .refreshable {
            await store.load(api: api)
        }
        .toolbar(.hidden, for: .navigationBar)
        .ubeyeScreen()
        .task {
            await store.load(api: api)
        }
        .confirmationDialog(
            "Unblock this account?",
            isPresented: $isConfirmingUnblock,
            titleVisibility: .visible
        ) {
            if let profile = pendingUnblock {
                Button("Unblock @\(profile.handle ?? "account")") {
                    pendingUnblock = nil
                    Task {
                        await store.unblock(profile, api: api)
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingUnblock = nil
            }
        } message: {
            if let profile = pendingUnblock {
                Text("\(profile.name ?? "This account") can appear in Discover and interact with you again.")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(Color.ubeyeInk)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to account")

            VStack(alignment: .leading, spacing: 2) {
                Text("Blocked")
                    .font(UBEYETypography.title)
                    .foregroundStyle(Color.ubeyeInk)
                Text("Accounts you have blocked")
                    .font(UBEYETypography.secondary)
                    .foregroundStyle(Color.ubeyeMuted)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.isLoading && store.blocked.isEmpty {
            ProgressView()
                .tint(.ubeyeRed)
                .frame(maxWidth: .infinity, minHeight: 180)
        } else if store.blocked.isEmpty {
            EmptyStateView(
                title: "No blocked accounts",
                message: "Accounts you block will show up here.",
                systemImage: "person.crop.circle.badge.xmark"
            )
            .frame(maxWidth: .infinity, minHeight: 220)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(store.blocked) { profile in
                    BlockedAccountRow(
                        profile: profile,
                        isUnblocking: store.unblockingIds.contains(profile.id)
                    ) {
                        pendingUnblock = profile
                        isConfirmingUnblock = true
                    }
                    if profile.id != store.blocked.last?.id {
                        Rectangle()
                            .fill(Color.ubeyeDivider)
                            .frame(height: 0.5)
                            .padding(.leading, 62)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }
}

private struct BlockedAccountRow: View {
    let profile: BlockedAccountProfile
    let isUnblocking: Bool
    let unblockAction: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            RemoteAvatar(url: profile.imageUrl, size: 50, name: profile.name ?? profile.handle ?? "Blocked")

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name ?? "Blocked account")
                    .font(UBEYETypography.rowTitle)
                    .foregroundStyle(Color.ubeyeInk)
                    .lineLimit(1)
                if let handle = profile.handle {
                    Text("@\(handle)")
                        .font(UBEYETypography.secondary)
                        .foregroundStyle(Color.ubeyeMuted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            Button(action: unblockAction) {
                HStack(spacing: 6) {
                    if isUnblocking {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Color.ubeyeInk)
                    }
                    Text(isUnblocking ? "Unblocking" : "Unblock")
                }
                .font(UBEYETypography.smallButton)
                .foregroundStyle(Color.ubeyeInk)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 44)
                .background(Color.ubeyeSubtle, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isUnblocking)
        }
        .padding(.vertical, 12)
        .frame(minHeight: 56)
    }
}

struct EarningsPanel: View {
    let earnings: CreatorStatsResponse.Earnings?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Earnings")
                .font(UBEYETypography.sectionTitle)
            HStack {
                metric("Available", cents: earnings?.availableCents ?? 0)
                metric("Pending", cents: earnings?.pendingCents ?? 0)
                metric("Paid", cents: earnings?.paidCents ?? 0)
            }
        }
        .padding(16)
        .ubeyeCard()
    }

    private func metric(_ label: String, cents: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(currency(cents))
                .font(UBEYETypography.metric)
            Text(label)
                .font(UBEYETypography.caption)
                .foregroundStyle(Color.ubeyeMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func currency(_ cents: Int) -> String {
        let dollars = Double(cents) / 100
        return dollars.formatted(.currency(code: "USD"))
    }
}

struct PayoutPanel: View {
    let status: StripeConnectStatusResponse.Status?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Payouts")
                .font(UBEYETypography.sectionTitle)
            Text(statusText)
                .foregroundStyle(Color.ubeyeMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .ubeyeCard()
    }

    private var statusText: String {
        guard let status else {
            return "Payout status is loading."
        }

        if status.payoutsEnabled == true {
            return "Payout account is connected. UBEYE reviews approved earnings before settlement."
        }

        if status.connected == true {
            return "Stripe is connected. Complete payout setup on ubeye.ai/creator/payouts."
        }

        return "Manage payout setup on ubeye.ai/creator/payouts from desktop."
    }
}
