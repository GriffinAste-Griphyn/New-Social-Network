import AVKit
import Combine
import PhotosUI
import SwiftUI

private let profileVideosPath = "/api/mobile/profile-videos"

private struct ProfileVideo: Decodable, Identifiable {
    let id: String
    let videoUrl: URL
    let thumbnailUrl: URL
}

private struct ProfileVideoPage: Decodable {
    let videos: [ProfileVideo]
    let nextCursor: String?
}

private struct ProfileVideoID: Encodable {
    let id: String
}

struct ProfileVideos: View {
    // Omitting creatorID addresses the signed-in account.
    let creatorID: String?
    @EnvironmentObject private var api: APIClient
    @State private var videos: [ProfileVideo] = []
    @State private var nextCursor: String?
    @State private var loaded = false
    @State private var loading = false
    @State private var loadError = false
    @State private var selected: ProfileVideo?
    @State private var pickerItem: PhotosPickerItem?
    @State private var draft: Selection?

    private struct Selection: Identifiable {
        let id = UUID()
        let item: PhotosPickerItem
    }

    var body: some View {
        VStack(spacing: 12) {
            if creatorID == nil {
                PhotosPicker(selection: $pickerItem, matching: .videos, preferredItemEncoding: .current) {
                    Label("Upload video", systemImage: "plus")
                        .font(UBEYETypography.button)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .foregroundStyle(.white)
                        .background(Color.ubeyeRed, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!loaded && loading)
                .padding(.horizontal, 28)
                Text("Videos stay on your profile until you delete them. Up to 2 minutes each.")
                    .font(UBEYETypography.secondary)
                    .foregroundStyle(Color.ubeyeMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 8)
            }
            Label("Videos", systemImage: "square.grid.3x3.fill")
                .font(UBEYETypography.button)
                .accessibilityAddTraits(.isHeader)

            if !videos.isEmpty {
                ProfileVideoGrid(videos: videos) { selected = $0 }
            } else if loaded && !loadError {
                Label("No videos yet", systemImage: "video")
                    .foregroundStyle(Color.ubeyeMuted)
                    .font(UBEYETypography.secondary)
                    .frame(maxWidth: .infinity, minHeight: 130)
                    .overlay(alignment: .top) { Divider() }
            }
            if !loaded && !loadError {
                ProgressView("Loading videos")
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .task { await load() }
            } else if loadError || nextCursor != nil {
                Button(loading ? "Loading…" : loadError ? "Retry loading videos" : "Load more videos") {
                    Task { await load() }
                }
                .foregroundStyle(Color.ubeyeRed)
                .frame(minHeight: 44)
                .disabled(loading)
            }
        }
        .fullScreenCover(item: $selected) { video in
            ProfileVideoPlayer(video: video, isOwner: creatorID == nil) {
                videos.removeAll { $0.id == video.id }
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            draft = Selection(item: item)
            pickerItem = nil
        }
        .fullScreenCover(item: $draft) { selection in
            ProfileVideoUpload(item: selection.item) { video in
                videos.removeAll { $0.id == video.id }
                videos.insert(video, at: 0)
            }
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        var query: [URLQueryItem] = []
        if let creatorID { query.append(URLQueryItem(name: "creatorId", value: creatorID)) }
        if let nextCursor { query.append(URLQueryItem(name: "after", value: nextCursor)) }
        do {
            let page: ProfileVideoPage = try await api.get(profileVideosPath, queryItems: query)
            try Task.checkCancellation()
            let existing = Set(videos.map(\.id))
            videos.append(contentsOf: page.videos.filter { !existing.contains($0.id) })
            nextCursor = page.nextCursor
            loaded = true
            loadError = false
        } catch {
            if !error.isCancellation { loadError = true }
        }
    }
}

private struct ProfileVideoGrid: View {
    let videos: [ProfileVideo]
    let play: (ProfileVideo) -> Void
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 2) {
            ForEach(Array(videos.enumerated()), id: \.element.id) { index, video in
                Button { play(video) } label: {
                    Color.ubeyeSubtle
                        .aspectRatio(3 / 4, contentMode: .fit)
                        .overlay {
                            AsyncImage(url: video.thumbnailUrl) { phase in
                                switch phase {
                                case .success(let image): image.resizable().scaledToFill()
                                case .failure: Image(systemName: "video").foregroundStyle(Color.ubeyeMuted)
                                default: UBEYESkeletonBlock(cornerRadius: 0)
                                }
                            }
                        }
                        .clipped()
                        .overlay(alignment: .bottomLeading) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.7), radius: 3, y: 1)
                                .padding(10)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play video \(index + 1) of \(videos.count)")
            }
        }
    }
}

private struct ProfilePlaybackSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    let gravity: AVLayerVideoGravity

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        // Keep the system playback controls clear of the overlaid profile buttons.
        controller.additionalSafeAreaInsets.top = 52
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.videoGravity != gravity { controller.videoGravity = gravity }
    }
}

private struct ProfileVideoPlayer: View {
    let video: ProfileVideo
    let isOwner: Bool
    let removed: () -> Void
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var deletionFailed = false
    @State private var failed = false
    @State private var gravity: AVLayerVideoGravity = .resizeAspect

    var body: some View {
        ZStack(alignment: .top) {
            if failed {
                ContentUnavailableView {
                    Label("Video unavailable", systemImage: "video.slash")
                } actions: {
                    Button("Try again", action: play)
                }
            } else {
                ProfilePlaybackSurface(player: player, gravity: gravity)
                    .ignoresSafeArea()
            }

            HStack(spacing: 8) {
                Spacer()
                if isOwner {
                    Button { confirmDelete = true } label: {
                        Image(systemName: "trash").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Delete video")
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close video")
            }
            .font(.system(size: 20, weight: .medium))
            .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
            .disabled(deleting)
            .padding(.horizontal, 12)
            .background {
                LinearGradient(colors: [.black.opacity(0.58), .clear], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear(perform: play)
        .onDisappear { player.pause() }
        .onReceive(itemPresentation) { status, size in
            failed = status == .failed
            let mode = StoryVideoFramingPolicy.contentMode(
                width: Int(exactly: size.width.rounded()),
                height: Int(exactly: size.height.rounded())
            )
            gravity = mode == .fill ? .resizeAspectFill : .resizeAspect
        }
        .alert("Delete this video?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { Task { await delete() } }
        } message: {
            Text("This removes it from your profile permanently.")
        }
        .alert("Couldn’t delete the video. Try again.", isPresented: $deletionFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var itemPresentation: AnyPublisher<(AVPlayerItem.Status, CGSize), Never> {
        player.publisher(for: \.currentItem)
            .compactMap { $0 }
            .map { item in
                // AVFoundation reports the oriented size once the stream is ready.
                item.publisher(for: \.status).combineLatest(item.publisher(for: \.presentationSize))
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func play() {
        failed = false
        AppAudioSession.configureForVideoPlayback()
        player.replaceCurrentItem(with: AVPlayerItem(url: video.videoUrl))
        player.play()
    }

    private func delete() async {
        deleting = true
        defer { deleting = false }
        do {
            let _: BasicOkResponse = try await api.delete(profileVideosPath, body: ProfileVideoID(id: video.id))
            removed()
            dismiss()
        } catch {
            deletionFailed = true
        }
    }
}

private struct ProfileVideoUpload: View {
    let item: PhotosPickerItem
    let posted: (ProfileVideo) -> Void
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    @State private var source: URL?
    @State private var errorMessage: String?
    @State private var progress: String?
    @State private var uploading = false
    @State private var generation: UUID?
    @State private var uploadedID: String?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Button("Cancel") { dismiss() }.disabled(uploading)
                Spacer()
                Text("Profile video").font(UBEYETypography.button)
            }
            .padding(.top, 12)
            if source != nil {
                VideoPlayer(player: player)
            } else {
                Spacer()
                if errorMessage == nil { ProgressView("Opening video…").tint(.white) }
                Spacer()
            }
            if let errorMessage {
                Text(errorMessage).multilineTextAlignment(.center)
            }
            if let progress {
                ProgressView(progress).tint(.white)
            } else if source != nil {
                Text("Anyone who can see your profile can watch this video.")
                    .font(UBEYETypography.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    player.pause()
                    uploading = true
                } label: {
                    Text("Post to profile")
                        .font(UBEYETypography.button)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Color.ubeyeRed, in: Capsule())
                }
                .disabled(uploading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await open() }
        .task(id: uploading) { if uploading { await upload() } }
        .onDisappear {
            player.pause()
            if let source { try? FileManager.default.removeItem(at: source) }
        }
    }

    private func open() async {
        generation = api.mediaUploadSessionGeneration
        do {
            guard let picked = try await item.loadTransferable(type: PickedVideo.self) else {
                throw APIClientError.server("Couldn’t open this video.", 0)
            }
            defer { if source == nil { try? FileManager.default.removeItem(at: picked.url) } }
            let asset = AVURLAsset(url: picked.url)
            let duration = try await asset.load(.duration).seconds
            guard duration > 0, duration <= Double(StoryMediaContract.maximumVideoDurationSeconds) else {
                throw APIClientError.server("Choose a video up to 2 minutes long.", 0)
            }
            try Task.checkCancellation()
            source = picked.url
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            AppAudioSession.configureForVideoPlayback()
            player.play()
        } catch {
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }

    private func upload() async {
        struct Prepare: Encodable { let byteSize: Int64 }
        struct Published: Decodable { let video: ProfileVideo }
        defer { uploading = false; progress = nil }
        errorMessage = nil
        do {
            guard let source, generation == api.mediaUploadSessionGeneration else { throw CancellationError() }
            if uploadedID == nil {
                progress = "Preparing video…"
                guard let file = try await StoryVideoUploadNormalizer.normalizedVideoURL(for: source, mirrorsHorizontally: false) else {
                    throw APIClientError.server("Couldn’t prepare this video. Choose another clip.", 0)
                }
                defer { try? FileManager.default.removeItem(at: file) }
                let bytes = try await StoryUploadFileIO.fileSize(at: file)
                guard generation == api.mediaUploadSessionGeneration else { throw CancellationError() }
                let target: VideoUploadResponse = try await api.post(profileVideosPath, body: Prepare(byteSize: bytes))
                progress = "Uploading…"
                _ = try await api.uploadVideoFile(fileURL: file, upload: target) { _ in
                    progress = "Retrying upload…"
                } onProgress: { fraction in
                    progress = "Uploading \(Int(fraction * 100))%"
                }
                uploadedID = target.uid
            }
            guard let uploadedID, generation == api.mediaUploadSessionGeneration else { throw CancellationError() }
            progress = "Checking video…"
            let result: Published = try await api.post(profileVideosPath + "/complete", body: ProfileVideoID(id: uploadedID))
            posted(result.video)
            UBEYEFeedback.success()
            dismiss()
        } catch {
            if !error.isCancellation { errorMessage = error.localizedDescription }
        }
    }
}
