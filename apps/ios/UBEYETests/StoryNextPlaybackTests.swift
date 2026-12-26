import AVFoundation
import XCTest
@testable import UBEYE

final class StoryNextPlaybackTests: XCTestCase {
    func testStartupReservesExactlyOneNextPlayerOnlyWithActiveDataAndMeasuredHeadroom() {
        let configured = MediaWorkBudget(players: 3, images: 4, stacks: 2, persistentVideos: 2, offlineHLS: 1)
        func budget(starting: Bool = true, buffer: Double = 0.75, rate: Double? = 12_000_000,
                    upload: Bool = false, constrained: Bool = false, limited: Bool = false, online: Bool = true) -> MediaWorkBudget {
            MediaWorkBudget.resolve(uploading: upload, connected: online, visiblePlayback: true,
                buffering: true, constrained: constrained, resourceLimited: limited, throughput: rate,
                configured: configured, starting: starting, bufferedAhead: buffer)
        }
        XCTAssertEqual(budget(), MediaWorkBudget(players: 1, images: 0, stacks: 0, persistentVideos: 0, offlineHLS: 0))
        for blocked in [budget(starting: false), budget(buffer: 0.74), budget(buffer: .nan),
                        budget(rate: nil), budget(rate: 11_999_999), budget(rate: .infinity),
                        budget(upload: true), budget(constrained: true), budget(limited: true), budget(online: false)] {
            XCTAssertEqual(blocked.players, 0)
        }
    }

    @MainActor
    func testNearestCanStageBesideActiveStartupWithoutStartingDistantPlayers() async throws {
        let active = StoryVideoPlaybackSource(identity: "active", url: URL(string: "https://example.invalid/active.m3u8")!)
        let next = StoryVideoPlaybackSource(identity: "next", url: URL(string: "https://example.invalid/next.m3u8")!)
        let distant = StoryVideoPlaybackSource(identity: "distant", url: URL(string: "https://example.invalid/distant.m3u8")!)
        var built: [String] = []
        var players: [AVPlayer] = []
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 3, stagedPlayerBuilder: { source, staged in
            built.append(source.identity)
            let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
            players.append(player)
            let entry = StoryVideoPlaybackPool.PreparedPlayer(player: player, playbackURL: source.url, cacheState: "test", handoffStage: .staged)
            staged(entry)
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return entry
        })
        defer { pool.removeAll() }
        pool.prepare(sources: [active, next, distant], activeIdentity: active.identity, allowingNearestDuringStartup: true)
        for _ in 0..<100 where built.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(Set(built), Set(["active", "next"]))
        XCTAssertEqual(built.count, 2)
        if #available(iOS 26.0, *) {
            XCTAssertEqual(players[0].networkResourcePriority, .high)
            XCTAssertEqual(players[1].networkResourcePriority, .low)
        }
        let handoff = await pool.takePreparedPlayer(for: next)
        XCTAssertTrue(handoff?.player === players[1], "Navigation must adopt the existing next player")
        XCTAssertNotNil(handoff?.player.currentItem)
        pool.prepare(sources: [active, next, distant], activeIdentity: active.identity, suspendNewWork: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(built.contains("distant"))
        handoff?.player.replaceCurrentItem(with: nil)
    }
}
