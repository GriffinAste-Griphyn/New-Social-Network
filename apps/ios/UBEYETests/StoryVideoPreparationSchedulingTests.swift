import AVFoundation
import XCTest
@testable import UBEYE

@MainActor
final class StoryVideoPreparationSchedulingTests: XCTestCase {
    private func source(_ name: String) -> StoryVideoPlaybackSource {
        .init(identity: name, url: URL(string: "https://media.invalid/\(name).m3u8")!, durationSeconds: 6)
    }

    private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testSlowLeadFinishesPrerollBeforeDistantWorkStarts() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 3, stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let a = source("a"), b = source("b"), c = source("c")
        pool.prepare(sources: [a, b, c], activeIdentity: nil)
        await settle { builder.requests.count == 1 }
        let first = builder.stage(0)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(builder.identities, ["a"], "Staged readiness must not admit competing media traffic")
        builder.finish(0)
        await settle { builder.requests.count == 2 }
        XCTAssertEqual(builder.identities, ["a", "b"])
        let handoff = await pool.takePreparedPlayer(for: a, completedOnly: true)
        XCTAssertTrue(handoff?.player === first.player)
        XCTAssertTrue(handoff?.wasPrerolled == true)
        builder.finish(1)
        await settle { builder.requests.count == 3 }
        XCTAssertEqual(builder.identities, ["a", "b", "c"])
    }

    func testReversalCancelsUnfinishedOldLeadAndFencesItsLateCallbacks() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 2, stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let a = source("a"), b = source("b")
        pool.prepare(sources: [a, b], activeIdentity: nil)
        await settle { builder.requests.count == 1 }
        let oldPlayer = builder.stage(0).player
        pool.prepare(sources: [b, a], activeIdentity: nil)
        await settle { builder.requests.count == 2 }
        XCTAssertNil(oldPlayer.currentItem)
        let latePlayer = builder.stage(0, replace: true).player
        XCTAssertNil(latePlayer.currentItem, "A stale stage callback must release its own decoder")
        builder.finish(0)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(builder.identities, ["a", "b"], "Old completion must not drain the new owner's queue")
        let expected = builder.stage(1).player
        pool.prepare(sources: [b, a], activeIdentity: b.identity, promoteActiveIfNeeded: false, suspendNewWork: true)
        let handoff = await pool.takePreparedPlayer(for: b)
        XCTAssertTrue(handoff?.player === expected)
        XCTAssertNotNil(expected.currentItem)
        builder.finish(1)
        await Task.yield()
        XCTAssertNotNil(expected.currentItem, "Staged builder completion must not dispose the active handoff")
    }

    func testRequiredDestinationBypassesSlowLeadAndSuspendedSpeculation() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 2, stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let a = source("a"), b = source("b"), active = source("active")
        pool.prepare(sources: [a, b], activeIdentity: nil)
        await settle { builder.requests.count == 1 }
        let speculative = builder.stage(0).player
        pool.prepare(sources: [active, a, b], activeIdentity: active.identity, suspendNewWork: true)
        await settle { builder.requests.count == 2 }
        XCTAssertEqual(builder.identities, ["a", "active"])
        XCTAssertNil(speculative.currentItem)
        let expected = builder.stage(1).player
        let handoff = await pool.takePreparedPlayer(for: active)
        XCTAssertTrue(handoff?.player === expected)
        builder.finish(0)
        builder.finish(1)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(builder.requests.count, 2)
        XCTAssertNotNil(expected.currentItem)
    }

    func testFailureAndDeadlineAdvanceWithoutRepeatedLeadRetries() async {
        for deadline in [false, true] {
            let builder = ControlledPreparationBuilder()
            let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 2,
                preparationTimeout: deadline ? .milliseconds(35) : .seconds(8), stagedPlayerBuilder: builder.build)
            let a = source("a"), b = source("b")
            pool.prepare(sources: [a, b], activeIdentity: nil)
            await settle { builder.requests.count == 1 }
            let old = builder.stage(0).player
            if !deadline { builder.fail(0) }
            await settle { builder.requests.count == 2 }
            XCTAssertEqual(builder.identities, ["a", "b"])
            XCTAssertNil(old.currentItem)
            // A repeated viewport observation cannot immediately retry the failed lead.
            pool.prepare(sources: [a, b], activeIdentity: nil)
            XCTAssertEqual(builder.requests.count, 2)
            pool.removeAll()
            builder.finishAll()
            for _ in 0..<5 { await Task.yield() }
            XCTAssertEqual(builder.requests.count, 2, "Late deadline completion cannot restart a cleared pool")
        }
    }

    func testStagedActiveHandoffReleasesQueueWithoutAnotherViewportEvent() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 1, stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let active = source("active"), next = source("next")
        pool.prepare(sources: [active, next], activeIdentity: active.identity)
        await settle { builder.requests.count == 1 }
        let expected = builder.stage(0).player
        let handoff = await pool.takePreparedPlayer(for: active)
        XCTAssertTrue(handoff?.player === expected)
        await settle { builder.requests.count == 2 }
        XCTAssertEqual(builder.identities, ["active", "next"])
        builder.finish(0)
        await Task.yield()
        XCTAssertNotNil(expected.currentItem)
    }

    func testSuspensionCannotDrainAfterLateCompletionAndResumeReusesReadyLead() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 2, stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let a = source("a"), b = source("b")
        pool.prepare(sources: [a, b], activeIdentity: nil)
        await settle { builder.requests.count == 1 }
        builder.finish(0)
        await settle { builder.requests.count == 2 }
        pool.suspendSpeculativePreparations(activeIdentity: nil)
        builder.finish(1)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(builder.requests.count, 2)
        XCTAssertTrue(pool.hasPreparation(for: a.identity))
        pool.prepare(sources: [a, b], activeIdentity: nil)
        await settle { builder.requests.count == 3 }
        XCTAssertEqual(builder.identities, ["a", "b", "b"], "A prepared lead should survive temporary upload/buffering pressure")
    }

    func testAdmissionRespectsThroughputMeteringUploadsAndObservedCost() {
        func limit(_ throughput: Double?, metered: Bool = false, upload: Bool = false,
                   limited: Bool = false, cost: Double? = nil, duration: Double? = 6) -> Int {
            StoryPreparationAdmissionPolicy.limit(configured: 3, throughput: throughput, metered: metered,
                uploading: upload, resourceLimited: limited, estimatedSeconds: cost, leadDuration: duration)
        }
        XCTAssertEqual(limit(nil), 2)
        XCTAssertEqual(limit(.nan), 2)
        XCTAssertEqual(limit(1_000_000), 1)
        XCTAssertEqual(limit(20_000_000), 3)
        XCTAssertEqual(limit(20_000_000, metered: true), 2)
        XCTAssertEqual(limit(20_000_000, upload: true), 1)
        XCTAssertEqual(limit(20_000_000, limited: true), 1)
        XCTAssertEqual(limit(20_000_000, cost: 4), 1)
        XCTAssertEqual(limit(20_000_000, cost: 2), 3)
        XCTAssertEqual(limit(20_000_000, cost: 1, duration: 1), 1)
        XCTAssertEqual(StoryPreparationAdmissionPolicy.limit(configured: 0, throughput: 20_000_000,
            metered: false, uploading: false, resourceLimited: false, estimatedSeconds: 0.1, leadDuration: 6), 0)
        XCTAssertEqual(StoryPreparationAdmissionPolicy.timeout(estimatedSeconds: 100), .seconds(8))
        XCTAssertEqual(StoryPreparationAdmissionPolicy.timeout(estimatedSeconds: 0.1), .seconds(3))
    }

    func testParallelPreparationIsBoundedAndPreservesUsefulWorkOnReversal() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 3, preparationConcurrency: 2,
            stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let a = source("parallel-a"), b = source("parallel-b"), c = source("parallel-c")
        pool.prepare(sources: [a, b, c], activeIdentity: nil)
        await settle { builder.requests.count == 2 }
        let first = builder.stage(0).player
        let second = builder.stage(1).player
        pool.prepare(sources: [b, a, c], activeIdentity: nil)
        XCTAssertNotNil(first.currentItem)
        XCTAssertNotNil(second.currentItem)
        XCTAssertEqual(builder.identities, [a.identity, b.identity], "Reversal within the admitted window must not restart either transfer")
        builder.finish(1)
        await settle { builder.requests.count == 3 }
        XCTAssertEqual(builder.identities, [a.identity, b.identity, c.identity])
        XCTAssertEqual(builder.requests.filter { $0.continuation != nil }.count, 2)
        pool.removeAll()
        XCTAssertNil(first.currentItem)
        XCTAssertNil(second.currentItem)
        let late = builder.stage(2).player
        XCTAssertNil(late.currentItem, "A canceled second lane cannot republish a decoder")
    }

    func testOrdinaryStartupKeepsNearestTransferAndRequiredHandoffDoesNotRestartIt() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 3, preparationConcurrency: 2,
            stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let active = source("required"), a = source("nearest"), b = source("distant"), c = source("later")
        pool.prepare(sources: [a, b, c], activeIdentity: nil)
        await settle { builder.requests.count == 2 }
        let nearest = builder.stage(0).player
        let distant = builder.stage(1).player
        pool.suspendSpeculativePreparations(activeIdentity: active.identity, preservingNearest: true)
        pool.prepare(sources: [active, a, b, c], activeIdentity: active.identity,
            suspendNewWork: true, preservingNearestInFlight: true)
        await settle { builder.requests.count == 3 }
        let required = builder.stage(2).player
        XCTAssertNotNil(nearest.currentItem)
        XCTAssertNil(distant.currentItem)
        if #available(iOS 26.0, *) {
            XCTAssertEqual(nearest.networkResourcePriority, .low)
            XCTAssertEqual(required.networkResourcePriority, .high)
        }
        let activeHandoff = await pool.takePreparedPlayer(for: active)
        XCTAssertTrue(activeHandoff?.player === required)
        XCTAssertEqual(builder.identities, [a.identity, b.identity, active.identity])
        pool.prepare(sources: [a, b, c], activeIdentity: a.identity,
            suspendNewWork: true, preservingNearestInFlight: true)
        let nextHandoff = await pool.takePreparedPlayer(for: a)
        XCTAssertTrue(nextHandoff?.player === nearest, "The next swipe adopts the original transfer, not a restarted stream")
        XCTAssertEqual(builder.requests.count, 3, "No distant preparation is admitted during startup")
        builder.finish(0)
        builder.finish(2)
        await Task.yield()
        XCTAssertNotNil(required.currentItem)
        XCTAssertNotNil(nearest.currentItem)
        required.replaceCurrentItem(with: nil)
        nearest.replaceCurrentItem(with: nil)
    }

    func testConfirmedBufferingOrResourcePressureCancelsPreservedStartupWork() async {
        let builder = ControlledPreparationBuilder()
        let pool = StoryVideoPlaybackPool(maxPreparedPlayers: 2, stagedPlayerBuilder: builder.build)
        defer { pool.removeAll(); builder.finishAll() }
        let next = source("next"), later = source("later")
        pool.prepare(sources: [next, later], activeIdentity: nil)
        await settle { builder.requests.count == 1 }
        let player = builder.stage(0).player
        pool.suspendSpeculativePreparations(activeIdentity: "visible", preservingNearest: true)
        XCTAssertNotNil(player.currentItem)
        // The exact suspension used by confirmed stalls/serious resource pressure.
        pool.suspendSpeculativePreparations(activeIdentity: "visible", preservingNearest: false)
        XCTAssertNil(player.currentItem)
        builder.finish(0)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(builder.requests.count, 1, "Canceled startup completion cannot restart distant traffic")
    }

    func testStartupPhaseDoesNotConfuseFirstFrameBufferingWithRecovery() {
        let monitor = NetworkQualityMonitor(startsMonitoring: false)
        defer { monitor.clearActivePlayback(identity: "phase-test") }
        monitor.beginActivePlayback(identity: "phase-test")
        XCTAssertTrue(monitor.isStartingPlayback(identity: "phase-test"))
        XCTAssertTrue(monitor.isActivePlaybackBuffering)
        XCTAssertEqual(monitor.preparedPlayerLimit, 0, "Ordinary startup cannot admit new speculative transfers")
        monitor.recordConfirmedPlaybackStall(identity: "phase-test")
        XCTAssertFalse(monitor.isStartingPlayback(identity: "phase-test"), "A real stall before first frame ends the startup exception")
        XCTAssertFalse(monitor.preservesNearestPreparation)
        monitor.setActivePlayback(identity: "phase-test", buffering: false)
        XCTAssertTrue(monitor.isHealthyPlayback(identity: "phase-test"))
        monitor.beginActivePlayback(identity: "phase-test", recovering: true)
        XCTAssertFalse(monitor.isStartingPlayback(identity: "phase-test"), "Player recovery must not reopen the startup exception")
    }

    func testThroughputChangesNotifyWhenOnlyConcurrencyOrStartupRetentionChanges() throws {
        let monitor = NetworkQualityMonitor(startsMonitoring: false)
        guard monitor.playerPreparationMode == .standard, !StoryUploadPriority.shared.isUploading else {
            throw XCTSkip("This notification regression requires an unrestricted test device")
        }
        monitor.recordPlaybackObservation(observedBitrate: 20_000_000, stalls: 0)
        XCTAssertEqual(monitor.preparationConcurrencyLimit, 2)
        monitor.recordPlaybackObservation(observedBitrate: 8_000_000, stalls: 0)
        let originalBudget = monitor.workBudget
        let changed = expectation(description: "Concurrency change publishes a budget event")
        let token = NotificationCenter.default.addObserver(forName: NetworkQualityMonitor.playbackBudgetChanged,
            object: nil, queue: nil) { _ in changed.fulfill() }
        monitor.recordPlaybackObservation(observedBitrate: 8_000_000, stalls: 0)
        NotificationCenter.default.removeObserver(token)
        XCTAssertEqual(monitor.workBudget, originalBudget)
        XCTAssertEqual(monitor.preparationConcurrencyLimit, 1)
        wait(for: [changed], timeout: 1)

        monitor.beginActivePlayback(identity: "headroom-change")
        XCTAssertTrue(monitor.preservesNearestPreparation)
        // Reach a low-throughput state while all start budgets remain zero.
        monitor.recordPlaybackObservation(observedBitrate: 500_000, stalls: 0)
        let startupBudget = monitor.workBudget
        let revoked = expectation(description: "Startup retention change publishes a budget event")
        let startupToken = NotificationCenter.default.addObserver(forName: NetworkQualityMonitor.playbackBudgetChanged,
            object: nil, queue: nil) { _ in revoked.fulfill() }
        monitor.recordPlaybackObservation(observedBitrate: 500_000, stalls: 0)
        NotificationCenter.default.removeObserver(startupToken)
        XCTAssertEqual(monitor.workBudget, startupBudget)
        XCTAssertFalse(monitor.preservesNearestPreparation)
        wait(for: [revoked], timeout: 1)
        monitor.clearActivePlayback(identity: "headroom-change")
    }

    func testStartupRetentionAndConcurrencyRespectMeasuredHeadroomAndThermalTransitions() {
        func preserves(_ thermal: ProcessInfo.ThermalState = .fair, lowPower: Bool = false,
                       lowData: Bool = false, uploading: Bool = false, connected: Bool = true,
                       throughput: Double? = nil, memory: Bool = false) -> Bool {
            let mode = StoryPreheatPolicy.preparationMode(lowDataMode: lowData, lowPowerMode: lowPower,
                thermalState: thermal, memoryPressure: memory, throughput: throughput)
            return StoryPreheatPolicy.preservesNearestDuringStartup(starting: true, connected: connected,
                uploading: uploading, lowDataMode: lowData, resourceLimited: mode != .standard, throughput: throughput)
        }
        XCTAssertTrue(preserves())
        XCTAssertFalse(preserves(.serious))
        XCTAssertFalse(preserves(.critical))
        XCTAssertFalse(preserves(lowPower: true))
        XCTAssertFalse(preserves(lowData: true))
        XCTAssertFalse(preserves(uploading: true))
        XCTAssertFalse(preserves(connected: false))
        XCTAssertFalse(preserves(throughput: 1_000_000))
        XCTAssertFalse(preserves(memory: true))
        func concurrency(_ throughput: Double?, metered: Bool = false, uploading: Bool = false,
                         limited: Bool = false, admitted: Int = 3) -> Int {
            StoryPreparationAdmissionPolicy.concurrency(admitted: admitted, throughput: throughput,
                metered: metered, uploading: uploading, resourceLimited: limited)
        }
        XCTAssertEqual(concurrency(nil), 1)
        XCTAssertEqual(concurrency(.nan), 1)
        XCTAssertEqual(concurrency(11_999_999), 1)
        XCTAssertEqual(concurrency(12_000_000), 2)
        XCTAssertEqual(concurrency(80_000_000), 2)
        XCTAssertEqual(concurrency(80_000_000, metered: true), 1)
        XCTAssertEqual(concurrency(80_000_000, uploading: true), 1)
        XCTAssertEqual(concurrency(80_000_000, limited: true), 1)
        XCTAssertEqual(concurrency(80_000_000, admitted: 0), 0)
    }

    func testPreparationEstimateIsBoundedFreshAndPathScoped() {
        var history = StoryPreparationCostHistory()
        history.record(seconds: 0.2, path: "standard", now: 10)
        history.record(seconds: 4, path: "cellular", now: 10)
        history.record(seconds: .nan, path: "standard", now: 11)
        XCTAssertEqual(history.estimate(path: "standard", now: 11), 0.2)
        XCTAssertEqual(history.estimate(path: "cellular", now: 11), 4)
        XCTAssertNil(history.estimate(path: "standard", now: 131))
        XCTAssertNil(history.estimate(path: "standard", now: 9))
        for offset in 0..<9 { history.record(seconds: 1, path: "standard", now: Double(20 + offset)) }
        XCTAssertEqual(history.estimate(path: "standard", now: 30), 1)
        XCTAssertNil(history.estimate(path: "cellular", now: 30))
    }
}

/// Deliberately ignores task cancellation until released, like a late provider
/// callback. Tests control staging and completion independently without networking.
@MainActor
private final class ControlledPreparationBuilder {
    final class Request {
        let source: StoryVideoPlaybackSource
        let publish: @MainActor (StoryVideoPlaybackPool.PreparedPlayer) -> Void
        var continuation: CheckedContinuation<StoryVideoPlaybackPool.PreparedPlayer?, Never>?
        var staged: StoryVideoPlaybackPool.PreparedPlayer?
        init(source: StoryVideoPlaybackSource, publish: @escaping @MainActor (StoryVideoPlaybackPool.PreparedPlayer) -> Void,
             continuation: CheckedContinuation<StoryVideoPlaybackPool.PreparedPlayer?, Never>) {
            self.source = source; self.publish = publish; self.continuation = continuation
        }
    }
    var requests: [Request] = []
    var identities: [String] { requests.map(\.source.identity) }

    func build(_ source: StoryVideoPlaybackSource,
               _ publish: @escaping @MainActor (StoryVideoPlaybackPool.PreparedPlayer) -> Void) async -> StoryVideoPlaybackPool.PreparedPlayer? {
        await withCheckedContinuation { requests.append(Request(source: source, publish: publish, continuation: $0)) }
    }

    @discardableResult func stage(_ index: Int, replace: Bool = false) -> StoryVideoPlaybackPool.PreparedPlayer {
        let request = requests[index]
        if let staged = request.staged, !replace { return staged }
        let prepared = StoryVideoPlaybackPool.PreparedPlayer(
            player: AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition())),
            playbackURL: request.source.url, cacheState: "test", handoffStage: .staged)
        request.staged = prepared
        request.publish(prepared)
        return prepared
    }

    func finish(_ index: Int) {
        let request = requests[index]
        guard let continuation = request.continuation else { return }
        let staged = stage(index)
        request.continuation = nil
        continuation.resume(returning: StoryVideoPlaybackPool.PreparedPlayer(player: staged.player,
            playbackURL: request.source.url, cacheState: "test", wasPrerolled: true, displaySurface: staged.displaySurface))
    }

    func fail(_ index: Int) {
        let continuation = requests[index].continuation
        requests[index].continuation = nil
        continuation?.resume(returning: nil)
    }

    func finishAll() { for index in requests.indices { fail(index) } }
}
