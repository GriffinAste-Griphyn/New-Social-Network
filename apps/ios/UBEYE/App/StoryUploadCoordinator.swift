import Combine
import CryptoKit
import Foundation
import ImageIO
import SDWebImage
import SDWebImageWebPCoder
import UIKit

enum StoryUploadVisibilityPolicy {
    static func shouldPublishImmediately(moderationStatus: String?) -> Bool {
        moderationStatus == nil ||
            moderationStatus == "approved" ||
            moderationStatus == "pending"
    }
}

enum PendingStoryUploadIDPolicy {
    static func isPending(_ id: String) -> Bool {
        id.hasPrefix("pending-story-")
    }
}

enum PendingStoryMergePolicy {
    static func merge<Item>(
        base: [Item],
        pending: [Item],
        id: (Item) -> String
    ) -> [Item] {
        let pendingIDs = Set(pending.map(id))
        return base.filter { item in
            let itemID = id(item)
            return !PendingStoryUploadIDPolicy.isPending(itemID) &&
                !pendingIDs.contains(itemID)
        } + pending
    }
}

@MainActor
final class StoryUploadCoordinator: ObservableObject {
    @Published private(set) var registrations: [StoryUploadResponse] = []

    private var readinessTasks: [String: Task<Void, Never>] = [:]
    private var sessionObserver: AnyCancellable?
    private weak var sessionAPI: APIClient?

    func register(
        _ response: StoryUploadResponse,
        api: APIClient,
        notice: StoryUploadNoticeStore,
        pendingUploads: PendingStoryUploadStore? = nil
    ) {
        if sessionAPI !== api {
            sessionAPI = api
            sessionObserver = NotificationCenter.default.publisher(for: APIClient.mediaUploadSessionDidChange, object: api)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.readinessTasks.values.forEach { $0.cancel() }
                        self.readinessTasks.removeAll()
                        self.registrations.removeAll()
                    }
                }
        }
        StoryUploadDiagnostics.mark("registered", response: response)
        upsertRegistration(response)
        api.invalidateMobileFeedCache()
        preheatUploadThumbnail(response)

        let moderationPending = response.moderationStatus == "pending"
        guard StoryUploadVisibilityPolicy.shouldPublishImmediately(
            moderationStatus: response.moderationStatus
        ) else {
            StoryUploadDiagnostics.mark("under_review", response: response)
            if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                notice.showPosting()
            } else {
                notice.showReview(reason: response.moderationReason)
            }
            return
        }

        publishRegisteredUpload(response, api: api)

        if !moderationPending {
            refreshVisibleStoryState(response, api: api)
        }

        if moderationPending || response.processingStatus != "ready" {
            startReadinessPolling(
                response,
                api: api,
                notice: notice,
                pendingUploads: pendingUploads
            )
            if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                notice.showPosting()
            } else {
                notice.showProcessing(assetKind: response.asset.assetKind)
            }
        } else if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
            notice.showPosting()
        } else {
            notice.showPosted()
        }
    }

    private func upsertRegistration(_ response: StoryUploadResponse) {
        registrations.removeAll { $0.storyId == response.storyId }
        registrations.append(response)
        if registrations.count > 12 {
            registrations.removeFirst(registrations.count - 12)
        }
    }

    private func preheatUploadThumbnail(_ response: StoryUploadResponse) {
        guard let thumbnailUrl = response.asset.renditions?.playback.thumbnailUrl ?? response.asset.thumbnailUrl else {
            return
        }

        MediaImageCache.shared.preheat([thumbnailUrl], limit: 1)
    }

    private func publishRegisteredUpload(_ response: StoryUploadResponse, api: APIClient) {
        let generation = api.mediaUploadSessionGeneration
        Task { @MainActor in
            await Task.yield()
            guard generation == api.mediaUploadSessionGeneration else { return }
            NotificationCenter.default.post(
                name: .storyUploadDidRegister,
                object: response
            )
        }
    }

    private func refreshVisibleStoryState(_ response: StoryUploadResponse, api: APIClient) {
        api.invalidateStoryStacks(ids: ["my-story", response.storyId])
        api.prefetchStoryStacks(ids: ["my-story", response.storyId], refresh: true, limit: 2)
        NotificationCenter.default.post(name: .storyUploadDidComplete, object: nil)
        StoryUploadDiagnostics.mark("local_visibility_refreshed", response: response)
    }

    private func startReadinessPolling(
        _ response: StoryUploadResponse,
        api: APIClient,
        notice: StoryUploadNoticeStore,
        pendingUploads: PendingStoryUploadStore?
    ) {
        readinessTasks[response.storyId]?.cancel()
        let generation = api.mediaUploadSessionGeneration
        readinessTasks[response.storyId] = Task { @MainActor [weak self, api, notice] in
            StoryUploadDiagnostics.mark("readiness_poll_started", response: response)
            let result = await api.waitForStoryLive(storyId: response.storyId)
            guard !Task.isCancelled, generation == api.mediaUploadSessionGeneration else {
                return
            }

            self?.readinessTasks[response.storyId] = nil
            guard result == .live else {
                api.invalidateStoryStacks(ids: ["my-story", response.storyId])
                api.prefetchStoryStacks(ids: ["my-story", response.storyId], refresh: true, limit: 2)
                switch result {
                case .processingFailed:
                    if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                        notice.showPosting()
                    } else {
                        notice.showFailed(
                            message: "We couldn’t finish preparing this story. Your original upload is safe; please try uploading it again."
                        )
                    }
                    StoryUploadDiagnostics.mark("readiness_poll_failed", response: response)
                case .underReview(let reason):
                    if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                        notice.showPosting()
                    } else {
                        notice.showReview(reason: reason)
                    }
                    StoryUploadDiagnostics.mark("readiness_poll_under_review", response: response)
                case .rejected(let reason):
                    if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                        notice.showPosting()
                    } else {
                        notice.showRejected(reason: reason)
                    }
                    StoryUploadDiagnostics.mark("readiness_poll_rejected", response: response)
                case .timedOut:
                    if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                        notice.showPosting()
                    } else {
                        notice.showDelayed(assetKind: response.asset.assetKind)
                    }
                    StoryUploadDiagnostics.mark("readiness_poll_timeout", response: response)
                case .live:
                    break
                }
                return
            }

            StoryUploadReadinessMeasurements.shared.ready(storyId: response.storyId)
            self?.registrations.removeAll { $0.storyId == response.storyId }
            api.invalidateStoryStacks(ids: ["my-story", response.storyId])
            api.prefetchStoryStacks(ids: ["my-story", response.storyId], refresh: true, limit: 2)
            if pendingUploads?.visibleUploads.contains(where: { !$0.isFailed }) == true {
                notice.showPosting()
            } else {
                notice.showPosted()
            }
            NotificationCenter.default.post(
                name: .storyUploadDidComplete,
                object: response.storyId
            )
            StoryUploadDiagnostics.mark("readiness_poll_live", response: response)
        }
    }
}

enum PendingStoryUploadState: String, Codable, Hashable {
    case queued
    case recovering
    case uploading
    case completing
    case paused
    case failed
}

enum PendingStoryUploadPipeline: String, Codable, Hashable {
    case imageMultipart
    case imageDirectBlob
    case videoTus
}

struct PendingStoryUploadDraft: Codable, Hashable {
    let caption: String
    let brandTags: String
    let textOverlay: String
    let textOverlayPositionX: Double
    let textOverlayPositionY: Double
    let linkLabel: String
    let linkUrl: String
    let linkOverlayPositionX: Double
    let linkOverlayPositionY: Double
    let quoteReplyId: String
    let quoteReplyPositionX: Double
    let quoteReplyPositionY: Double
}

struct PendingStoryUpload: Codable, Hashable, Identifiable {
    let id: String
    let batchId: String?
    var batchPosition: Int?
    var batchCount: Int?
    let assetKind: SocialAssetKind
    let pipeline: PendingStoryUploadPipeline
    var mediaFileURL: URL
    var thumbnailFileURL: URL?
    let fileName: String
    let mimeType: String?
    var durationMs: Int?
    let imageContentMode: StoryImageContentMode?
    let textOverlays: [StoryTextOverlay]
    let draft: PendingStoryUploadDraft
    let createdAt: Date
    var updatedAt: Date
    var state: PendingStoryUploadState
    var progress: Double
    var retryCount: Int
    var errorMessage: String?
    var preparedVideoUpload: VideoUploadResponse?
    var preparedImageUpload: ImageUploadResponse? = nil
    var preuploadedImageSource: PreparedImageDerivativeUpload? = nil
    var imageUploadAccountScope: String? = nil
    // Stable hash of authenticated account and API origin, never a bearer token.
    // Nil in pre-scope manifests means quarantined, never adopted by a new login.
    var ownerScope: String? = nil
    var preparedSourceChecksum: String? = nil
    var preparedSourceFingerprint: StoryUploadFileFingerprint? = nil
    var nextRetryAt: Date? = nil
    var estimatedRemainingSeconds: Int? = nil
    var requiresVideoPreparation: Bool? = nil
    var videoSource: StoryVideoUpload.Source? = nil
    var submittedAt: Date? = nil
    var firstBytesReportedAt: Date? = nil
    var transferDurationMs: Int? = nil
    var preuploadedVideoSessionId: String? = nil
    var preuploadedBlobUploadId: String? = nil

    // Only presentation changes should rebuild the local story stack. Checksum,
    // retry bookkeeping and byte-level progress timestamps are not media changes.
    struct Presentation: Equatable {
        let id: String
        let media: URL
        let thumbnail: URL?
        let duration: Int?
        let status: String
    }
    var presentation: Presentation {
        Presentation(id: id, media: mediaFileURL, thumbnail: thumbnailFileURL,
                     duration: durationMs, status: statusLabel)
    }

    var displayProgress: Double {
        min(max(progress, 0), 1)
    }

    var isFailed: Bool {
        state == .failed || state == .paused
    }

    var isRecovering: Bool {
        state == .recovering
    }

    var statusLabel: String {
        switch state {
        case .queued:
            "Preparing"
        case .recovering:
            "Resuming"
        case .uploading:
            estimatedRemainingSeconds.map { "Uploading \(Int((displayProgress * 100).rounded()))% · about \($0)s left" }
                ?? "Uploading \(Int((displayProgress * 100).rounded()))%"
        case .completing:
            "Finishing"
        case .paused:
            "Paused"
        case .failed:
            "Failed"
        }
    }

    var displayErrorMessage: String {
        let message = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return message.isEmpty ? "The video could not be uploaded. Check your connection and try again." : message
    }
}

struct PendingStoryUploadBatchSummary: Equatable {
    let id: String
    let totalCount: Int
    let completedCount: Int
    let failedCount: Int
    let unavailableCount: Int
    let progress: Double
    let uploads: [PendingStoryUpload]
}

struct RecoveredStoryUploadReceipt: Codable {
    let response: StoryUploadResponse
    let completedAt: Date
    var ownerScope: String? = nil
}

struct LocalImageDerivative {
    let data: Data
    let contentType: String
    let width: Int
    let height: Int

    var byteSize: Int64 {
        Int64(data.count)
    }

    var checksum: String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func metadata(pathname: String) -> PreparedImageDerivativeUpload {
        PreparedImageDerivativeUpload(
            pathname: pathname,
            contentType: contentType,
            byteSize: byteSize,
            checksum: checksum,
            width: width,
            height: height
        )
    }
}

struct LocalImageDerivativeSet {
    let display: LocalImageDerivative
    let thumbnail: LocalImageDerivative
    let thumbHash: String
}

private struct UploadedImageDerivativeSet {
    let display: PreparedImageDerivativeUpload
    let thumbnail: PreparedImageDerivativeUpload
    let thumbHash: String
    let local: LocalImageDerivativeSet
}

struct StoryImagePixelSize: Sendable {
    let width: Int
    let height: Int
}

struct StoryUploadFileFingerprint: Codable, Hashable {
    let byteSize: Int64
    let modificationTime: TimeInterval

    static func read(_ url: URL) async throws -> Self {
        try await Task.detached(priority: .utility) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let bytes = attributes[.size] as? NSNumber, bytes.int64Value > 0,
                  let modified = attributes[.modificationDate] as? Date else {
                throw APIClientError.invalidResponse
            }
            return Self(byteSize: bytes.int64Value, modificationTime: modified.timeIntervalSince1970)
        }.value
    }
}

enum StoryUploadFileIO {
    static func stageFile(source: URL, destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                // An interrupted normalization can leave this owned destination
                // beside the still-authoritative raw source.
                if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
                do { try manager.linkItem(at: source, to: destination) }
                catch { try manager.copyItem(at: source, to: destination) }
                guard let bytes = try manager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber,
                      bytes.int64Value > 0 else { throw APIClientError.invalidResponse }
            } catch {
                try? manager.removeItem(at: destination)
                throw error
            }
        }.value
    }

    static func stageVideo(
        sourceURL: URL,
        destinationURL: URL,
        thumbnailData: Data,
        thumbnailURL: URL
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: destinationURL)

            do {
                do { try fileManager.linkItem(at: sourceURL, to: destinationURL) }
                catch { try fileManager.copyItem(at: sourceURL, to: destinationURL) }

                guard !thumbnailData.isEmpty else {
                    throw APIClientError.invalidResponse
                }

                try thumbnailData.write(to: thumbnailURL, options: .atomic)
                return thumbnailURL
            } catch {
                try? fileManager.removeItem(at: destinationURL)
                try? fileManager.removeItem(at: thumbnailURL)
                throw error
            }
        }.value
    }

    static func fileSize(at url: URL) async throws -> Int64 {
        try await Task.detached(priority: .utility) {
            guard let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
                  size.int64Value > 0 else {
                throw APIClientError.invalidResponse
            }

            return size.int64Value
        }.value
    }

    static func sha256Hex(of data: Data) async -> String {
        await Task.detached(priority: .utility) {
            SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }
                .joined()
        }.value
    }

    static func sha256Hex(at url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let input = try FileHandle(forReadingFrom: url)
            defer {
                try? input.close()
            }

            var hasher = SHA256()
            while true {
                let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty {
                    break
                }
                hasher.update(data: chunk)
            }

            return hasher.finalize()
                .map { String(format: "%02x", $0) }
                .joined()
        }.value
    }

    static func imagePixelSize(of data: Data) async -> StoryImagePixelSize? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                  width.intValue > 0,
                  height.intValue > 0 else {
                return nil
            }

            let rawOrientation = properties[kCGImagePropertyOrientation] as? NSNumber
            let orientation = rawOrientation
                .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) }
                ?? .up
            let swapsPixelAxes = switch orientation {
            case .left, .leftMirrored, .right, .rightMirrored:
                true
            default:
                false
            }

            return StoryImagePixelSize(
                width: swapsPixelAxes ? height.intValue : width.intValue,
                height: swapsPixelAxes ? width.intValue : height.intValue
            )
        }.value
    }

    static func imagePixelSize(at url: URL) async -> StoryImagePixelSize? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                  width.intValue > 0,
                  height.intValue > 0 else {
                return nil
            }

            let rawOrientation = properties[kCGImagePropertyOrientation] as? NSNumber
            let orientation = rawOrientation
                .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) }
                ?? .up
            let swapsPixelAxes = switch orientation {
            case .left, .leftMirrored, .right, .rightMirrored:
                true
            default:
                false
            }

            return StoryImagePixelSize(
                width: swapsPixelAxes ? height.intValue : width.intValue,
                height: swapsPixelAxes ? width.intValue : height.intValue
            )
        }.value
    }

    static func hasFastStartMoov(at url: URL) async throws -> Bool {
        try await Task.detached(priority: .utility) {
            let input = try FileHandle(forReadingFrom: url)
            defer {
                try? input.close()
            }

            let fileSize = try input.seekToEnd()
            var offset: UInt64 = 0
            var sawMediaData = false

            while offset + 8 <= fileSize {
                try input.seek(toOffset: offset)
                guard let header = try input.read(upToCount: 8), header.count == 8 else {
                    return false
                }

                let size32 = header.prefix(4).reduce(UInt32(0)) { value, byte in
                    (value << 8) | UInt32(byte)
                }
                let atomType = String(bytes: header.dropFirst(4), encoding: .ascii)
                var headerSize: UInt64 = 8
                var atomSize = UInt64(size32)

                if size32 == 1 {
                    guard let extendedSize = try input.read(upToCount: 8), extendedSize.count == 8 else {
                        return false
                    }
                    headerSize = 16
                    atomSize = extendedSize.reduce(UInt64(0)) { value, byte in
                        (value << 8) | UInt64(byte)
                    }
                } else if size32 == 0 {
                    atomSize = fileSize - offset
                }

                guard atomSize >= headerSize, atomSize <= fileSize - offset else {
                    return false
                }

                if atomType == "moov" {
                    return !sawMediaData
                }
                if atomType == "mdat" {
                    sawMediaData = true
                }

                offset += atomSize
            }

            return false
        }.value
    }

    static func data(at url: URL?) async -> Data? {
        guard let url else {
            return nil
        }

        return await Task.detached(priority: .utility) {
            try? Data(contentsOf: url, options: .mappedIfSafe)
        }.value
    }

    static func write(_ data: Data, to url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        }.value
    }

    static func remove(_ urls: Set<URL>) async {
        await Task.detached(priority: .utility) {
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }.value
    }
}

enum StoryImageDerivativeBuilder {
    static let displayContentMode = StoryImageContentMode.fit
    // Compact cards may crop; full-size playback must preserve the composition.
    static let thumbnailContentMode = StoryImageContentMode.fill

    static func build(fileURL: URL) async throws -> LocalImageDerivativeSet {
        try await Task.detached(priority: .userInitiated) {
            guard let displayImage = StoryImageTranscoder.storyCanvasImage(
                fileURL: fileURL,
                width: StoryImageUpload.playbackCanvasWidth,
                height: StoryImageUpload.playbackCanvasHeight,
                contentMode: displayContentMode
            ),
            let thumbnailImage = StoryImageTranscoder.storyCanvasImage(
                fileURL: fileURL,
                width: StoryImageUpload.thumbnailCanvasWidth,
                height: StoryImageUpload.thumbnailCanvasHeight,
                contentMode: thumbnailContentMode
            ) else {
                throw APIClientError.invalidResponse
            }

            let display: LocalImageDerivative
            if let avif = highestQualityAVIFWithinBudget(
                displayImage,
                qualities: StoryMediaContract.displayAVIFQualityCandidates,
                maxByteSize: StoryMediaContract.maximumImageDisplayDerivativeBytes
            ) {
                display = LocalImageDerivative(
                    data: avif,
                    contentType: "image/avif",
                    width: displayImage.width,
                    height: displayImage.height
                )
            } else if let webp = try highestQualityWebPWithinBudget(
                displayImage,
                qualities: StoryMediaContract.displayWebPQualityCandidates,
                maxByteSize: StoryMediaContract.maximumImageDisplayDerivativeBytes
            ) {
                display = LocalImageDerivative(
                    data: webp,
                    contentType: "image/webp",
                    width: displayImage.width,
                    height: displayImage.height
                )
            } else {
                throw APIClientError.invalidResponse
            }
            guard let thumbnailData = try highestQualityWebPWithinBudget(
                thumbnailImage,
                qualities: StoryMediaContract.thumbnailWebPQualityCandidates,
                maxByteSize: StoryMediaContract.maximumImageThumbnailDerivativeBytes
            ) else {
                throw APIClientError.invalidResponse
            }
            let thumbnail = LocalImageDerivative(
                data: thumbnailData,
                contentType: "image/webp",
                width: thumbnailImage.width,
                height: thumbnailImage.height
            )
            let thumbHash = try encodeThumbHash(thumbnailImage)
            return LocalImageDerivativeSet(
                display: display,
                thumbnail: thumbnail,
                thumbHash: thumbHash
            )
        }.value
    }

    private static func highestQualityAVIFWithinBudget(
        _ image: CGImage,
        qualities: [CGFloat],
        maxByteSize: Int
    ) -> Data? {
        for quality in qualities {
            guard let data = encodeAVIF(image, quality: quality) else {
                return nil
            }

            if data.count <= maxByteSize {
                return data
            }
        }

        return nil
    }

    private static func highestQualityWebPWithinBudget(
        _ image: CGImage,
        qualities: [Double],
        maxByteSize: Int
    ) throws -> Data? {
        for quality in qualities {
            let data = try encodeWebP(image, quality: quality)

            if data.count <= maxByteSize {
                return data
            }
        }

        return nil
    }

    private static func encodeAVIF(_ image: CGImage, quality: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            "public.avif" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination), output.length > 0 else {
            return nil
        }
        return output as Data
    }

    private static func encodeWebP(_ image: CGImage, quality: Double) throws -> Data {
        guard let data = SDImageWebPCoder.shared.encodedData(
            with: UIImage(cgImage: image),
            format: .webP,
            options: [.encodeCompressionQuality: quality]
        ), !data.isEmpty else {
            throw APIClientError.invalidResponse
        }
        return data
    }

    private static func encodeThumbHash(_ image: CGImage) throws -> String {
        let width = 18
        let height = 32
        var rgba = Data(count: width * height * 4)
        let rendered = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else {
            throw APIClientError.invalidResponse
        }
        return rgbaToThumbHash(w: width, h: height, rgba: rgba)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
final class PendingStoryUploadStore: ObservableObject {
    static let recoveredCompletionAvailable = Notification.Name("UBEYE.storyUploadRecovered")
    @Published private(set) var uploads: [PendingStoryUpload] = []
    @Published private var batchStates: [String: StoryUploadBatchProgress] = [:]

    @Published private(set) var isRestoring = true
    private var restorationSucceeded = false
    private let restorationInterval = MediaPerformance.beginInterval("pending_upload_restore")
    private let restorationTask: Task<PendingStoryUploadManifest?, Never>
    private enum DeferredMutation {
        case beginBatch(String, Int, String?)
        case finishBatch(String)
        case remove(String)
    }
    private var deferredMutations: [DeferredMutation] = []
    private let manifestWriter = StoryUploadManifestWriter()
    private var persistenceTask: Task<Bool, Never>?
    private weak var sessionAPI: APIClient?
    private var sessionObserver: AnyCancellable?
    private var sessionIdentity: String?
    private var sessionGeneration = UUID()
    @Published private(set) var activeOwnerScope: String?
    private var activeUploadTasks: [String: Task<StoryUploadResponse, Error>] = [:]
    private var activeUploadGenerations: [String: UUID] = [:]
    private let fileManager: FileManager
    private let rootURL: URL
    private let filesURL: URL
    private let manifestURL: URL
    private let recoveredReceiptsURL: URL
    private let receiptStore = StoryUploadReceiptStore()
    private let maxVideoDurationSeconds = 120
    private var automaticallyResumedUploadIds = Set<String>()
    private var draftVideoTransfers: [String: StoryDraftVideoTransfer] = [:]
    private var draftImageTransfers: [String: StoryDraftImageTransfer] = [:]
    private let preparationPermits = StoryUploadPermitPool.videoPreparation
    private let videoTransferPermits = StoryUploadPermitPool.videoTransfer
    private let photoTransferPermits = StoryUploadPermitPool.photoTransfer
    private let videoPreparer: (URL, StoryVideoUpload.Source, StoryAdaptiveEncodingContext) async throws -> PreparedStoryVideo

    init(fileManager: FileManager = .default, storageRoot: URL? = nil,
         manifestLoader: @escaping @Sendable (URL) -> PendingStoryUploadManifest? = { @Sendable url in StoryUploadManifestLoader.load(url) },
         videoPreparer: ((URL, StoryVideoUpload.Source, StoryAdaptiveEncodingContext) async throws -> PreparedStoryVideo)? = nil) {
        self.videoPreparer = videoPreparer ?? { url, source, context in
            try await StoryVideoUploadNormalizer.prepare(url: url, source: source,
                maxDurationSeconds: StoryMediaContract.maximumVideoDurationSeconds, adaptiveEncoding: context)
        }
        self.fileManager = fileManager
        rootURL = storageRoot ?? fileManager
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UBEYE", isDirectory: true)
            .appendingPathComponent("pending-story-uploads", isDirectory: true)
        filesURL = rootURL.appendingPathComponent("files", isDirectory: true)
        manifestURL = rootURL.appendingPathComponent("uploads.json")
        recoveredReceiptsURL = rootURL.appendingPathComponent("recovered-completions.json")
        let url = manifestURL
        restorationTask = Task.detached(priority: .utility) { manifestLoader(url) }
        Task { [weak self] in _ = await self?.awaitRestoration() }
    }

    /// Bind before restoring authentication so sign-out and origin/account changes
    /// synchronously fence tasks before any request can use replacement credentials.
    func activateSession(api: APIClient) {
        if sessionAPI !== api {
            sessionAPI = api
            sessionObserver = NotificationCenter.default.publisher(
                for: APIClient.mediaUploadSessionDidChange, object: api
            ).sink { [weak self, weak api] _ in
                // APIClient's session setters are isolated to the main actor.
                MainActor.assumeIsolated {
                    guard let self, let api else { return }
                    self.activateSession(api: api)
                }
            }
        }
        let identity = "\(api.feedSessionIdentity)|\(api.accountScope ?? "anonymous")"
        guard identity != sessionIdentity else { return }
        let previouslyOwned = activeOwnerScope != nil
        sessionIdentity = identity
        sessionGeneration = UUID()
        activeOwnerScope = api.accountScope
        recoveryTask?.cancel()
        recoveryTask = nil
        automaticallyResumedUploadIds.removeAll()
        for (id, task) in activeUploadTasks {
            task.cancel()
            Task { await BackgroundTusUploadTransport.shared.cancelTransfer(attemptID: id) }
        }
        for transfer in draftImageTransfers.values { transfer.ownership.cancel() }
        for transfer in draftVideoTransfers.values {
            transfer.ownership.onProgress = nil
            transfer.ownership.cancel()
        }
        // Restoring owns the first manifest write. Authentication may change
        // several times while disk IO is pending; apply only the current scope.
        guard !isRestoring, restorationSucceeded else { return }
        applySessionOwnership(previouslyOwned: previouslyOwned)
        persist()
    }

    private func applySessionOwnership(previouslyOwned: Bool) {
        // Keep the authoritative bytes and prepared lease. Only their owner can
        // recover them after signing back in; credentials never persist in a manifest.
        for index in uploads.indices {
            let visible = isVisibleOwner(uploads[index].ownerScope)
            if !visible, previouslyOwned || activeOwnerScope != nil {
                let id = uploads[index].id
                Task { await BackgroundTusUploadTransport.shared.cancelTransfer(attemptID: id) }
            }
            if (!visible || activeUploadIDs.contains(uploads[index].id)), uploads[index].state != .failed {
                uploads[index].state = .paused
                uploads[index].errorMessage = visible
                    ? "Upload paused. We’ll resume when your connection is ready."
                    : "Upload paused. Sign in to the account that started it to resume."
                uploads[index].estimatedRemainingSeconds = nil
                uploads[index].nextRetryAt = visible ? Date() : nil
            } else if visible, uploads[index].state == .paused,
                      uploads[index].errorMessage?.hasPrefix("Upload paused. Sign in") == true {
                uploads[index].nextRetryAt = Date()
            }
        }
    }

    private func isVisibleOwner(_ scope: String?) -> Bool {
        guard let scope, let activeOwnerScope else { return false }
        return scope == activeOwnerScope
    }

    private func checkUploadSession(_ upload: PendingStoryUpload, api: APIClient) throws {
        try Task.checkCancellation()
        guard let owner = upload.ownerScope, owner == api.accountScope,
              owner == activeOwnerScope else { throw APIClientError.missingAuth }
        if let generation = activeUploadGenerations[upload.id], generation != sessionGeneration {
            throw CancellationError()
        }
        guard uploads.contains(where: { $0.id == upload.id && $0.ownerScope == owner }) else {
            throw CancellationError()
        }
    }

    private func stagingScope(api: APIClient?, draftScope: String? = nil) throws -> String? {
        if let api {
            activateSession(api: api)
            guard let owner = api.accountScope else { throw APIClientError.missingAuth }
            guard draftScope == nil || draftScope == owner else { throw CancellationError() }
            return owner
        }
        return activeOwnerScope ?? draftScope
    }

    private func checkStagingSession(generation: UUID, scope: String?) throws {
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw CancellationError() }
        if sessionIdentity != nil, scope != activeOwnerScope { throw CancellationError() }
    }

    var visibleUploads: [PendingStoryUpload] {
        uploads.filter { isVisibleOwner($0.ownerScope) }.sorted { $0.createdAt < $1.createdAt }
    }

    var latestVisibleUpload: PendingStoryUpload? {
        visibleUploads.last
    }

    var latestBatchSummary: PendingStoryUploadBatchSummary? {
        // A batch remains visible between early completions and the next item
        // being staged. Unstaged items are never inferred to be completed.
        guard let batch = batchStates.values
            .filter({ state in
                isVisibleOwner(state.ownerScope) &&
                    (!state.preparationFinished || uploads.contains { $0.batchId == state.id })
            })
            .max(by: { $0.createdAt < $1.createdAt }) else { return nil }
        let batchUploads = visibleUploads
            .filter { $0.batchId == batch.id }
            .sorted { ($0.batchPosition ?? Int.max) < ($1.batchPosition ?? Int.max) }
        return PendingStoryUploadBatchSummary(
            id: batch.id,
            totalCount: batch.totalCount,
            completedCount: batch.completedCount,
            failedCount: batchUploads.filter(\.isFailed).count,
            unavailableCount: batch.unavailableCount,
            progress: batch.progress,
            uploads: batchUploads
        )
    }

    func beginBatch(_ batchId: String, totalCount: Int, api: APIClient? = nil) {
        if let api { activateSession(api: api) }
        guard totalCount > 0 else { return }
        if isRestoring {
            deferredMutations.append(.beginBatch(batchId, totalCount, activeOwnerScope))
            return
        }
        guard restorationSucceeded else { return }
        applyBeginBatch(batchId, totalCount: totalCount, ownerScope: activeOwnerScope)
        persist()
    }

    private func applyBeginBatch(_ batchId: String, totalCount: Int, ownerScope: String?) {
        guard batchStates[batchId] == nil else { return }
        batchStates[batchId] = StoryUploadBatchProgress(id: batchId, totalCount: totalCount)
        batchStates[batchId]?.ownerScope = ownerScope
    }

    func createImageUpload(
        upload: StoryImageUpload,
        contentMode: StoryImageContentMode,
        draftTransfer: StoryDraftImageTransfer? = nil,
        draft: PendingStoryUploadDraft,
        textOverlays: [StoryTextOverlay],
        submittedAt: Date? = nil,
        batchId: String? = nil,
        batchPosition: Int? = nil,
        batchCount: Int? = nil,
        api: APIClient? = nil
    ) async throws -> PendingStoryUpload {
        let owner = try stagingScope(api: api, draftScope: draftTransfer?.accountScope)
        let generation = sessionGeneration
        try await awaitRestoration(generation: generation, scope: owner)
        try ensureDirectories()
        if let draftTransfer {
            guard draftTransfer.sourceChecksum == upload.sourceChecksum,
                  draftTransfer.byteSize == Int64(upload.data.count), !draftTransfer.ownership.isSubmitted,
                  !draftTransfer.ownership.isCancelled else {
                throw APIClientError.invalidResponse
            }
        }
        let id = draftTransfer.map { "pending-story-\($0.clientUploadId)" } ?? Self.makePendingId()
        let fileExtension = (upload.fileName as NSString).pathExtension.isEmpty
            ? "jpg"
            : (upload.fileName as NSString).pathExtension
        let mediaURL = filesURL.appendingPathComponent("\(id).\(fileExtension)")
        try await StoryUploadFileIO.write(upload.data, to: mediaURL)
        do { try checkStagingSession(generation: generation, scope: owner) }
        catch { await StoryUploadFileIO.remove([mediaURL]); throw error }

        var pending = PendingStoryUpload(
            id: id,
            batchId: batchId,
            batchPosition: batchPosition,
            batchCount: batchCount,
            assetKind: .image,
            pipeline: .imageDirectBlob,
            mediaFileURL: mediaURL,
            thumbnailFileURL: mediaURL,
            fileName: upload.fileName,
            mimeType: upload.mimeType,
            durationMs: nil,
            imageContentMode: contentMode,
            textOverlays: textOverlays,
            draft: draft,
            createdAt: Date(),
            updatedAt: Date(),
            state: .queued,
            progress: 0.05,
            retryCount: 0,
            errorMessage: nil,
            preparedVideoUpload: nil
        )
        pending.submittedAt = submittedAt
        pending.preparedSourceChecksum = upload.sourceChecksum
        pending.ownerScope = owner
        pending.imageUploadAccountScope = owner
        do { pending.preparedSourceFingerprint = try await StoryUploadFileFingerprint.read(mediaURL) }
        catch { await StoryUploadFileIO.remove([mediaURL]); throw error }
        try checkStagingSession(generation: generation, scope: owner)
        guard await upsert(pending).value else {
            remove(id: id)
            throw CocoaError(.fileWriteUnknown)
        }
        try checkStagingSession(generation: generation, scope: owner)
        guard self.upload(id: id) != nil else { throw CancellationError() }
        if let draftTransfer {
            draftTransfer.ownership.own(draftTransfer.task)
            draftTransfer.ownership.promote()
            draftImageTransfers[id] = draftTransfer
            MediaPerformance.mark("image_upload_phase attempt=\(id) phase=draft_handoff bytes=\(draftTransfer.byteSize)")
        }
        MediaImageCache.shared.preheat([mediaURL], limit: 1)
        return pending
    }

    func createVideoUpload(
        sourceURL: URL,
        preparedChecksum: String? = nil,
        thumbnailData: Data,
        durationMs: Int?,
        draft: PendingStoryUploadDraft,
        textOverlays: [StoryTextOverlay],
        batchId: String? = nil,
        batchPosition: Int? = nil,
        batchCount: Int? = nil,
        api: APIClient? = nil
    ) async throws -> PendingStoryUpload {
        let owner = try stagingScope(api: api)
        let generation = sessionGeneration
        try await awaitRestoration(generation: generation, scope: owner)
        let id = Self.makePendingId()
        let fileExtension = sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension
        let mediaURL = filesURL.appendingPathComponent("\(id).\(fileExtension)")
        let thumbnailDestinationURL = filesURL.appendingPathComponent("\(id)-thumbnail.jpg")
        let thumbnailURL = try await StoryUploadFileIO.stageVideo(
            sourceURL: sourceURL,
            destinationURL: mediaURL,
            thumbnailData: thumbnailData,
            thumbnailURL: thumbnailDestinationURL
        )

        let pending = PendingStoryUpload(
            id: id,
            batchId: batchId,
            batchPosition: batchPosition,
            batchCount: batchCount,
            assetKind: .video,
            pipeline: .videoTus,
            mediaFileURL: mediaURL,
            thumbnailFileURL: thumbnailURL,
            fileName: sourceURL.lastPathComponent.isEmpty ? "story-video.mp4" : sourceURL.lastPathComponent,
            mimeType: nil,
            durationMs: durationMs,
            imageContentMode: nil,
            textOverlays: textOverlays,
            draft: draft,
            createdAt: Date(),
            updatedAt: Date(),
            state: .queued,
            progress: 0.08,
            retryCount: 0,
            errorMessage: nil,
            preparedVideoUpload: nil
        )
        do { try checkStagingSession(generation: generation, scope: owner) }
        catch { await StoryUploadFileIO.remove([mediaURL, thumbnailURL]); throw error }
        var verifiedPending = pending
        verifiedPending.ownerScope = owner
        if let preparedChecksum {
            verifiedPending.preparedSourceChecksum = preparedChecksum
            do { verifiedPending.preparedSourceFingerprint = try await StoryUploadFileFingerprint.read(mediaURL) }
            catch {
                await StoryUploadFileIO.remove([mediaURL, thumbnailURL])
                throw error
            }
        }
        try checkStagingSession(generation: generation, scope: owner)
        guard await upsert(verifiedPending).value else {
            remove(id: id)
            throw CocoaError(.fileWriteUnknown)
        }
        try checkStagingSession(generation: generation, scope: owner)
        guard self.upload(id: id) != nil else { throw CancellationError() }
        MediaImageCache.shared.preheat([thumbnailURL].compactMap { $0 }, limit: 1)
        return verifiedPending
    }

    /// Takes ownership before exports, hashing or poster generation. The raw
    /// source and immutable draft survive composer dismissal and process exit.
    func createSubmittedVideoUpload(
        sourceURL: URL, source: StoryVideoUpload.Source,
        preparedVideo: PreparedStoryVideo? = nil,
        draftUpload: StoryDraftVideoUpload? = nil,
        draftTransfer: StoryDraftVideoTransfer? = nil,
        draft: PendingStoryUploadDraft, textOverlays: [StoryTextOverlay],
        submittedAt: Date = Date(), batchId: String? = nil,
        batchPosition: Int? = nil, batchCount: Int? = nil, api: APIClient? = nil
    ) async throws -> PendingStoryUpload {
        let owner = try stagingScope(api: api)
        let generation = sessionGeneration
        try await awaitRestoration(generation: generation, scope: owner)
        if let api, let draftTransfer {
            guard api.authToken == draftTransfer.account, api.baseURLString == draftTransfer.origin else {
                throw CancellationError()
            }
        }
        let clientId = draftUpload?.clientUploadId ?? draftTransfer?.clientUploadId
        let id = clientId.map { "pending-story-\($0)" } ?? Self.makePendingId()
        let sourceToStage = preparedVideo?.url ?? sourceURL
        if let draftUpload {
            guard sourceToStage == draftUpload.video.url,
                  try await StoryUploadFileFingerprint.read(sourceToStage) == draftUpload.fingerprint else {
                throw APIClientError.invalidResponse
            }
        }
        if let draftTransfer {
            guard !draftTransfer.ownership.isSubmitted, !draftTransfer.ownership.isCancelled,
                  preparedVideo?.url == draftTransfer.video.url,
                  try await StoryUploadFileFingerprint.read(sourceToStage) == draftTransfer.fingerprint else {
                throw APIClientError.invalidResponse
            }
        }
        let destination = filesURL.appendingPathComponent("\(id).\(sourceToStage.pathExtension.isEmpty ? "mp4" : sourceToStage.pathExtension)")
        try await StoryUploadFileIO.stageFile(source: sourceToStage, destination: destination)
        do { try checkStagingSession(generation: generation, scope: owner) }
        catch { await StoryUploadFileIO.remove([destination]); throw error }
        let pending = PendingStoryUpload(
            id: id, batchId: batchId, batchPosition: batchPosition, batchCount: batchCount,
            assetKind: .video, pipeline: .videoTus, mediaFileURL: destination,
            thumbnailFileURL: nil, fileName: sourceToStage.lastPathComponent, mimeType: nil,
            durationMs: preparedVideo?.durationMs, imageContentMode: nil,
            textOverlays: textOverlays, draft: draft, createdAt: Date(), updatedAt: Date(),
            state: .queued, progress: 0.05, retryCount: 0, errorMessage: nil,
            preparedVideoUpload: draftUpload?.upload,
            ownerScope: owner,
            preparedSourceChecksum: draftUpload?.checksum,
            preparedSourceFingerprint: draftUpload == nil ? nil : try await StoryUploadFileFingerprint.read(destination),
            requiresVideoPreparation: preparedVideo == nil,
            videoSource: source, submittedAt: submittedAt,
            preuploadedVideoSessionId: draftUpload?.upload.uploadSessionId,
            preuploadedBlobUploadId: draftUpload?.blobUploadId
        )
        try checkStagingSession(generation: generation, scope: owner)
        guard await upsert(pending).value else {
            remove(id: id)
            await StoryUploadFileIO.remove([destination])
            throw CocoaError(.fileWriteUnknown)
        }
        try checkStagingSession(generation: generation, scope: owner)
        guard self.upload(id: id) != nil else { throw CancellationError() }
        if let draftTransfer {
            draftVideoTransfers[id] = draftTransfer
            draftTransfer.ownership.own(draftTransfer.task)
            draftTransfer.ownership.promote()
            draftTransfer.ownership.onProgress = { [weak self] progress in
                guard let self, self.sessionGeneration == generation else { return }
                self.update(id: id, state: .uploading, progress: 0.22 + min(max(progress, 0), 1) * 0.68)
            }
            MediaPerformance.mark("video_upload_phase attempt=\(id) phase=draft_handoff bytes=\(draftTransfer.video.byteSize)")
        }
        let stagedBytes = (try? await StoryUploadFileIO.fileSize(at: destination)) ?? 0
        try checkStagingSession(generation: generation, scope: owner)
        MediaPerformance.measure("video_upload_phase attempt=\(id) phase=tap_to_staged bytes=\(stagedBytes)", since: submittedAt)
        return pending
    }

    func adoptDraftImageTransferIfNeeded(id: String, api: APIClient) async throws -> PendingStoryUpload {
        let generation = sessionGeneration
        try await awaitRestoration(generation: generation, scope: activeOwnerScope)
        guard let transfer = draftImageTransfers[id] else {
            guard let pending = upload(id: id) else { throw APIClientError.invalidResponse }
            return pending
        }
        defer {
            draftImageTransfers[id] = nil
            transfer.ownership.finish()
            Task { await StoryUploadFileIO.remove([transfer.fileURL]) }
        }
        guard api.authToken == transfer.account, api.baseURLString == transfer.origin else {
            transfer.ownership.cancel()
            _ = try? await transfer.task.value
            throw CancellationError()
        }
        let receipt: StoryDraftImageUpload
        do {
            receipt = try await withTaskCancellationHandler { try await transfer.task.value }
                onCancel: { transfer.task.cancel() }
        }
        catch {
            try Task.checkCancellation()
            guard generation == sessionGeneration else { throw CancellationError() }
            guard api.authToken == transfer.account, api.baseURLString == transfer.origin,
                  let pending = upload(id: id) else { throw CancellationError() }
            return pending // Durable local bytes remain available for an ordinary transfer.
        }
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw CancellationError() }
        guard api.authToken == transfer.account, api.baseURLString == transfer.origin,
              receipt.clientUploadId == Self.clientUploadId(for: id), receipt.upload.ok,
              receipt.upload.uploadSessionId != nil,
              receipt.upload.source?.pathname == receipt.source.pathname,
              receipt.upload.source?.contentType == receipt.source.contentType,
              receipt.source.byteSize == transfer.byteSize, receipt.source.checksum == transfer.sourceChecksum,
              let pending = upload(id: id),
              try await StoryUploadFileIO.fileSize(at: pending.mediaFileURL) == receipt.source.byteSize,
              try await verifiedSourceChecksum(for: pending) == receipt.source.checksum else {
            throw APIClientError.invalidResponse
        }
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw CancellationError() }
        guard api.authToken == transfer.account, api.baseURLString == transfer.origin,
              let index = uploads.firstIndex(where: { $0.id == id && $0.mediaFileURL == pending.mediaFileURL }) else {
            throw CancellationError()
        }
        let previous = uploads[index]
        uploads[index].preparedImageUpload = receipt.upload
        uploads[index].preuploadedImageSource = receipt.source
        uploads[index].updatedAt = Date()
        let adopted = uploads[index]
        guard await persist().value else {
            if let current = uploads.firstIndex(where: { $0.id == id }) { uploads[current] = previous; persist() }
            throw CocoaError(.fileWriteUnknown)
        }
        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
        guard upload(id: id) != nil else { throw CancellationError() }
        MediaPerformance.mark("image_upload_phase attempt=\(id) phase=draft_adopted bytes=\(receipt.source.byteSize)")
        return adopted
    }

    func adoptDraftVideoTransferIfNeeded(id: String, api: APIClient) async throws -> PendingStoryUpload {
        let generation = sessionGeneration
        try await awaitRestoration(generation: generation, scope: activeOwnerScope)
        guard let transfer = draftVideoTransfers[id] else {
            guard let pending = upload(id: id) else { throw APIClientError.invalidResponse }
            return pending
        }
        defer {
            draftVideoTransfers[id] = nil
            transfer.ownership.onProgress = nil
            transfer.ownership.finish()
            Task { await StoryUploadFileIO.remove([transfer.video.url]) }
        }
        guard api.authToken == transfer.account, api.baseURLString == transfer.origin else {
            transfer.ownership.cancel()
            _ = try? await transfer.task.value
            throw CancellationError()
        }
        let result: StoryDraftVideoUpload
        do {
            result = try await withTaskCancellationHandler { try await transfer.task.value }
                onCancel: { transfer.task.cancel() }
        }
        catch {
            // The staged source and UUID remain authoritative. Normal TUS recovery
            // can resume the same partial lease after a path change or interruption.
            try Task.checkCancellation()
            guard generation == sessionGeneration else { throw CancellationError() }
            guard api.authToken == transfer.account, api.baseURLString == transfer.origin,
                  let pending = upload(id: id) else { throw CancellationError() }
            return pending
        }
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw CancellationError() }
        guard api.authToken == transfer.account, api.baseURLString == transfer.origin,
              let previous = upload(id: id),
              result.clientUploadId == Self.clientUploadId(for: id),
              try await StoryUploadFileFingerprint.read(previous.mediaFileURL) == transfer.fingerprint,
              try await StoryUploadFileIO.sha256Hex(at: previous.mediaFileURL) == result.checksum else {
            throw APIClientError.invalidResponse
        }
        let fingerprint = try await StoryUploadFileFingerprint.read(previous.mediaFileURL)
        guard generation == sessionGeneration,
              let current = uploads.firstIndex(where: { $0.id == id && $0.mediaFileURL == previous.mediaFileURL }) else { throw CancellationError() }
        try Task.checkCancellation()
        uploads[current].preparedVideoUpload = result.upload
        uploads[current].preparedSourceChecksum = result.checksum
        uploads[current].preparedSourceFingerprint = fingerprint
        uploads[current].preuploadedVideoSessionId = result.upload.uploadSessionId
        uploads[current].preuploadedBlobUploadId = result.blobUploadId
        uploads[current].updatedAt = Date()
        let adopted = uploads[current]
        guard await persist().value else {
            if let current = uploads.firstIndex(where: { $0.id == id }) { uploads[current] = previous; persist() }
            throw CocoaError(.fileWriteUnknown)
        }
        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
        guard self.upload(id: id) != nil else { throw CancellationError() }
        MediaPerformance.mark("video_upload_phase attempt=\(id) phase=draft_adopted bytes=\(transfer.video.byteSize)")
        return adopted
    }

    func prepareVideoIfNeeded(id: String) async throws -> PendingStoryUpload {
        let generation = sessionGeneration
        try await awaitRestoration(generation: generation, scope: activeOwnerScope)
        try await preparationPermits.acquire()
        defer { preparationPermits.release() }
        guard let original = upload(id: id) else { throw APIClientError.invalidResponse }
        try checkStagingSession(generation: generation, scope: original.ownerScope)
        guard original.requiresVideoPreparation == true else { return original }
        let startedAt = Date()
        let prepared = try await videoPreparer(original.mediaFileURL, original.videoSource ?? .library,
                                               StoryAdaptiveEncodingContext.current())
        let destination: URL
        if prepared.url == original.mediaFileURL { destination = original.mediaFileURL }
        else {
            destination = filesURL.appendingPathComponent("\(id)-prepared.\(prepared.url.pathExtension.isEmpty ? "mp4" : prepared.url.pathExtension)")
            do { try await StoryUploadFileIO.stageFile(source: prepared.url, destination: destination) }
            catch { await StoryUploadFileIO.remove([prepared.url]); throw error }
            await StoryUploadFileIO.remove([prepared.url])
        }
        do { try checkStagingSession(generation: generation, scope: original.ownerScope) }
        catch {
            if destination != original.mediaFileURL { await StoryUploadFileIO.remove([destination]) }
            throw error
        }
        guard let index = uploads.firstIndex(where: { $0.id == id }) else {
            if destination != original.mediaFileURL { await StoryUploadFileIO.remove([destination]) }
            throw CancellationError()
        }
        uploads[index].mediaFileURL = destination
        uploads[index].durationMs = prepared.durationMs
        uploads[index].requiresVideoPreparation = false
        uploads[index].preparedSourceChecksum = nil
        uploads[index].preparedSourceFingerprint = nil
        uploads[index].updatedAt = Date()
        let result = uploads[index]
        guard await persist().value else {
            if let current = uploads.firstIndex(where: { $0.id == id }) { uploads[current] = original; persist() }
            if destination != original.mediaFileURL { await StoryUploadFileIO.remove([destination]) }
            throw CocoaError(.fileWriteUnknown)
        }
        try checkStagingSession(generation: generation, scope: original.ownerScope)
        guard self.upload(id: id)?.mediaFileURL == destination else { throw CancellationError() }
        // Delete the raw pathname only after its replacement is in the manifest.
        if destination != original.mediaFileURL { await StoryUploadFileIO.remove([original.mediaFileURL]) }
        MediaPerformance.measure("video_upload_phase attempt=\(id) phase=local_prepare bytes=\(prepared.byteSize) strategy=\(prepared.strategy.rawValue)", since: startedAt)
        return result
    }

    private var activeUploadIDs = Set<String>()
    private var recoveryInProgress = false
    private var recoveryTask: Task<Void, Never>?
    private var lastProgressPersistAt = Date.distantPast

    func performUpload(
        id: String,
        api: APIClient,
        onVideoUploadPrepared: ((VideoUploadResponse) -> Void)? = nil,
        onVideoRetry: ((String) -> Void)? = nil,
        onVideoPhase: ((StoryVideoUploadPhase) -> Void)? = nil,
        transferStages: StoryUploadTransferStages? = nil,
        beforeCompletion: (() async throws -> Void)? = nil
    ) async throws -> StoryUploadResponse {
        activateSession(api: api)
        try await awaitRestoration(generation: sessionGeneration, scope: activeOwnerScope)
        guard let upload = uploads.first(where: { $0.id == id }) else { throw APIClientError.invalidResponse }
        try checkUploadSession(upload, api: api)
        guard activeUploadIDs.insert(id).inserted else {
            throw APIClientError.server("This upload is already in progress.", 409)
        }
        activeUploadGenerations[id] = sessionGeneration
        let worker = Task { @MainActor in
            try await self.performOwnedUpload(id: id, api: api,
                onVideoUploadPrepared: onVideoUploadPrepared, onVideoRetry: onVideoRetry,
                onVideoPhase: onVideoPhase, transferStages: transferStages, beforeCompletion: beforeCompletion)
        }
        activeUploadTasks[id] = worker
        defer {
            activeUploadTasks[id] = nil
            activeUploadGenerations[id] = nil
            activeUploadIDs.remove(id)
            scheduleRecovery(api: api)
        }
        return try await withTaskCancellationHandler { try await worker.value }
            onCancel: { worker.cancel() }
    }

    private func performOwnedUpload(
        id: String, api: APIClient,
        onVideoUploadPrepared: ((VideoUploadResponse) -> Void)?,
        onVideoRetry: ((String) -> Void)?, onVideoPhase: ((StoryVideoUploadPhase) -> Void)?,
        transferStages: StoryUploadTransferStages?,
        beforeCompletion: (() async throws -> Void)?
    ) async throws -> StoryUploadResponse {
        guard var upload = self.upload(id: id) else { throw CancellationError() }
        try checkUploadSession(upload, api: api)
        let priorityToken = StoryUploadPriority.shared.begin()
        let backgroundTask = StoryUploadBackgroundTask(name: "story-upload-\(id)")
        defer {
            backgroundTask.end()
            StoryUploadPriority.shared.end(priorityToken)
        }

        do {
            if upload.assetKind == .image {
                upload = try await adoptDraftImageTransferIfNeeded(id: id, api: api)
            }
            if upload.assetKind == .video {
                upload = try await adoptDraftVideoTransferIfNeeded(id: id, api: api)
                upload = try await prepareVideoIfNeeded(id: id)
            }
            try checkUploadSession(upload, api: api)
            let response: StoryUploadResponse
            switch upload.pipeline {
            case .imageMultipart:
                try await transferStages?.beforeTransfer()
                try await beforeCompletion?()
                response = try await uploadImage(upload, api: api)
                transferStages?.didTransfer()
            case .imageDirectBlob:
                response = try await uploadDirectImage(upload, api: api,
                    transferStages: transferStages, beforeCompletion: beforeCompletion)
            case .videoTus:
                response = try await uploadVideo(
                    upload,
                    api: api,
                    onPrepared: onVideoUploadPrepared,
                    onRetry: onVideoRetry,
                    onPhase: onVideoPhase,
                    transferStages: transferStages,
                    beforeCompletion: beforeCompletion
                )
            }

            try checkUploadSession(upload, api: api)
            upload = self.upload(id: id) ?? upload
            let kind = upload.assetKind == .image ? "image" : "video"
            let submittedAt = upload.submittedAt ?? upload.createdAt
            let bytes = (try? await StoryUploadFileIO.fileSize(at: upload.mediaFileURL)) ?? 0
            try checkUploadSession(upload, api: api)
            MediaPerformance.measure("\(kind)_upload_phase attempt=\(id) phase=tap_to_accepted bytes=\(bytes)", since: submittedAt)
            if kind == "video" {
                let mbps = upload.retryCount == 0 ? upload.transferDurationMs.map { Double(bytes) * 8 / Double(max($0, 1)) / 1000 } : nil
                let mbpsText = mbps.map { String(format: "%.2f", $0) } ?? "unknown"
                MediaPerformance.measure("video_upload_succeeded attempt=\(id) bytes=\(bytes) retries=\(upload.retryCount) protocol=\(upload.preparedVideoUpload?.uploadProtocol ?? "unknown") effective_mbps=\(mbpsText)", since: submittedAt)
            }
            StoryUploadReadinessMeasurements.shared.accept(storyId: response.storyId,
                attempt: id, kind: upload.assetKind, submittedAt: submittedAt, bytes: bytes,
                alreadyReady: response.processingStatus == "ready" && response.moderationStatus != "pending"
                    && StoryUploadVisibilityPolicy.shouldPublishImmediately(moderationStatus: response.moderationStatus))
            MediaPerformance.flushUploadEvents()
            await cacheUploadedMedia(upload, response: response)
            try checkUploadSession(upload, api: api)
            // Install the server story on the main actor before removing its
            // local preview. A deferred registration exposes the previous story
            // for a frame, even when both thumbnails are already cached.
            if StoryUploadVisibilityPolicy.shouldPublishImmediately(moderationStatus: response.moderationStatus) {
                NotificationCenter.default.post(name: .storyUploadDidRegister, object: response)
            }
            reconcile(id: id)
            return response
        } catch {
            if upload.assetKind == .video {
                MediaPerformance.measure("video_upload_failed attempt=\(id) bytes=\((try? await StoryUploadFileIO.fileSize(at: upload.mediaFileURL)) ?? 0) reason=\(StoryVideoUploadAttempt.sanitizedDiagnostic(error.localizedDescription))", since: upload.submittedAt ?? upload.createdAt)
                MediaPerformance.flushUploadEvents()
            }
            if activeUploadGenerations[id] == sessionGeneration, upload.ownerScope == activeOwnerScope {
                markFailed(id: id, error: error)
            }
            throw error
        }
    }

    func retry(id: String, api: APIClient) async throws -> StoryUploadResponse {
        activateSession(api: api)
        try await awaitRestoration(generation: sessionGeneration, scope: activeOwnerScope)
        guard let pending = upload(id: id) else { throw APIClientError.invalidResponse }
        try checkUploadSession(pending, api: api)
        guard !activeUploadIDs.contains(id) else { throw APIClientError.server("This upload is already in progress.", 409) }
        if let index = uploads.firstIndex(where: { $0.id == id }) { uploads[index].nextRetryAt = nil }
        automaticallyResumedUploadIds.remove(id)
        update(id: id, state: .queued, progress: 0.04, errorMessage: nil, incrementsRetry: true)
        return try await performUpload(id: id, api: api)
    }

    func resumeInterruptedUploads(api: APIClient) async -> [StoryUploadResponse] {
        activateSession(api: api)
        let generation = sessionGeneration
        guard await awaitRestoration(), !Task.isCancelled, generation == sessionGeneration,
              activeOwnerScope != nil, !recoveryInProgress, NetworkQualityMonitor.shared.isConnected else { return [] }
        recoveryInProgress = true
        defer { recoveryInProgress = false; scheduleRecovery(api: api) }
        await BackgroundTusUploadTransport.shared.prepareForRecovery()
        guard generation == sessionGeneration else { return [] }
        let interrupted = uploads.filter {
            isVisibleOwner($0.ownerScope) &&
            ($0.state == .recovering ||
                $0.state == .paused ||
                ($0.state == .failed && $0.errorMessage?.hasPrefix("Upload interrupted.") == true)) &&
            !activeUploadIDs.contains($0.id) && ($0.nextRetryAt ?? .distantPast) <= Date() &&
            !$0.mediaFileURL.path.isEmpty &&
            automaticallyResumedUploadIds.insert($0.id).inserted
        }
        var responses: [StoryUploadResponse] = []

        for upload in interrupted {
            guard generation == sessionGeneration else { break }
            update(
                id: upload.id,
                state: .recovering,
                progress: upload.displayProgress,
                errorMessage: nil,
                incrementsRetry: true
            )
            do {
                let response = try await performUpload(id: upload.id, api: api)
                // Persist against the original owner even if authentication changes
                // during the receipt write; presentation consumes only that scope.
                await recordRecoveredCompletion(response, ownerScope: upload.ownerScope)
                guard generation == sessionGeneration else { break }
                responses.append(response)
            } catch {
                automaticallyResumedUploadIds.remove(upload.id)
                // performUpload already classifies and persists the failure. A
                // rejected/invalid upload must never become an automatic retry.
                MediaPerformance.mark("background_upload_resume id=\(upload.id) result=failed")
            }
        }

        return responses
    }

    func waitForActiveUploadsToSettle() async {
        guard await awaitRestoration(), !Task.isCancelled else { return }
        for _ in 0..<100 {
            // Restored rows are marked recovering before a worker owns them.
            // Waiting on that status delays the very recovery that starts them.
            let hasActiveUpload = visibleUploads.contains { activeUploadIDs.contains($0.id) }
            guard !Task.isCancelled, hasActiveUpload else {
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    func takeRecoveredCompletions(api: APIClient) async -> [StoryUploadResponse] {
        activateSession(api: api)
        let generation = sessionGeneration
        guard await awaitRestoration(), !Task.isCancelled, generation == sessionGeneration,
              let owner = activeOwnerScope else { return [] }
        let responses = await receiptStore.take(from: recoveredReceiptsURL, ownerScope: owner)
        guard generation == sessionGeneration else {
            // A scope change while filesystem IO ran must not lose or present
            // the previous owner's completion receipt.
            for response in responses { _ = await receiptStore.append(response, ownerScope: owner, to: recoveredReceiptsURL) }
            return []
        }
        return responses
    }

    func remove(id: String) {
        if isRestoring { deferredMutations.append(.remove(id)); return }
        guard restorationSucceeded else { return }
        activeUploadTasks[id]?.cancel()
        Task { await BackgroundTusUploadTransport.shared.cancelTransfer(attemptID: id) }
        guard let upload = uploads.first(where: { $0.id == id }) else {
            return
        }

        if let transfer = draftImageTransfers.removeValue(forKey: id) {
            transfer.ownership.cancel()
            Task { _ = try? await transfer.task.value; await StoryUploadFileIO.remove([transfer.fileURL]) }
        }
        if let transfer = draftVideoTransfers.removeValue(forKey: id) {
            transfer.ownership.onProgress = nil
            transfer.ownership.cancel()
            Task { _ = try? await transfer.task.value; await StoryUploadFileIO.remove([transfer.video.url]) }
        }
        if let batchId = upload.batchId { batchStates[batchId]?.remove(upload.id) }
        removeFiles(for: upload)
        automaticallyResumedUploadIds.remove(id)
        uploads.removeAll { $0.id == id }
        if uploads.isEmpty { recoveryTask?.cancel(); recoveryTask = nil }
        persist()
    }

    func upload(id: String) -> PendingStoryUpload? {
        uploads.first { $0.id == id }
    }

    func finishBatchPreparation(_ batchId: String) {
        if isRestoring { deferredMutations.append(.finishBatch(batchId)); return }
        guard restorationSucceeded else { return }
        // Positions and the selected total stay fixed after transfers start.
        batchStates[batchId]?.preparationFinished = true
        persist()
    }

    func feedByMergingPendingUploads(into feed: MobileFeedResponse) -> MobileFeedResponse {
        let pendingCards = visibleUploads.map { upload in
            storyCard(for: upload, owner: feed.myStory.owner)
        }

        guard !pendingCards.isEmpty else {
            return feed
        }

        let mergedItems = PendingStoryMergePolicy.merge(
            base: feed.myStory.items,
            pending: pendingCards,
            id: \StoryCard.id
        )
        let latestItem = mergedItems.last
        let latestThumbnailUrl = latestItem?.cardThumbnailUrl
        let myStory = MyStorySummary(
            owner: feed.myStory.owner,
            hasActiveStory: true,
            liveCount: max(feed.myStory.liveCount, mergedItems.count),
            latestThumbnailUrl: latestThumbnailUrl,
            latestAssetKind: latestItem?.assetKind,
            latestTextOverlays: latestItem?.textOverlays ?? [],
            expiresSoonLabel: feed.myStory.expiresSoonLabel,
            items: mergedItems,
            hasMoreItems: feed.myStory.hasMoreItems,
            latestUploadedAt: feed.myStory.latestUploadedAt
        )

        return MobileFeedResponse(
            ok: feed.ok,
            session: feed.session,
            followingProfiles: feed.followingProfiles,
            followingStories: feed.followingStories,
            followingTimelineStories: feed.followingTimelineStories,
            nextCursor: feed.nextCursor,
            discoverTiles: feed.discoverTiles,
            initialStoryStacks: feed.initialStoryStacks,
            suggestedAccounts: feed.suggestedAccounts,
            myStory: myStory,
            initialPlaybackDescriptors: feed.initialPlaybackDescriptors
        )
    }

    func storyStackByMergingPendingUploads(
        into stack: StoryStack?,
        account: MobileAccount?
    ) -> StoryStack? {
        guard stack != nil || !visibleUploads.isEmpty else {
            return nil
        }

        let base = stack ?? StoryStack(
            id: "my-story",
            creatorId: account?.email ?? "me",
            creator: account?.displayName ?? "My Story",
            handle: account?.handle ?? "",
            avatarUrl: account?.avatarUrl,
            items: []
        )
        let pendingItems = visibleUploads.map(stackItem(for:))
        let mergedItems = PendingStoryMergePolicy.merge(
            base: base.items,
            pending: pendingItems,
            id: \StoryStackItem.id
        )

        return StoryStack(
            id: base.id,
            creatorId: base.creatorId,
            creator: base.creator,
            handle: base.handle,
            avatarUrl: base.avatarUrl,
            items: mergedItems
        )
    }

    static func isPendingStoryId(_ id: String) -> Bool {
        PendingStoryUploadIDPolicy.isPending(id)
    }

    private func uploadImage(_ upload: PendingStoryUpload, api: APIClient) async throws -> StoryUploadResponse {
        update(id: upload.id, state: .uploading, progress: 0.18)
        guard let imageUpload = await StoryImageUpload.prepare(
            fileURL: upload.mediaFileURL,
            fallbackFileName: upload.fileName
        ) else {
            throw APIClientError.invalidResponse
        }

        try checkUploadSession(upload, api: api)
        let response = try await api.uploadImageStory(
            upload: imageUpload,
            caption: upload.draft.caption,
            brandTags: upload.draft.brandTags,
            textOverlay: upload.draft.textOverlay,
            textOverlayPositionX: upload.draft.textOverlayPositionX,
            textOverlayPositionY: upload.draft.textOverlayPositionY,
            linkLabel: upload.draft.linkLabel,
            linkUrl: upload.draft.linkUrl,
            linkOverlayPositionX: upload.draft.linkOverlayPositionX,
            linkOverlayPositionY: upload.draft.linkOverlayPositionY,
            quoteReplyId: upload.draft.quoteReplyId,
            quoteReplyPositionX: upload.draft.quoteReplyPositionX,
            quoteReplyPositionY: upload.draft.quoteReplyPositionY
        )
        try checkUploadSession(upload, api: api)
        update(id: upload.id, state: .completing, progress: 1)
        return response
    }

    private func uploadDirectImage(_ upload: PendingStoryUpload, api: APIClient,
                                   transferStages: StoryUploadTransferStages? = nil,
                                   beforeCompletion: (() async throws -> Void)? = nil) async throws -> StoryUploadResponse {
        try checkUploadSession(upload, api: api)
        let startedAt = Date()
        let generation = sessionGeneration
        let accountScope = api.accountScope
        var phase = "prepare"
        do {
            update(id: upload.id, state: .uploading, progress: 0.12)
            let byteSize = try fileSize(upload.mediaFileURL)
            let prepareStartedAt = Date()
            let preparedUpload: ImageUploadResponse
            if let previous = upload.preparedImageUpload { preparedUpload = previous }
            else {
                preparedUpload = try await api.prepareImageStoryUpload(
                    fileName: upload.fileName.isEmpty ? "story-photo.jpg" : upload.fileName,
                    contentType: upload.mimeType ?? "image/jpeg", byteSize: byteSize,
                    displayContentType: "image/avif", clientUploadId: Self.clientUploadId(for: upload.id))
                try checkUploadSession(upload, api: api)
                guard accountScope == api.accountScope,
                      let index = uploads.firstIndex(where: { $0.id == upload.id }) else { throw CancellationError() }
                uploads[index].preparedImageUpload = preparedUpload
                uploads[index].imageUploadAccountScope = accountScope
                guard await persist().value else { throw CocoaError(.fileWriteUnknown) }
            }
            let provider = preparedUpload.storageProvider ?? "vercel-blob"
            MediaPerformance.measure(
                "image_upload_phase attempt=\(upload.id) phase=prepare bytes=\(byteSize) provider=\(provider)",
                since: prepareStartedAt
            )
            guard let sourcePart = preparedUpload.source,
                  byteSize <= sourcePart.maxSizeBytes else {
                throw APIClientError.invalidResponse
            }

            try checkUploadSession(upload, api: api)
            guard accountScope == api.accountScope else { throw CancellationError() }
            phase = "source_upload"
            update(id: upload.id, state: .uploading, progress: 0.30)
            let transferStartedAt = Date()
            let sourceUpload: PreparedImageDerivativeUpload
            let effectiveMbpsText: String
            if let receipt = upload.preuploadedImageSource,
               receipt.pathname == sourcePart.pathname, receipt.byteSize == byteSize,
               receipt.checksum == (try await verifiedSourceChecksum(for: upload)) {
                sourceUpload = receipt
                effectiveMbpsText = "preuploaded"
                transferStages?.didTransfer()
            } else {
                async let uploadResult: Void = transferImageFile(upload, byteSize: byteSize,
                    part: sourcePart, api: api, generation: generation, stages: transferStages)
                async let checksum = verifiedSourceChecksum(for: upload)
                async let pixelSize = StoryUploadFileIO.imagePixelSize(at: upload.mediaFileURL)
                let (_, resolvedChecksum, resolvedPixelSize) = try await (uploadResult, checksum, pixelSize)
                try checkUploadSession(upload, api: api)
                guard accountScope == api.accountScope else { throw CancellationError() }
                let transferDurationMs = max(Int(Date().timeIntervalSince(transferStartedAt) * 1_000), 1)
                effectiveMbpsText = String(format: "%.2f", Double(byteSize) * 8 / Double(transferDurationMs) / 1_000)
                sourceUpload = PreparedImageDerivativeUpload(pathname: sourcePart.pathname, contentType: sourcePart.contentType,
                    byteSize: byteSize, checksum: resolvedChecksum, width: resolvedPixelSize?.width, height: resolvedPixelSize?.height)
                guard let index = uploads.firstIndex(where: { $0.id == upload.id }) else { throw CancellationError() }
                uploads[index].preuploadedImageSource = sourceUpload
                guard await persist().value else { throw CocoaError(.fileWriteUnknown) }
            }
            MediaPerformance.measure("image_upload_phase attempt=\(upload.id) phase=source_upload bytes=\(byteSize) provider=\(provider) effective_mbps=\(effectiveMbpsText)", since: transferStartedAt)
            update(id: upload.id, state: .uploading, progress: 0.88)

            phase = "complete"
            try await beforeCompletion?()
            try checkUploadSession(upload, api: api)
            guard accountScope == api.accountScope else { throw CancellationError() }
            let completionStartedAt = Date()
            let response = try await api.completeImageStory(
                upload: preparedUpload,
                sourceUpload: sourceUpload,
                contentMode: upload.imageContentMode ?? .fill,
                caption: upload.draft.caption,
                brandTags: upload.draft.brandTags,
                textOverlay: upload.draft.textOverlay,
                textOverlayPositionX: upload.draft.textOverlayPositionX,
                textOverlayPositionY: upload.draft.textOverlayPositionY,
                linkLabel: upload.draft.linkLabel,
                linkUrl: upload.draft.linkUrl,
                linkOverlayPositionX: upload.draft.linkOverlayPositionX,
                linkOverlayPositionY: upload.draft.linkOverlayPositionY,
                quoteReplyId: upload.draft.quoteReplyId,
                quoteReplyPositionX: upload.draft.quoteReplyPositionX,
                quoteReplyPositionY: upload.draft.quoteReplyPositionY
            )
            try checkUploadSession(upload, api: api)
            MediaPerformance.measure(
                "image_upload_phase attempt=\(upload.id) phase=complete bytes=\(byteSize) provider=\(provider)",
                since: completionStartedAt
            )
            MediaPerformance.measure(
                "image_upload_succeeded attempt=\(upload.id) bytes=\(byteSize) provider=\(provider) effective_mbps=\(effectiveMbpsText)",
                since: startedAt
            )
            MediaPerformance.flushUploadEvents()
            update(id: upload.id, state: .completing, progress: 1)
            return response
        } catch {
            if activeUploadGenerations[upload.id] == sessionGeneration, upload.ownerScope == activeOwnerScope,
               case APIClientError.server(_, let status) = error, [403, 404, 410].contains(status),
               let index = uploads.firstIndex(where: { $0.id == upload.id }) {
                uploads[index].preparedImageUpload = nil
                uploads[index].preuploadedImageSource = nil
                persist()
            }
            MediaPerformance.measure(
                "image_upload_failed phase=\(phase) reason=\(StoryVideoUploadAttempt.sanitizedDiagnostic(error.localizedDescription))",
                since: startedAt
            )
            MediaPerformance.flushUploadEvents()
            throw error
        }
    }

    private func transferImageFile(_ upload: PendingStoryUpload, byteSize: Int64,
                                   part: ImageUploadPart, api: APIClient, generation: UUID,
                                   stages: StoryUploadTransferStages?) async throws {
        try await stages?.beforeTransfer()
        try await photoTransferPermits.acquire()
        var holdsPermit = true
        defer { if holdsPermit { photoTransferPermits.release() } }
        try checkUploadSession(upload, api: api)
        try await api.uploadImageFile(upload.mediaFileURL, byteSize: byteSize, part: part,
            onFirstBytesSent: { [weak self] in Task { @MainActor in
                guard let self, self.sessionGeneration == generation else { return }
                self.recordFirstBytes(id: upload.id)
            } })
        try checkUploadSession(upload, api: api)
        photoTransferPermits.release()
        holdsPermit = false
        stages?.didTransfer()
    }

    private func uploadVideo(
        _ upload: PendingStoryUpload,
        api: APIClient,
        onPrepared: ((VideoUploadResponse) -> Void)? = nil,
        onRetry: ((String) -> Void)? = nil,
        onPhase: ((StoryVideoUploadPhase) -> Void)? = nil,
        transferStages: StoryUploadTransferStages? = nil,
        beforeCompletion: (() async throws -> Void)? = nil
    ) async throws -> StoryUploadResponse {
        try checkUploadSession(upload, api: api)
        let generation = sessionGeneration
        update(id: upload.id, state: .uploading, progress: 0.12)
        // Only submitted, durably staged files acquire a lease. Overlap its
        // authorization with local streamability verification; no bytes are
        // transferred until verification succeeds.
        async let hasFastStart = StoryUploadFileIO.hasFastStartMoov(at: upload.mediaFileURL)
        let byteSize = try await StoryUploadFileIO.fileSize(at: upload.mediaFileURL)
        try checkUploadSession(upload, api: api)
        let preparedUploadInitial: VideoUploadResponse
        do {
            preparedUploadInitial = try await prepareVideoUpload(
                upload, byteSize: byteSize, replacing: nil, api: api
            )
        } catch {
            // A lost completion response leaves a durable local upload whose retry
            // key is already completing/completed. Reconcile that original session;
            // allocating another one would duplicate the story or fail forever.
            guard StoryUploadRecoveryPolicy.shouldResumeCompletion(error),
                  let original = upload.preparedVideoUpload,
                  original.uploadSessionId != nil else { throw error }
            onPhase?(.completeStory)
            update(id: upload.id, state: .completing, progress: 0.94)
            let checksum = try await verifiedSourceChecksum(for: upload)
            transferStages?.didTransfer()
            try await beforeCompletion?()
            return try await completeVideoUpload(upload, preparedUpload: original,
                checksum: checksum, blobUploadId: upload.preuploadedBlobUploadId,
                poster: nil, api: api)
        }
        guard try await hasFastStart else {
            throw APIClientError.server(
                "This video is not optimized for streaming. Export it again and retry.",
                400
            )
        }
        try checkUploadSession(upload, api: api)
        var preparedUpload = preparedUploadInitial
        if let resumableUpload = upload.preparedVideoUpload,
           resumableUpload.supportsDirectVideoUpload {
            MediaPerformance.mark("pending_video_upload_resume uid=\(resumableUpload.uid)")
        }
        onPrepared?(preparedUpload)

        var startedCompletion = false
        for leaseAttempt in 0..<2 {
            do {
                try checkUploadSession(upload, api: api)
                if preparedUpload.poster != nil {
                    onPhase?(.thumbnailUpload)
                    update(id: upload.id, state: .uploading, progress: 0.18)
                }

                onPhase?(.videoUpload)
                update(id: upload.id, state: .uploading, progress: 0.22)
                let uploadTarget = preparedUpload
                let posterPart = uploadTarget.poster
                let uploadUid = uploadTarget.uid
                async let uploadedPoster: PreparedImageDerivativeUpload? = prepareAndUploadVideoPoster(
                    upload: upload, part: posterPart, uploadUid: uploadUid, api: api
                )
                async let sourceChecksum = verifiedSourceChecksum(for: upload)
                let networkClass = NetworkQualityMonitor.shared.telemetryNetworkClass
                let adaptiveChunks = MediaControlConfig.shared.adaptiveUploadChunksEnabled
                let configuredLimit = Int64(MediaControlConfig.shared.uploadChunkBytes)
                let maximum = NetworkQualityMonitor.shared.isConstrained ? min(configuredLimit, 5 * 1024 * 1024)
                    : NetworkQualityMonitor.shared.isLimitedPath ? min(configuredLimit, 20 * 1024 * 1024) : configuredLimit
                let controller = AdaptiveTusChunkController(
                    maximum: adaptiveChunks ? maximum : videoUploadChunkBytes(),
                    initial: adaptiveChunks ? StoryUploadInitialChunkPolicy.bytes(maximum: maximum,
                        measuredBitsPerSecond: StoryUploadMeasurements.shared.estimate(network: networkClass))
                        : videoUploadChunkBytes(), enabled: adaptiveChunks,
                    onAccepted: { bytes, seconds in
                        Task { @MainActor [weak self] in
                            guard let self, self.sessionGeneration == generation else { return }
                            if NetworkQualityMonitor.shared.telemetryNetworkClass == networkClass {
                                StoryUploadMeasurements.shared.record(bytes: bytes, seconds: seconds, network: networkClass)
                            }
                            MediaPerformance.measure("video_upload_chunk attempt=\(upload.id) bytes=\(bytes) network_class=\(networkClass)", since: Date().addingTimeInterval(-seconds))
                        }
                    }
                )
                async let videoUpload = transferVideoFile(
                    attemptId: upload.id,
                    api: api,
                    fileURL: upload.mediaFileURL,
                    upload: uploadTarget,
                    stages: transferStages,
                    onRetry: { reason in
                        _ = Task { @MainActor [weak self] in
                            guard let self, self.sessionGeneration == generation else { return }
                            self.recordRetry(id: upload.id, reason: reason)
                            onRetry?(reason)
                        }
                    },
                    maxChunkBytes: videoUploadChunkBytes(),
                    chunkController: controller,
                    onFirstBytesSent: { [weak self] in
                        Task { @MainActor in
                            guard let self, self.sessionGeneration == generation else { return }
                            self.recordFirstBytes(id: upload.id)
                        }
                    },
                    onProgress: { progress in
                        _ = Task { @MainActor [weak self] in
                            guard let self, self.sessionGeneration == generation else { return }
                            let rate = StoryUploadMeasurements.shared.estimate(network: networkClass)
                            let remaining = rate.map { Int(ceil(Double(byteSize) * (1 - min(max(progress, 0), 1)) * 8 / $0)) }
                            self.update(
                                id: upload.id,
                                state: .uploading,
                                progress: 0.22 + min(max(progress, 0), 1) * 0.68,
                                estimatedRemainingSeconds: remaining
                            )
                        }
                    }
                )
                let (blobUploadId, checksum, poster) = try await (
                    videoUpload,
                    sourceChecksum,
                    uploadedPoster
                )

                try checkUploadSession(upload, api: api)
                // Source transfer capacity has already been released. Publication
                // order is a separate gate and must not occupy the network lane.
                try await beforeCompletion?()
                try checkUploadSession(upload, api: api)
                onPhase?(.completeStory)
                let completionStartedAt = Date()
                update(id: upload.id, state: .completing, progress: 0.94)
                startedCompletion = true
                let response = try await completeVideoUpload(upload, preparedUpload: preparedUpload,
                    checksum: checksum, blobUploadId: blobUploadId, poster: poster, api: api)
                try checkUploadSession(upload, api: api)
                MediaPerformance.measure("video_upload_phase attempt=\(upload.id) phase=complete bytes=\(byteSize)", since: completionStartedAt)
                update(id: upload.id, state: .completing, progress: 1)
                return response
            } catch {
                try checkUploadSession(upload, api: api)
                // Poster/registration failures cannot revoke a successfully sent
                // source or start another transfer after its batch gate was freed.
                let sourceError = (error as? StoryVideoSourceTransferFailure)?.underlying
                let statusCode = (sourceError as? APIClientError)?.statusCode
                let sessionIsTerminal = statusCode.map { [401, 403, 404, 410].contains($0) } == true
                guard !startedCompletion, leaseAttempt == 0, sessionIsTerminal else {
                    if sessionIsTerminal {
                        try await setPreparedVideoUpload(id: upload.id, preparedUpload: nil)
                    }
                    throw sourceError ?? error
                }

                let failedSessionId = preparedUpload.uploadSessionId
                update(id: upload.id, state: .recovering, progress: 0.12)
                recordRetry(id: upload.id, reason: "replace_upload_session")
                onRetry?("replace_upload_session")
                try await setPreparedVideoUpload(id: upload.id, preparedUpload: nil)
                preparedUpload = try await prepareVideoUpload(
                    upload,
                    byteSize: byteSize,
                    replacing: failedSessionId,
                    api: api
                )
                onPrepared?(preparedUpload)
            }
        }

        throw APIClientError.server("Could not resume this video upload.", 0)
    }

    private func completeVideoUpload(_ upload: PendingStoryUpload, preparedUpload: VideoUploadResponse,
                                     checksum: String, blobUploadId: String?,
                                     poster: PreparedImageDerivativeUpload?, api: APIClient) async throws -> StoryUploadResponse {
        try checkUploadSession(upload, api: api)
        return try await api.completeVideoStory(
            upload: preparedUpload,
            fileURL: upload.mediaFileURL,
            checksum: checksum,
            uploadId: blobUploadId,
            poster: poster,
            caption: upload.draft.caption,
            brandTags: upload.draft.brandTags,
            textOverlay: upload.draft.textOverlay,
            textOverlayPositionX: upload.draft.textOverlayPositionX,
            textOverlayPositionY: upload.draft.textOverlayPositionY,
            linkLabel: upload.draft.linkLabel,
            linkUrl: upload.draft.linkUrl,
            linkOverlayPositionX: upload.draft.linkOverlayPositionX,
            linkOverlayPositionY: upload.draft.linkOverlayPositionY,
            quoteReplyId: upload.draft.quoteReplyId,
            quoteReplyPositionX: upload.draft.quoteReplyPositionX,
            quoteReplyPositionY: upload.draft.quoteReplyPositionY,
            durationMs: upload.durationMs,
            draftSubmittedAt: upload.preuploadedVideoSessionId == nil ? nil : upload.submittedAt
        )
    }

    private func transferVideoFile(attemptId: String, api: APIClient, fileURL: URL,
                                   upload: VideoUploadResponse, stages: StoryUploadTransferStages?, onRetry: ((String) -> Void)?,
                                   maxChunkBytes: Int64, chunkController: AdaptiveTusChunkController,
                                   onFirstBytesSent: (@Sendable () -> Void)?, onProgress: ((Double) -> Void)?) async throws -> String? {
        let startedAt = Date()
        if let pending = self.upload(id: attemptId),
           let preuploadedSession = pending.preuploadedVideoSessionId,
           preuploadedSession == upload.uploadSessionId,
           let fingerprint = pending.preparedSourceFingerprint,
           try await StoryUploadFileFingerprint.read(fileURL) == fingerprint {
            MediaPerformance.mark("video_upload_draft_reused attempt=\(attemptId)")
            stages?.didTransfer()
            return pending.preuploadedBlobUploadId
        }
        guard let pending = self.upload(id: attemptId) else { throw CancellationError() }
        try await stages?.beforeTransfer()
        try await videoTransferPermits.acquire()
        var holdsPermit = true
        defer { if holdsPermit { videoTransferPermits.release() } }
        try checkUploadSession(pending, api: api)
        let result: String?
        do {
            result = try await api.uploadVideoFile(fileURL: fileURL, upload: upload, onRetry: onRetry,
                maxChunkBytes: maxChunkBytes, chunkController: chunkController,
                attemptId: attemptId,
                onFirstBytesSent: onFirstBytesSent, onProgress: onProgress)
        } catch { throw StoryVideoSourceTransferFailure(underlying: error) }
        try checkUploadSession(pending, api: api)
        videoTransferPermits.release()
        holdsPermit = false
        stages?.didTransfer()
        let duration = max(Int(Date().timeIntervalSince(startedAt) * 1000), 1)
        if let index = uploads.firstIndex(where: { $0.id == attemptId }) { uploads[index].transferDurationMs = duration }
        let bytes = (try? await StoryUploadFileIO.fileSize(at: fileURL)) ?? 0
        MediaPerformance.measure("video_upload_phase attempt=\(attemptId) phase=transfer bytes=\(bytes)", since: startedAt)
        return result
    }

    private func recordFirstBytes(id: String) {
        guard let index = uploads.firstIndex(where: { $0.id == id }),
              uploads[index].firstBytesReportedAt == nil, isVisibleOwner(uploads[index].ownerScope),
              activeUploadGenerations[id] == nil || activeUploadGenerations[id] == sessionGeneration else { return }
        uploads[index].firstBytesReportedAt = Date()
        let upload = uploads[index]
        let kind = upload.assetKind == .image ? "image" : "video"
        let bytes = upload.preparedSourceFingerprint?.byteSize ?? (try? fileSize(upload.mediaFileURL)) ?? 0
        MediaPerformance.measure("\(kind)_upload_phase attempt=\(id) phase=tap_to_first_bytes bytes=\(bytes)", since: upload.submittedAt ?? upload.createdAt)
        persist()
    }

    private func prepareAndUploadVideoPoster(upload: PendingStoryUpload, part: ImageUploadPart?,
                                             uploadUid: String, api: APIClient) async throws -> PreparedImageDerivativeUpload? {
        guard part != nil else { return nil }
        try checkUploadSession(upload, api: api)
        let fileURL = try await ensureVideoPoster(for: upload)
        try checkUploadSession(upload, api: api)
        return try await uploadVideoPoster(fileURL: fileURL, part: part, uploadUid: uploadUid, api: api, pending: upload)
    }

    private func ensureVideoPoster(for upload: PendingStoryUpload) async throws -> URL {
        let generation = sessionGeneration
        if let url = upload.thumbnailFileURL, fileManager.fileExists(atPath: url.path) { return url }
        let url = filesURL.appendingPathComponent("\(upload.id)-thumbnail.jpg")
        let startedAt = Date()
        let data = try await StoryVideoThumbnailGenerator.posterData(for: upload.mediaFileURL)
        try await StoryUploadFileIO.write(data, to: url)
        guard generation == sessionGeneration, !Task.isCancelled, isVisibleOwner(upload.ownerScope),
              let index = uploads.firstIndex(where: { $0.id == upload.id }) else {
            await StoryUploadFileIO.remove([url]); throw CancellationError()
        }
        uploads[index].thumbnailFileURL = url
        guard await persist().value else { throw CocoaError(.fileWriteUnknown) }
        guard generation == sessionGeneration, !Task.isCancelled,
              uploads.first(where: { $0.id == upload.id })?.thumbnailFileURL == url else {
            throw CancellationError()
        }
        MediaPerformance.measure("video_upload_phase attempt=\(upload.id) phase=poster_generate", since: startedAt)
        return url
    }

    private func uploadVideoPoster(
        fileURL: URL?,
        part: ImageUploadPart?,
        uploadUid: String,
        api: APIClient, pending: PendingStoryUpload
    ) async throws -> PreparedImageDerivativeUpload? {
        guard let part else {
            return nil
        }
        guard let fileURL,
              let data = await StoryUploadFileIO.data(at: fileURL),
              !data.isEmpty,
              Int64(data.count) <= part.maxSizeBytes else {
            throw APIClientError.server(
                "Could not prepare the video poster. Try a different video.",
                400
            )
        }

        let startedAt = Date()
        try checkUploadSession(pending, api: api)
        MediaPerformance.mark("pending_video_poster_upload_started uid=\(uploadUid)")
        async let pixelSize = StoryUploadFileIO.imagePixelSize(of: data)
        async let checksum = StoryUploadFileIO.sha256Hex(of: data)
        async let uploadResult = api.uploadImageData(data, part: part)
        let (resolvedPixelSize, resolvedChecksum, _) = try await (
            pixelSize,
            checksum,
            uploadResult
        )
        try checkUploadSession(pending, api: api)
        guard let resolvedPixelSize else {
            throw APIClientError.server(
                "Could not read the video poster dimensions.",
                400
            )
        }
        let provider = part.provider ?? "vercel-blob"
        MediaPerformance.measure(
            "video_upload_phase phase=poster_upload uid=\(uploadUid) bytes=\(data.count) provider=\(provider)",
            since: startedAt
        )
        MediaPerformance.mark("pending_video_poster_upload_succeeded uid=\(uploadUid)")
        return PreparedImageDerivativeUpload(
            pathname: part.pathname,
            contentType: part.contentType,
            byteSize: Int64(data.count),
            checksum: resolvedChecksum,
            width: resolvedPixelSize.width,
            height: resolvedPixelSize.height
        )
    }

    private func verifiedSourceChecksum(for upload: PendingStoryUpload) async throws -> String {
        let generation = sessionGeneration
        if let checksum = upload.preparedSourceChecksum,
           let fingerprint = upload.preparedSourceFingerprint,
           try await StoryUploadFileFingerprint.read(upload.mediaFileURL) == fingerprint {
            guard generation == sessionGeneration, !Task.isCancelled, sessionIdentity == nil || isVisibleOwner(upload.ownerScope) else { throw CancellationError() }
            return checksum
        }
        let fingerprint = try await StoryUploadFileFingerprint.read(upload.mediaFileURL)
        let checksum = try await StoryUploadFileIO.sha256Hex(at: upload.mediaFileURL)
        guard try await StoryUploadFileFingerprint.read(upload.mediaFileURL) == fingerprint else {
            throw APIClientError.server("The submitted media changed during upload. Please try again.", 400)
        }
        guard generation == sessionGeneration, !Task.isCancelled, sessionIdentity == nil || isVisibleOwner(upload.ownerScope) else { throw CancellationError() }
        if let index = uploads.firstIndex(where: { $0.id == upload.id && $0.mediaFileURL == upload.mediaFileURL }) {
            uploads[index].preparedSourceChecksum = checksum
            uploads[index].preparedSourceFingerprint = fingerprint
            persist()
        }
        return checksum
    }

    private func videoUploadChunkBytes() -> Int64 {
        let configured = Int64(MediaControlConfig.shared.uploadChunkBytes)
        return NetworkQualityMonitor.shared.isLimitedPath
            ? min(configured, TusUploadChunkPolicy.minimum)
            : configured
    }

    private func prepareVideoUpload(
        _ upload: PendingStoryUpload,
        byteSize: Int64,
        replacing uploadSessionId: String?,
        api: APIClient
    ) async throws -> VideoUploadResponse {
        try checkUploadSession(upload, api: api)
        let prepareStartedAt = Date()
        let preparedUpload = try await api.prepareVideoUpload(
            fileName: upload.fileName.isEmpty ? "story-video.mp4" : upload.fileName,
            byteSize: byteSize,
            maxDurationSeconds: maxVideoDurationSeconds,
            clientUploadId: Self.clientUploadId(for: upload.id),
            replaceUploadSessionId: uploadSessionId
        )

        try checkUploadSession(upload, api: api)
        guard preparedUpload.supportsDirectVideoUpload else {
            throw APIClientError.server("The media service did not provide a supported private upload.", 0)
        }

        MediaPerformance.measure("video_upload_phase attempt=\(upload.id) phase=prepare_lease bytes=\(byteSize)", since: prepareStartedAt)
        try await setPreparedVideoUpload(id: upload.id, preparedUpload: preparedUpload)
        return preparedUpload
    }

    private func cacheUploadedMedia(_ upload: PendingStoryUpload, response: StoryUploadResponse) async {
        guard upload.assetKind == .video else {
            // Image playback URLs point at generated or uploaded derivatives. The raw
            // original is not byte-equivalent and must never be cached under those keys.
            return
        }

        let mediaUrl = response.asset.renditions?.playback.mediaUrl ?? response.asset.mediaUrl
        await MediaFileDiskCache.shared.storeLocalFile(
            sourceURL: upload.mediaFileURL,
            for: mediaUrl,
            kind: .video, namespace: upload.ownerScope ?? MediaCacheScope.shared.namespace
        )

        guard let thumbnailUrl = response.asset.renditions?.playback.thumbnailUrl ?? response.asset.thumbnailUrl,
              let localThumbnailURL = upload.thumbnailFileURL else {
            return
        }

        await MediaFileDiskCache.shared.storeLocalFile(
            sourceURL: localThumbnailURL,
            for: thumbnailUrl,
            kind: .image, namespace: upload.ownerScope ?? MediaCacheScope.shared.namespace
        )

    }

    private func cacheUploadedImageDerivatives(
        _ derivatives: UploadedImageDerivativeSet,
        response: StoryUploadResponse
    ) async {
        let playback = response.asset.renditions?.playback
        let candidates: [(derivative: LocalImageDerivative, url: URL?)] = [
            (derivatives.local.display, playback?.mediaUrl ?? response.asset.mediaUrl),
            (derivatives.local.thumbnail, playback?.thumbnailUrl ?? response.asset.thumbnailUrl),
        ]
        var cachedURLs: Set<URL> = []

        for candidate in candidates {
            guard let url = candidate.url, cachedURLs.insert(url).inserted else {
                continue
            }

            let temporaryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("story-cache-\(UUID().uuidString.lowercased())")
            do {
                try await StoryUploadFileIO.write(candidate.derivative.data, to: temporaryURL)
                await MediaFileDiskCache.shared.storeLocalFile(
                    sourceURL: temporaryURL,
                    for: url,
                    kind: .image
                )
            } catch {
                MediaPerformance.mark("image_derivative_cache_failed")
            }
            await StoryUploadFileIO.remove([temporaryURL])
        }
    }

    private func storyCard(for upload: PendingStoryUpload, owner: MyStorySummary.Owner) -> StoryCard {
        StoryCard(
            id: upload.id,
            creator: owner.name,
            handle: owner.handle,
            assetKind: upload.assetKind,
            mediaUrl: upload.mediaFileURL,
            thumbnailUrl: upload.assetKind == .image ? upload.mediaFileURL : upload.thumbnailFileURL,
            placeholderUrl: upload.assetKind == .image ? upload.mediaFileURL : upload.thumbnailFileURL,
            renditions: nil,
            title: upload.statusLabel,
            processingStatus: nil,
            textOverlays: upload.textOverlays,
            durationSeconds: upload.durationMs.map { Double($0) / 1_000 },
            lastUploadedAt: nil,
            progressPercent: upload.displayProgress * 100,
            timelineSegmentCount: nil
        )
    }

    private func stackItem(for upload: PendingStoryUpload) -> StoryStackItem {
        StoryStackItem(
            id: upload.id,
            assetKind: upload.assetKind,
            mediaUrl: upload.mediaFileURL,
            thumbnailUrl: upload.assetKind == .image ? upload.mediaFileURL : upload.thumbnailFileURL,
            placeholderUrl: upload.assetKind == .image ? upload.mediaFileURL : upload.thumbnailFileURL,
            renditions: nil,
            title: upload.statusLabel,
            processingStatus: nil,
            textOverlays: upload.textOverlays,
            postedAt: upload.statusLabel,
            durationSeconds: upload.durationMs.map { Double($0) / 1_000 },
            captionVerticalPercent: nil,
            stats: nil
        )
    }

    private func update(
        id: String,
        state: PendingStoryUploadState,
        progress: Double,
        errorMessage: String? = nil,
        incrementsRetry: Bool = false,
        estimatedRemainingSeconds: Int? = nil
    ) {
        guard let index = uploads.firstIndex(where: { $0.id == id }) else {
            return
        }

        guard isVisibleOwner(uploads[index].ownerScope),
              activeUploadGenerations[id] == nil || activeUploadGenerations[id] == sessionGeneration,
              StoryUploadStateMachine.allows(from: uploads[index].state, to: state) else { return }
        var next = uploads[index]
        let phaseChanged = next.state != state
        next.state = state
        next.estimatedRemainingSeconds = state == .uploading ? estimatedRemainingSeconds : nil
        next.progress = min(max(progress, 0), 1)
        next.updatedAt = Date()
        next.errorMessage = errorMessage
        if incrementsRetry { next.retryCount += 1 }
        if let batchId = next.batchId {
            batchStates[batchId]?.recordProgress(id, progress: next.displayProgress)
        }
        // One publication per progress tick, instead of one for every field.
        uploads[index] = next
        if phaseChanged || incrementsRetry || state != .uploading || progress >= 1 {
            persist()
            lastProgressPersistAt = Date()
        } else if Date().timeIntervalSince(lastProgressPersistAt) >= 1 {
            persist()
            lastProgressPersistAt = Date()
        }
    }

    private func recordRetry(id: String, reason: String) {
        guard let index = uploads.firstIndex(where: { $0.id == id }),
              isVisibleOwner(uploads[index].ownerScope),
              activeUploadGenerations[id] == nil || activeUploadGenerations[id] == sessionGeneration else {
            return
        }

        uploads[index].retryCount += 1
        uploads[index].updatedAt = Date()
        if uploads[index].state == .uploading || uploads[index].state == .recovering {
            uploads[index].state = .recovering
            uploads[index].estimatedRemainingSeconds = nil
        }
        persist()
        MediaPerformance.mark("pending_story_upload_retry id=\(id) reason=\(reason)")
    }

    private func setPreparedVideoUpload(id: String, preparedUpload: VideoUploadResponse?) async throws {
        try Task.checkCancellation()
        let generation = sessionGeneration
        guard let index = uploads.firstIndex(where: { $0.id == id }),
              isVisibleOwner(uploads[index].ownerScope),
              activeUploadGenerations[id] == nil || activeUploadGenerations[id] == sessionGeneration else {
            return
        }

        uploads[index].preparedVideoUpload = preparedUpload
        uploads[index].updatedAt = Date()
        guard await persist().value else { throw CocoaError(.fileWriteUnknown) }
        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
        guard upload(id: id) != nil else { throw CancellationError() }
    }

    private func markFailed(id: String, error: Error) {
        let transient = StoryUploadRecoveryPolicy.isTransient(error)
        if let index = uploads.firstIndex(where: { $0.id == id }) {
            uploads[index].nextRetryAt = transient ? Date().addingTimeInterval(max(StoryUploadRecoveryPolicy.delay(attempt: uploads[index].retryCount + 1), MediaUploadRetryPolicy.delay(attempt: uploads[index].retryCount + 1, error: error))) : nil
        }
        let message = transient && !(error is APIClientError)
            ? "Upload paused. We’ll resume when your connection is ready."
            : error.localizedDescription
        update(id: id, state: transient ? .paused : .failed, progress: uploads.first(where: { $0.id == id })?.displayProgress ?? 0, errorMessage: message)
        MediaPerformance.mark("pending_story_upload_failed id=\(id)")
    }

    private func scheduleRecovery(api: APIClient) {
        guard sessionAPI === api, activeOwnerScope == api.accountScope, activeOwnerScope != nil, !recoveryInProgress else { return }
        recoveryTask?.cancel()
        guard NetworkQualityMonitor.shared.isConnected,
              let due = uploads.filter({ isVisibleOwner($0.ownerScope) && $0.state == .paused && !activeUploadIDs.contains($0.id) })
                .compactMap(\.nextRetryAt).min() else { return }
        let generation = sessionGeneration
        recoveryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, due.timeIntervalSinceNow))) }
            catch { return }
            guard !Task.isCancelled, let self, self.sessionGeneration == generation else { return }
            _ = await self.resumeInterruptedUploads(api: api)
        }
    }

    private func reconcile(id: String) {
        guard let upload = uploads.first(where: { $0.id == id }) else {
            return
        }

        if let batchId = upload.batchId { batchStates[batchId]?.complete(upload.id) }
        removeFiles(for: upload)
        automaticallyResumedUploadIds.remove(id)
        uploads.removeAll { $0.id == id }
        persist()
    }

    @discardableResult
    private func upsert(_ upload: PendingStoryUpload) -> Task<Bool, Never> {
        if let batchId = upload.batchId {
            if batchStates[batchId] == nil {
                batchStates[batchId] = StoryUploadBatchProgress(
                    id: batchId, totalCount: upload.batchCount ?? 1, createdAt: upload.createdAt
                )
                batchStates[batchId]?.preparationFinished = true
            }
            batchStates[batchId]?.ownerScope = upload.ownerScope
            batchStates[batchId]?.register(upload.id, progress: upload.displayProgress)
        }
        uploads.removeAll { $0.id == upload.id }
        uploads.append(upload)
        return persist()
    }

    /// The worker does all manifest decoding and file validation away from the
    /// main actor. Every waiter shares its result; canceling one operation must
    /// not cancel restoration needed by other callers or background recovery.
    @discardableResult
    func awaitRestoration() async -> Bool {
        guard isRestoring else { return restorationSucceeded }
        let manifest = await restorationTask.value
        guard isRestoring else { return restorationSucceeded }
        defer {
            MediaPerformance.endInterval(restorationInterval,
                event: "pending_upload_restore count=\(uploads.count) result=\(manifest == nil ? "failed" : "restored")", upload: false)
        }
        restorationSucceeded = manifest != nil
        if let manifest {
            uploads = manifest.uploads
            batchStates = manifest.batches
            if sessionIdentity != nil { applySessionOwnership(previouslyOwned: true) }
        }
        // No suspension between installing the manifest and replaying mutations.
        // Calls arriving during IO can never be overwritten by a stale snapshot.
        isRestoring = false
        let mutations = deferredMutations
        deferredMutations.removeAll()
        guard restorationSucceeded else {
            MediaPerformance.mark("pending_story_upload_restore_failed")
            return false
        }
        for mutation in mutations {
            switch mutation {
            case let .beginBatch(id, count, owner): applyBeginBatch(id, totalCount: count, ownerScope: owner)
            case let .finishBatch(id): batchStates[id]?.preparationFinished = true
            case let .remove(id): remove(id: id)
            }
        }
        persist()
        return true
    }

    private func awaitRestoration(generation: UUID, scope: String?) async throws {
        guard await awaitRestoration() else { throw CocoaError(.fileReadCorruptFile) }
        try checkStagingSession(generation: generation, scope: scope)
    }

    @discardableResult
    private func persist() -> Task<Bool, Never> {
        // Do not capture an empty snapshot while restoration is still pending.
        // This barrier is deliberately not added to the writer predecessor chain.
        guard !isRestoring else {
            return Task { [weak self] in
                guard let self, await self.awaitRestoration() else { return false }
                return await self.persistenceTask?.value ?? true
            }
        }
        guard restorationSucceeded else { return Task { false } }
        let retainedBatches = batchStates.filter { batchId, state in
            !state.preparationFinished || uploads.contains { $0.batchId == batchId }
        }
        if retainedBatches.count != batchStates.count { batchStates = retainedBatches }
        let manifest = PendingStoryUploadManifest(uploads: uploads, batches: retainedBatches)
        let previous = persistenceTask, writer = manifestWriter, url = manifestURL
        // Capture the predecessor before leaving the main actor. Task scheduling
        // order cannot allow an old checkpoint to overwrite a newer transition.
        let task = Task.detached(priority: .utility) {
            if let previous { _ = await previous.value }
            return writer.write(manifest, to: url, wait: true)
        }
        persistenceTask = task
        return task
    }

    /// A durability barrier for lifecycle transitions and deterministic recovery tests.
    func flushPersistence() async -> Bool {
        guard await awaitRestoration() else { return false }
        return await persistenceTask?.value ?? true
    }

    private func recordRecoveredCompletion(_ response: StoryUploadResponse, ownerScope: String?) async {
        guard let ownerScope else { return }
        if await receiptStore.append(response, ownerScope: ownerScope, to: recoveredReceiptsURL) {
            NotificationCenter.default.post(name: Self.recoveredCompletionAvailable, object: nil)
        } else {
            MediaPerformance.mark("recovered_story_upload_persist_failed")
        }
    }

    private func ensureDirectories() throws {
        try fileManager.createDirectory(at: filesURL, withIntermediateDirectories: true)
    }

    private func removeFiles(for upload: PendingStoryUpload) {
        try? fileManager.removeItem(at: upload.mediaFileURL)
        if let thumbnailFileURL = upload.thumbnailFileURL, thumbnailFileURL != upload.mediaFileURL {
            try? fileManager.removeItem(at: thumbnailFileURL)
        }
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        guard let size = try fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
              size.int64Value > 0 else {
            throw APIClientError.invalidResponse
        }

        return size.int64Value
    }

    private static func makePendingId() -> String {
        "pending-story-\(UUID().uuidString.lowercased())"
    }

    private static func clientUploadId(for pendingId: String) -> String {
        let prefix = "pending-story-"
        guard pendingId.hasPrefix(prefix) else {
            return pendingId
        }

        return String(pendingId.dropFirst(prefix.count))
    }
}

private final class StoryUploadBackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else {
            return
        }

        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }

    deinit {
        end()
    }
}

enum StoryUploadDiagnostics {
    static func mark(_ event: String, response: StoryUploadResponse? = nil) {
        let metadata = [
            "event=\(event)",
            response.map { "storyId=\($0.storyId)" },
            response.map { "asset=\($0.asset.assetKind.rawValue)" },
            response?.processingStatus.map { "processing=\($0)" },
            response?.moderationStatus.map { "moderation=\($0)" },
        ]
            .compactMap { $0 }
            .joined(separator: " ")

        MediaPerformance.mark("story_upload \(metadata)")
    }
}
