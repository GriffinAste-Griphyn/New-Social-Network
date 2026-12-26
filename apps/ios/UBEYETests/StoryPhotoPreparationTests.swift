import CryptoKit
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import UBEYE

@MainActor
final class StoryPhotoPreparationTests: XCTestCase {
    func testPortraitLibraryPhotoFillsBothPickerPathsAndCanRestoreFit() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let source = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400), format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 30, height: 400))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        try source.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let picked = try await PickedImage.importFile(file).upload
        let fallback = await StoryImageUpload.prepareLibraryPhoto(.bytes(source))
        XCTAssertEqual(picked.contentMode, .fill)
        XCTAssertEqual(picked.data, fallback?.data)
        let filled = try pixels(picked.image)
        for y in [1, 1918] {
            XCTAssertGreaterThan(filled[(y * 1080 + 540) * 4], 245)
        }
        let restored = await picked.reframed(to: .fit)
        let fit = try XCTUnwrap(restored)
        XCTAssertEqual(fit.contentMode, .fit)
        XCTAssertEqual(fit.data, StoryImageUpload(data: source, contentMode: .fit)?.data)
        let fitted = try pixels(fit.image)
        XCTAssertLessThan(fitted[540 * 4], 10)
        XCTAssertLessThan(fitted[(960 * 1080 + 10) * 4 + 1], 10)
        let refilled = await fit.reframed(to: .fill)
        XCTAssertEqual(refilled?.data, picked.data)
    }

    func testSquareLibraryPhotoKeepsFit() async {
        let square = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        let photo = await StoryImageUpload.prepareLibraryPhoto(.bytes(square))
        XCTAssertEqual(photo?.contentMode, .fit)
    }

    func testUploadUsesOneJPEGGenerationFromOriginalForBothFramings() throws {
        let source = try fixturePNG()
        for mode in [StoryImageContentMode.fit, .fill] {
            let upload = try XCTUnwrap(StoryImageUpload(data: source, contentMode: mode))
            // The reference renders from the original lossless fixture. An
            // intermediate JPEG changes these pixels before the final encoder.
            let reference = try XCTUnwrap(StoryImageTranscoder.storyCanvasJPEG(
                data: source, width: 1080, height: 1920,
                quality: StoryImageUpload.preferredUploadJPEGQuality, contentMode: mode))
            XCTAssertEqual(upload.data, reference.data)
            XCTAssertEqual(upload.sourceChecksum, SHA256.hash(data: upload.data).map { String(format: "%02x", $0) }.joined())
            let decoded = try XCTUnwrap(StoryImageTranscoder.previewImage(
                data: upload.data, maxPixelDimension: StoryImageUpload.maximumPreviewPixelDimension))
            XCTAssertEqual(try pixels(upload.image), try pixels(decoded), "The editor must preview the actual uploaded JPEG")
            XCTAssertEqual(upload.image.cgImage?.width, 1080)
            XCTAssertEqual(upload.image.cgImage?.height, 1920)
        }
    }

    func testRetainedOriginalSurvivesPickerFileRemovalAndRepeatedReframing() async throws {
        let source = try fixturePNG()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("photo-original-\(UUID()).png")
        try source.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let fileResult = await StoryImageUpload.prepare(fileURL: file, fallbackFileName: "original.png")
        var upload = try XCTUnwrap(fileResult)
        let originalFit = upload.data
        try FileManager.default.removeItem(at: file)
        let directFill = try XCTUnwrap(StoryImageUpload(data: source, contentMode: .fill))
        for _ in 0..<3 {
            let fill = await upload.reframed(to: .fill)
            upload = try XCTUnwrap(fill)
            XCTAssertEqual(upload.data, directFill.data, "Reframing must render the original, not the previous JPEG")
            let fit = await upload.reframed(to: .fit)
            upload = try XCTUnwrap(fit)
            XCTAssertEqual(upload.data, originalFit)
            XCTAssertEqual(upload.fileName, "original.jpg")
        }
    }

    func testEXIFOrientationIsAppliedExactlyOnce() async throws {
        let source = try fixturePNG()
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(source as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        for orientation in 1...8 {
            let output = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let oriented = output as Data
            let picked = await StoryImageUpload.prepareLibraryPhoto(.bytes(oriented))
            XCTAssertEqual(picked?.contentMode, orientation >= 5 ? .fill : .fit)
            let upload = try XCTUnwrap(StoryImageUpload(data: oriented))
            let expected = try XCTUnwrap(StoryImageTranscoder.storyCanvasJPEG(
                data: oriented, width: 1080, height: 1920,
                quality: StoryImageUpload.preferredUploadJPEGQuality, contentMode: .fit))
            XCTAssertEqual(upload.data, expected.data, "EXIF orientation \(orientation) must survive the single source decode")
            let encodedSource = try XCTUnwrap(CGImageSourceCreateWithData(upload.data as CFData, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(encodedSource, 0, nil) as? [CFString: Any])
            XCTAssertEqual((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1, 1)
        }
    }

    func testCanceledPreparationAndReframeDoNotPublishAnImage() async throws {
        let source = try fixturePNG()
        let upload = try XCTUnwrap(StoryImageUpload(data: source))
        let result = await Task { () -> (StoryImageUpload?, StoryImageUpload?) in
            withUnsafeCurrentTask { $0?.cancel() }
            let prepared = await StoryImageUpload.prepare(data: source)
            let reframed = await upload.reframed(to: .fill)
            return (prepared, reframed)
        }.value
        XCTAssertNil(result.0)
        XCTAssertNil(result.1)
    }

    func testHigherQualityUploadPreservesMoreFineDetailThanPreviousJPEG() throws {
        let source = try fixturePNG()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("photo-fidelity-\(UUID()).png")
        try source.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let reference = try XCTUnwrap(StoryImageTranscoder.storyCanvasImage(fileURL: file, width: 1080, height: 1920))
        let old = try XCTUnwrap(StoryImageTranscoder.storyCanvasJPEG(data: source, width: 1080, height: 1920, quality: 0.88))
        let upload = try XCTUnwrap(StoryImageUpload(data: source))
        let oldImage = try XCTUnwrap(UIImage(data: old.data)?.cgImage)
        let newImage = try XCTUnwrap(UIImage(data: upload.data)?.cgImage)
        let baseline = try XCTUnwrap(StoryVideoQualityGate.compare(reference, oldImage))
        let candidate = try XCTUnwrap(StoryVideoQualityGate.compare(reference, newImage))
        XCTAssertGreaterThan(candidate.ssim, baseline.ssim)
        XCTAssertLessThan(candidate.meanAbsoluteError, baseline.meanAbsoluteError)
        XCTAssertLessThanOrEqual(upload.data.count, StoryImageUpload.preferredUploadByteBudget)
    }

    func testBudgetFallbackEncodesTheSameCanvasWithoutAnotherLossyGeneration() throws {
        let source = try fixturePNG()
        let high = try XCTUnwrap(StoryImageTranscoder.storyCanvasJPEG(data: source, width: 1080, height: 1920, quality: 0.94))
        let floor = try XCTUnwrap(StoryImageTranscoder.storyCanvasJPEG(data: source, width: 1080, height: 1920, quality: 0.88))
        XCTAssertGreaterThan(high.data.count, floor.data.count)
        let result = try XCTUnwrap(StoryImageTranscoder.storyUploadJPEG(data: source, width: 1080, height: 1920,
            qualities: [0.94, 0.88], preferredByteBudget: floor.data.count, maximumBytes: high.data.count))
        XCTAssertEqual(result.data, floor.data)
        XCTAssertNil(StoryImageTranscoder.storyUploadJPEG(data: source, width: 1080, height: 1920,
            qualities: [0.94, 0.88], preferredByteBudget: 1, maximumBytes: 1))
    }

    private func fixturePNG() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 960, height: 640), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 960, height: 640))
            // Fine color detail makes an accidental intermediate lossy encode
            // observable; asymmetric edges also exercise crop/orientation paths.
            for y in stride(from: 0, to: 640, by: 7) {
                for x in stride(from: 0, to: 960, by: 7) {
                    UIColor(red: CGFloat((x * 13 + y) % 256) / 255,
                            green: CGFloat((y * 9 + x) % 256) / 255,
                            blue: CGFloat((x + y * 3) % 256) / 255, alpha: 1).setFill()
                    context.fill(CGRect(x: x, y: y, width: 7, height: 7))
                }
            }
        }
        return try XCTUnwrap(image.pngData())
    }

    private func pixels(_ image: UIImage) throws -> Data {
        let cgImage = try XCTUnwrap(image.cgImage)
        var output = Data(count: cgImage.width * cgImage.height * 4)
        let rendered = output.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: cgImage.width, height: cgImage.height,
                bitsPerComponent: 8, bytesPerRow: cgImage.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            return true
        }
        XCTAssertTrue(rendered)
        return output
    }
}
