import SwiftUI

enum StoryImageContentMode: String, Codable, Hashable {
    case fit
    case fill
}

enum StoryVideoFramingPolicy {
    static func contentMode(width: Int?, height: Int?) -> StoryImageContentMode {
        guard let width, let height, width > 0, height > 0 else {
            // Preserve the whole frame when legacy playback dimensions are absent.
            return .fit
        }

        // Extend story-shaped portrait video to the top. Wider video must retain
        // its composition instead of being cropped into the tall viewer frame.
        let aspectRatio = CGFloat(width) / CGFloat(height)
        return aspectRatio <= StoryMediaContract.aspectRatio + 0.01 ? .fill : .fit
    }
}


struct StoryCanvasLayout: Equatable {
    static let aspectRatio = StoryMediaContract.aspectRatio
    static let playbackPixelSize = StoryMediaContract.playbackPixelSize
    static let thumbnailPixelSize = StoryMediaContract.thumbnailPixelSize

    let frame: CGRect

    init(
        containerSize: CGSize,
        reservedTopHeight: CGFloat = 0,
        reservedBottomHeight: CGFloat = 0,
        extendsToTop: Bool = false
    ) {
        let containerWidth = max(containerSize.width, 0)
        let containerHeight = max(containerSize.height, 0)
        let topHeight = max(reservedTopHeight, 0)
        let availableHeight = max(
            containerHeight - topHeight - max(reservedBottomHeight, 0),
            0
        )
        // A story canvas must fit both axes. Deriving its width from the full
        // available height can make it wider than the device and silently crop
        // the left and right edges, which presents as a small zoom on tall
        // screens.
        let canvasWidth = min(
            containerWidth,
            availableHeight * Self.aspectRatio
        )
        let canvasHeight = canvasWidth > 0
            ? canvasWidth / Self.aspectRatio
            : 0
        let centeredY = (containerHeight - canvasHeight) / 2
        let maximumY = topHeight + availableHeight - canvasHeight
        let fittedY = max(topHeight, min(centeredY, maximumY))

        frame = CGRect(
            x: (containerWidth - canvasWidth) / 2,
            // The viewer extends upward while preserving the fitted bottom edge.
            // Composer canvases keep their canonical 9:16 geometry.
            y: extendsToTop ? topHeight : fittedY,
            width: canvasWidth,
            height: canvasHeight + (extendsToTop ? fittedY - topHeight : 0)
        )
    }
}

struct StoryComposerCanvasLayout {
    let frame: CGRect

    init(containerSize: CGSize) {
        let width = max(containerSize.width, 0)
        let height = max(containerSize.height, 0)
        // Match the camera's edge-to-edge preview while retaining the canonical
        // canvas coordinates used to position and publish story overlays.
        let canvasWidth = max(width, height * StoryMediaContract.aspectRatio)
        let canvasHeight = canvasWidth / StoryMediaContract.aspectRatio
        frame = CGRect(
            x: (width - canvasWidth) / 2,
            y: (height - canvasHeight) / 2,
            width: canvasWidth,
            height: canvasHeight
        )
    }
}

private struct StoryCanvasFrameModifier: ViewModifier {
    let frame: CGRect
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(
                width: frame.width,
                height: frame.height
            )
            .position(
                x: frame.midX,
                y: frame.midY
            )
            .clipShape(
                RoundedRectangle(
                    cornerRadius: max(cornerRadius, 0),
                    style: .continuous
                )
            )
    }
}

extension View {
    func storyCanvasFrame(
        _ layout: StoryCanvasLayout,
        cornerRadius: CGFloat = 0
    ) -> some View {
        modifier(
            StoryCanvasFrameModifier(
                frame: layout.frame,
                cornerRadius: cornerRadius
            )
        )
    }

    func storyComposerCanvasFrame(in containerSize: CGSize) -> some View {
        modifier(
            StoryCanvasFrameModifier(
                frame: StoryComposerCanvasLayout(containerSize: containerSize).frame,
                cornerRadius: 0
            )
        )
        .frame(width: max(containerSize.width, 0), height: max(containerSize.height, 0))
        .clipped()
    }
}

struct StoryCanvasForegroundImage: View {
    let image: Image
    var verticalContentOffsetFraction: CGFloat = 0
    var contentMode: StoryImageContentMode = .fit

    var body: some View {
        GeometryReader { proxy in
            image
                .resizable()
                .aspectRatio(contentMode: contentMode == .fill ? .fill : .fit)
                .frame(
                    width: proxy.size.width,
                    height: proxy.size.height,
                    alignment: .center
                )
                .offset(y: proxy.size.height * verticalContentOffsetFraction)
        }
    }
}

struct StoryCanvasBackground: View {
    var body: some View {
        Color.black
    }
}

struct StoryCanvasImage: View {
    let image: Image
    var verticalContentOffsetFraction: CGFloat = 0
    var contentMode: StoryImageContentMode = .fit

    var body: some View {
        StoryCanvasBackground()
            .overlay {
                StoryCanvasForegroundImage(
                    image: image,
                    verticalContentOffsetFraction: verticalContentOffsetFraction,
                    contentMode: contentMode
                )
            }
            .clipped()
    }
}

enum StoryImageVerticalAlignmentPolicy {
    static func correctionFraction(for image: UIImage) -> CGFloat {
        guard let cgImage = image.cgImage,
              cgImage.width > 0,
              cgImage.height > 0,
              cgImage.bitsPerPixel % 8 == 0,
              let data = cgImage.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else {
            return 0
        }

        let bytesPerPixel = cgImage.bitsPerPixel / 8
        let usesLittleEndian32BitOrder = cgImage.bitsPerPixel == 32 &&
            cgImage.bitmapInfo.contains(.byteOrder32Little)
        let alphaOffset: Int
        switch cgImage.alphaInfo {
        case .premultipliedFirst, .first:
            alphaOffset = usesLittleEndian32BitOrder ? bytesPerPixel - 1 : 0
        case .premultipliedLast, .last:
            alphaOffset = usesLittleEndian32BitOrder ? 0 : bytesPerPixel - 1
        default:
            return 0
        }
        guard alphaOffset >= 0, alphaOffset < bytesPerPixel else {
            return 0
        }

        let sampledXPositions = [0.25, 0.5, 0.75].map {
            min(max(Int(CGFloat(cgImage.width - 1) * $0), 0), cgImage.width - 1)
        }
        let visibilityThreshold: UInt8 = 8
        func rowHasVisibleContent(_ y: Int) -> Bool {
            sampledXPositions.contains { x in
                let offset = y * cgImage.bytesPerRow + x * bytesPerPixel + alphaOffset
                return bytes[offset] > visibilityThreshold
            }
        }

        guard let firstVisibleRow = (0..<cgImage.height).first(where: rowHasVisibleContent),
              let lastVisibleRow = (0..<cgImage.height).reversed().first(where: rowHasVisibleContent) else {
            return 0
        }

        let topPadding = firstVisibleRow
        let bottomPadding = cgImage.height - lastVisibleRow - 1
        let paddingAsymmetry = bottomPadding - topPadding
        guard abs(paddingAsymmetry) >= max(cgImage.height / 100, 2) else {
            return 0
        }

        return CGFloat(paddingAsymmetry) / CGFloat(cgImage.height) / 2
    }
}
