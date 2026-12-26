import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import UBEYE

/// Exercises the rendered AVPlayerLayer endpoint rather than manually declaring
/// a decoded frame ready. Durations are local-fixture diagnostics, not a network
/// or physical-device speedup claim.
final class StoryVisibleFrameTests: XCTestCase {
    @MainActor
    func testColdPlaybackRevealsAnActualLayerFrameExactlyOnce() async throws {
        try await verifyVisibleFrame(prepared: false)
    }

    @MainActor
    func testPreparedPoolHandoffRevealsAnActualLayerFrameExactlyOnce() async throws {
        try await verifyVisibleFrame(prepared: true)
    }

    @MainActor
    private func verifyVisibleFrame(prepared: Bool) async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["MEDIA_FIXTURE_DIRECTORY"] ?? environment["TEST_RUNNER_MEDIA_FIXTURE_DIRECTORY"]
        let fixture = directory.map { URL(fileURLWithPath: $0, isDirectory: true) }
            .map { $0.appendingPathComponent("audit-motion.mp4") }
            ?? MediaRegressionFixtures.directory.appendingPathComponent("audit-motion.mp4")
        guard FileManager.default.fileExists(atPath: fixture.path) else {
            throw XCTSkip("Generate the synthetic motion fixture for actual layer-readiness coverage")
        }
        let asset = AVURLAsset(url: fixture)
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let size = try await XCTUnwrap(tracks.first).load(.naturalSize)
        let source = StoryVideoPlaybackSource(identity: "visible-frame-\(UUID())", url: fixture,
            durationSeconds: duration, pixelWidth: Int(size.width), pixelHeight: Int(size.height))
        let pool = prepared ? StoryVideoPlaybackPool() : nil
        let controller = AutoPlayVideoPlaybackController()
        let probe = VisibleFrameProbe()
        var preparationMilliseconds = 0
        defer { controller.stop(reason: "visible_frame_test_complete"); pool?.removeAll() }

        if let pool {
            let started = ProcessInfo.processInfo.systemUptime
            let observer = NotificationCenter.default.addObserver(
                forName: StoryVideoPlaybackPool.preparationAvailable, object: pool, queue: .main
            ) { notification in
                guard notification.userInfo?["identity"] as? String == source.identity else { return }
                MainActor.assumeIsolated {
                    probe.preparationFrameReady = notification.userInfo?["frameReady"] as? Bool == true
                    probe.preparationCompleted = true
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            // Required preparation is independent of the machine's current
            // speculative budget and still uses the production AVPlayer builder.
            pool.prepare(sources: [source], activeIdentity: source.identity)
            try await waitUntil { probe.preparationCompleted }
            preparationMilliseconds = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
            XCTAssertTrue(pool.hasPreparation(for: source.identity))
            XCTAssertTrue(probe.preparationFrameReady, "Pool readiness must include an actual time-zero layer frame before navigation")
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let host = UIHostingController(rootView: VisibleFrameHarness(controller: controller, probe: probe))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer {
            controller.stop(reason: "visible_frame_window_dismissed")
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        let started = ProcessInfo.processInfo.systemUptime
        controller.play(source: source, expectedDuration: duration, playerPool: pool, refreshSource: { nil },
            isPaused: true, onReadyForPlayback: { [weak controller] in
                probe.readyCount += 1
                if probe.firstReadyAt == nil { probe.firstReadyAt = ProcessInfo.processInfo.systemUptime }
                probe.readyWasLayerBacked = controller?.displaySurface?.playerLayer.isReadyForDisplay == true
            }, onProgress: { _ in }, onFinished: {})
        try await waitUntil { controller.isReadyForPlayback && probe.readyCount > 0 }
        let player = try XCTUnwrap(controller.player)
        let surface = try XCTUnwrap(controller.displaySurface)
        let presentation = try XCTUnwrap(player.currentItem).presentationSize
        XCTAssertTrue(probe.readyWasLayerBacked)
        XCTAssertGreaterThan(probe.layerReadyCount, 0)
        XCTAssertTrue(probe.attachedPlayer === player)
        XCTAssertTrue(surface.playerLayer.isReadyForDisplay)
        XCTAssertTrue(surface.player === player)
        XCTAssertNotNil(surface.window)
        XCTAssertGreaterThan(presentation.width, 0)
        XCTAssertGreaterThan(presentation.height, 0)
        XCTAssertFalse(controller.hasTerminalPlaybackFailure)
        if let pool { XCTAssertFalse(pool.hasPreparation(for: source.identity), "The viewer must consume its prepared entry") }

        // SwiftUI can install the same surface repeatedly. Real layer callbacks
        // must not create a second player or publish a second visible first frame.
        host.rootView = VisibleFrameHarness(controller: controller, probe: probe)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(controller.player === player)
        XCTAssertTrue(controller.displaySurface === surface)
        XCTAssertEqual(probe.readyCount, 1)
        let milliseconds = Int((try XCTUnwrap(probe.firstReadyAt) - started) * 1_000)
        let diagnostic = "STORY_VISIBLE_FRAME_BENCHMARK case=\(prepared ? "prepared" : "cold") source=local_synthetic endpoint=avplayer_layer_ready duration_ms=\(milliseconds) preparation_ms=\(preparationMilliseconds) width=\(Int(presentation.width)) height=\(Int(presentation.height)) ready_count=\(probe.readyCount)"
        print(diagnostic)
        let attachment = XCTAttachment(string: diagnostic)
        attachment.lifetime = .keepAlways
        add(attachment)
        controller.stop(reason: "visible_frame_test_dismissal")
        XCTAssertNil(player.currentItem)
        XCTAssertNil(surface.player)
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard predicate() else {
            throw NSError(domain: "StoryVisibleFrameTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Actual player/layer readiness did not complete within five seconds"])
        }
    }
}

@MainActor
private final class VisibleFrameProbe {
    var preparationFrameReady = false
    var preparationCompleted = false
    weak var attachedPlayer: AVPlayer?
    var layerReadyCount = 0
    var readyCount = 0
    var readyWasLayerBacked = false
    var firstReadyAt: TimeInterval?
}

@MainActor
private struct VisibleFrameHarness: View {
    @ObservedObject var controller: AutoPlayVideoPlaybackController
    let probe: VisibleFrameProbe

    var body: some View {
        AspectFitVideoPlayer(player: controller.player, surface: controller.displaySurface,
            onPlayerAttached: { player in
                probe.attachedPlayer = player
                controller.playerDidAttach(player)
            }, onReadyForDisplay: { player in
                probe.layerReadyCount += 1
                controller.revealVideo(player: player, reason: "layer_ready")
            })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
