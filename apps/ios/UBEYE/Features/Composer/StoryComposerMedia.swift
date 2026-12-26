import AVFoundation
import CryptoKit
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PickedStoryMedia {
    case image(StoryImageUpload)
    case video(StoryVideoUpload)
}

struct StoryVideoUpload {
    enum Source: String, Codable {
        case cameraFront
        case cameraBack
        case library
    }

    let url: URL
    let source: Source
}

struct StoryImageUpload: Equatable, @unchecked Sendable {
    static let maximumUploadBytes = StoryMediaContract.maximumImageUploadBytes
    static let preferredUploadJPEGQuality: CGFloat = 0.94
    static let uploadJPEGQualities: [CGFloat] = [preferredUploadJPEGQuality, 0.92, 0.90, 0.88]
    static let preferredUploadByteBudget = 2 * 1024 * 1024
    static let maximumTranscodedPixelDimension = 4_096
    static let maximumPreviewPixelDimension = 2_560
    static let transcodedJPEGQuality: CGFloat = 0.95
    static let playbackCanvasWidth = Int(StoryCanvasLayout.playbackPixelSize.width)
    static let playbackCanvasHeight = Int(StoryCanvasLayout.playbackPixelSize.height)
    static let playbackJPEGQuality: CGFloat = 0.78
    static let thumbnailCanvasWidth = Int(StoryCanvasLayout.thumbnailPixelSize.width)
    static let thumbnailCanvasHeight = Int(StoryCanvasLayout.thumbnailPixelSize.height)

    let image: UIImage
    let data: Data
    let fileName: String
    let mimeType: String
    let contentMode: StoryImageContentMode
    let sourceChecksum: String
    private let sourceData: Data

    enum LibrarySource {
        case file(URL)
        case bytes(Data)
    }

    static func prepareLibraryPhoto(_ input: LibrarySource) async -> StoryImageUpload? {
        await prepareOffMain {
            let data: Data
            let name: String
            switch input {
            case .file(let url):
                guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                data = bytes
                name = url.lastPathComponent
            case .bytes(let bytes):
                data = bytes
                name = "story-photo"
            }
            return StoryImageUpload(data: data, fallbackFileName: name, contentMode: libraryFraming(data))
        }
    }

    // Match the orientation ImageIO applies at decode time, without decoding twice.
    private static func libraryFraming(_ data: Data) -> StoryImageContentMode {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return .fit }
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let portrait = (5...8).contains(orientation) ? width > height : height > width
        return portrait ? .fill : .fit
    }

    static func prepare(
        data: Data,
        fallbackFileName: String = "story-photo",
        displayImage: UIImage? = nil,
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) async -> StoryImageUpload? {
        await prepareOffMain {
            StoryImageUpload(
                data: data,
                fallbackFileName: fallbackFileName,
                displayImage: displayImage,
                contentMode: contentMode
            )
        }
    }

    static func prepare(
        fileURL: URL,
        fallbackFileName: String = "story-photo",
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) async -> StoryImageUpload? {
        await prepareOffMain {
            StoryImageUpload(
                fileURL: fileURL,
                fallbackFileName: fallbackFileName,
                contentMode: contentMode
            )
        }
    }

    private static func prepareOffMain(
        _ operation: @escaping @Sendable () -> StoryImageUpload?
    ) async -> StoryImageUpload? {
        guard !Task.isCancelled else { return nil }
        let worker = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil as StoryImageUpload? }
            return operation()
        }
        return await withTaskCancellationHandler {
            let result = await worker.value
            return Task.isCancelled ? nil : result
        } onCancel: { worker.cancel() }
    }

    init?(
        data: Data,
        fallbackFileName: String = "story-photo",
        displayImage: UIImage? = nil,
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) {
        guard !Task.isCancelled,
              let normalized = StoryImageTranscoder.storyUploadJPEG(
                data: data, width: Self.playbackCanvasWidth, height: Self.playbackCanvasHeight,
                qualities: Self.uploadJPEGQualities, preferredByteBudget: Self.preferredUploadByteBudget,
                maximumBytes: Self.maximumUploadBytes, contentMode: contentMode
              ), normalized.data.count <= Self.maximumUploadBytes,
              !Task.isCancelled,
              let previewImage = StoryImageTranscoder.previewImage(
                data: normalized.data,
                maxPixelDimension: Self.maximumPreviewPixelDimension
              ), !Task.isCancelled else {
            return nil
        }

        // Decode/orient the original directly into the bounded canvas. Retain the
        // original encoded bytes for reframing instead of an intermediate JPEG,
        // which added a lossy generation and another full image decode.
        image = previewImage
        self.data = normalized.data
        sourceChecksum = SHA256.hash(data: normalized.data).map { String(format: "%02x", $0) }.joined()
        fileName = Self.normalizedFileName(fallbackFileName, fileExtension: "jpg")
        mimeType = "image/jpeg"
        self.contentMode = contentMode
        sourceData = data
    }

    init?(
        fileURL: URL,
        fallbackFileName: String = "story-photo",
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) {
        // Mapped storage keeps large compressed originals out of a second heap
        // allocation and remains alive if the picker removes its temporary file.
        // ImageIO still caps the decoded source at maximumTranscodedPixelDimension.
        guard !Task.isCancelled,
              let original = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
            return nil
        }
        self.init(data: original, fallbackFileName: fallbackFileName, contentMode: contentMode)
    }

    func reframed(to contentMode: StoryImageContentMode) async -> StoryImageUpload? {
        guard !Task.isCancelled else { return nil }
        if contentMode == self.contentMode {
            return self
        }
        return await Self.prepareOffMain {
            StoryImageUpload(
                data: sourceData,
                fallbackFileName: fileName,
                contentMode: contentMode
            )
        }
    }

    private static func normalizedFileName(_ value: String, fileExtension: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "story-photo" : trimmed

        if base.lowercased().hasSuffix(".\(fileExtension)") ||
            (fileExtension == "jpg" && base.lowercased().hasSuffix(".jpeg")) {
            return base
        }

        let stem = (base as NSString).deletingPathExtension
        return "\(stem.isEmpty ? "story-photo" : stem).\(fileExtension)"
    }

    static func == (lhs: StoryImageUpload, rhs: StoryImageUpload) -> Bool {
        lhs.data == rhs.data &&
            lhs.fileName == rhs.fileName &&
            lhs.mimeType == rhs.mimeType &&
            lhs.contentMode == rhs.contentMode
    }
}

struct StoryJPEGEncoding {
    let data: Data
    let width: Int
    let height: Int
}

enum StoryImageTranscoder {
    static func previewImage(
        data: Data,
        maxPixelDimension: Int
    ) -> UIImage? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
                  let cgImage = downsampledImage(
                    source: source,
                    maxPixelDimension: maxPixelDimension
                  ) else {
                return nil
            }

            return UIImage(cgImage: cgImage)
        }
    }

    static func previewImage(
        fileURL: URL,
        maxPixelDimension: Int
    ) -> UIImage? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions),
                  let cgImage = downsampledImage(
                    source: source,
                    maxPixelDimension: maxPixelDimension
                  ) else {
                return nil
            }

            return UIImage(cgImage: cgImage)
        }
    }

    static func normalizedJPEG(
        data: Data,
        maxPixelDimension: Int,
        quality: CGFloat = 0.9
    ) -> StoryJPEGEncoding? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
                return nil
            }

            return encodeJPEG(
                source: source,
                maxPixelDimension: maxPixelDimension,
                quality: quality
            )
        }
    }

    static func normalizedJPEG(
        fileURL: URL,
        maxPixelDimension: Int,
        quality: CGFloat = 0.9
    ) -> StoryJPEGEncoding? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else {
                return nil
            }

            return encodeJPEG(
                source: source,
                maxPixelDimension: maxPixelDimension,
                quality: quality
            )
        }
    }

    static func jpegDerivative(
        data: Data,
        maxPixelDimension: Int,
        quality: CGFloat
    ) -> StoryJPEGEncoding? {
        normalizedJPEG(
            data: data,
            maxPixelDimension: maxPixelDimension,
            quality: quality
        )
    }

    static func jpegDerivative(
        fileURL: URL,
        maxPixelDimension: Int,
        quality: CGFloat
    ) -> StoryJPEGEncoding? {
        normalizedJPEG(
            fileURL: fileURL,
            maxPixelDimension: maxPixelDimension,
            quality: quality
        )
    }

    static func storyCanvasJPEG(
        data: Data,
        width: Int,
        height: Int,
        quality: CGFloat,
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) -> StoryJPEGEncoding? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
                return nil
            }

            return encodeStoryCanvas(
                source: source,
                width: width,
                height: height,
                quality: quality,
                contentMode: contentMode
            )
        }
    }

    static func storyCanvasImage(
        fileURL: URL,
        width: Int,
        height: Int,
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) -> CGImage? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else {
                return nil
            }
            return renderStoryCanvas(
                source: source,
                width: width,
                height: height,
                contentMode: contentMode
            )
        }
    }

    static func storyCanvasJPEG(
        fileURL: URL,
        width: Int,
        height: Int,
        quality: CGFloat,
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) -> StoryJPEGEncoding? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else {
                return nil
            }

            return encodeStoryCanvas(
                source: source,
                width: width,
                height: height,
                quality: quality,
                contentMode: contentMode
            )
        }
    }

    private static func encodeJPEG(
        source: CGImageSource,
        maxPixelDimension: Int,
        quality: CGFloat
    ) -> StoryJPEGEncoding? {
        guard let cgImage = downsampledImage(
            source: source,
            maxPixelDimension: maxPixelDimension
        ) else {
            return nil
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let destinationOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0), 1),
        ]
        CGImageDestinationAddImage(destination, cgImage, destinationOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else {
            return nil
        }

        return StoryJPEGEncoding(
            data: output as Data,
            width: cgImage.width,
            height: cgImage.height
        )
    }

    /// Decode/orient/render once. Every JPEG candidate comes from the same
    /// pixels, so fitting the upload budget never adds a lossy generation.
    static func storyUploadJPEG(
        data: Data, width: Int, height: Int, qualities: [CGFloat],
        preferredByteBudget: Int, maximumBytes: Int,
        contentMode: StoryImageContentMode = StoryMediaContract.defaultImageContentMode
    ) -> StoryJPEGEncoding? {
        autoreleasepool {
            guard !Task.isCancelled, !qualities.isEmpty, preferredByteBudget > 0, maximumBytes > 0,
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = renderStoryCanvas(source: source, width: width, height: height, contentMode: contentMode) else { return nil }
            var fallback: StoryJPEGEncoding?
            for quality in qualities {
                guard !Task.isCancelled, let candidate = encodeCanvasJPEG(image, quality: quality) else { return nil }
                if candidate.data.count <= maximumBytes { fallback = candidate }
                if candidate.data.count <= min(preferredByteBudget, maximumBytes) { return candidate }
            }
            // Retain the previous quality floor for unusually complex images,
            // rather than rejecting a photo or compressing below that floor.
            return Task.isCancelled ? nil : fallback
        }
    }

    private static func encodeStoryCanvas(
        source: CGImageSource,
        width: Int,
        height: Int,
        quality: CGFloat,
        contentMode: StoryImageContentMode
    ) -> StoryJPEGEncoding? {
        guard let renderedImage = renderStoryCanvas(
            source: source,
            width: width,
            height: height,
            contentMode: contentMode
        ) else {
            return nil
        }

        return encodeCanvasJPEG(renderedImage, quality: quality)
    }

    private static func encodeCanvasJPEG(_ image: CGImage, quality: CGFloat) -> StoryJPEGEncoding? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
            [kCGImageDestinationLossyCompressionQuality: min(max(quality, 0), 1)] as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return StoryJPEGEncoding(data: output as Data, width: image.width, height: image.height)
    }

    private static func renderStoryCanvas(
        source: CGImageSource,
        width: Int,
        height: Int,
        contentMode: StoryImageContentMode
    ) -> CGImage? {
        guard width > 0,
              height > 0,
              let sourceImage = downsampledImage(
                source: source,
                maxPixelDimension: max(
                    StoryImageUpload.maximumTranscodedPixelDimension,
                    max(width, height)
                )
              ) else {
            return nil
        }

        let sourceSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        let targetSize = CGSize(width: width, height: height)
        let widthScale = targetSize.width / sourceSize.width
        let heightScale = targetSize.height / sourceSize.height
        let scale = contentMode == .fill
            ? max(widthScale, heightScale)
            : min(widthScale, heightScale)
        let fittedSize = CGSize(
            width: sourceSize.width * scale,
            height: sourceSize.height * scale
        )
        let fittedRect = CGRect(
            x: (targetSize.width - fittedSize.width) / 2,
            y: (targetSize.height - fittedSize.height) / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(origin: .zero, size: targetSize))
        context.draw(sourceImage, in: fittedRect)
        return context.makeImage()
    }

    private static func downsampledImage(
        source: CGImageSource,
        maxPixelDimension: Int
    ) -> CGImage? {
        guard maxPixelDimension > 0 else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
        ]

        return CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        )
    }
}

struct StoryThumbnailOverlaySpec {
    let label: String
    let positionX: Double
    let positionY: Double
    let isLink: Bool
    var isQuoteReply = false
    var actorName: String?
    var actorHandle: String?
}

final class StoryVideoThumbnailGenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generator: AVAssetImageGenerator?

    func set(_ generator: AVAssetImageGenerator) {
        lock.lock()
        self.generator = generator
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let generator = self.generator
        lock.unlock()
        generator?.cancelAllCGImageGeneration()
    }
}

enum StoryVideoThumbnailGenerator {
    static let requestedTime = CMTime.zero
    // Allow at most one common video-frame interval after zero so assets whose
    // first presentation timestamp is slightly positive still produce a poster.
    static let requestedTimeToleranceAfter = CMTime(
        seconds: 0.04,
        preferredTimescale: 600
    )

    static func posterData(for url: URL) async throws -> Data {
        let work = Task.detached(priority: .userInitiated) {
            let frame = try await firstFrame(for: url)
            let image = UIImage(cgImage: frame)
            for quality: CGFloat in [0.9, 0.82] {
                if let data = image.jpegData(compressionQuality: quality), !data.isEmpty, data.count <= 2 * 1024 * 1024 {
                    return data
                }
            }
            throw APIClientError.server("Could not prepare video thumbnail. Try a different video.", 400)
        }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw APIClientError.server("Could not prepare video thumbnail. Try a different video.", 400)
            }
            defer { group.cancelAll() }
            guard let data = try await group.next() else { throw APIClientError.invalidResponse }
            return data
        }
    }

    static func firstFrame(for url: URL) async throws -> CGImage {
        let generationBox = StoryVideoThumbnailGenerationBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let asset = AVURLAsset(url: url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 1080, height: 1920)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = requestedTimeToleranceAfter
                generationBox.set(generator)

                let lock = NSLock()
                var didResume = false

                func finish(_ result: Result<CGImage, Error>) {
                    lock.lock()
                    guard !didResume else {
                        lock.unlock()
                        return
                    }
                    didResume = true
                    lock.unlock()
                    continuation.resume(with: result)
                }

                generator.generateCGImagesAsynchronously(
                    forTimes: [NSValue(time: requestedTime)]
                ) { _, image, _, result, error in
                    switch result {
                    case .succeeded:
                        if let image {
                            finish(.success(image))
                        } else {
                            finish(.failure(
                                error ?? APIClientError.server(
                                    "Could not prepare video thumbnail. Try a different video.",
                                    0
                                )
                            ))
                        }
                    case .failed, .cancelled:
                        finish(.failure(
                            error ?? APIClientError.server(
                                "Could not prepare video thumbnail. Try a different video.",
                                0
                            )
                        ))
                    @unknown default:
                        finish(.failure(
                            error ?? APIClientError.server(
                                "Could not prepare video thumbnail. Try a different video.",
                                0
                            )
                        ))
                    }
                }
            }
        } onCancel: {
            generationBox.cancel()
        }
    }
}
