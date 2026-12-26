import XCTest
@testable import UBEYE

final class StoryUploadStageSchedulingTests: XCTestCase {
    @MainActor
    func testSecondVideoPreparesEarlyAndTransfersDuringFirstFinalizationInOrder() async {
        let queue = StoryBatchTransferQueue()
        let firstStarted = expectation(description: "first bytes")
        let secondPrepared = expectation(description: "second prepares without transfer slot")
        let firstFinalizing = expectation(description: "first finalization")
        let secondTransferred = expectation(description: "second bytes")
        var releaseBytes: CheckedContinuation<Void, Never>?
        var releaseCompletion: CheckedContinuation<Void, Never>?
        var events: [String] = []
        queue.enqueueStages(assetKind: .video) { stages, complete in
            try? await stages.beforeTransfer()
            events.append("first-transfer")
            await withCheckedContinuation { releaseBytes = $0; firstStarted.fulfill() }
            stages.didTransfer()
            try? await complete()
            await withCheckedContinuation { releaseCompletion = $0; firstFinalizing.fulfill() }
            events.append("first-complete")
        }
        queue.enqueueStages(assetKind: .video) { stages, complete in
            secondPrepared.fulfill()
            try? await stages.beforeTransfer()
            events.append("second-transfer")
            stages.didTransfer()
            secondTransferred.fulfill()
            try? await complete()
            events.append("second-complete")
        }
        await fulfillment(of: [firstStarted, secondPrepared], timeout: 2)
        XCTAssertEqual(events, ["first-transfer"])
        releaseBytes?.resume()
        await fulfillment(of: [firstFinalizing, secondTransferred], timeout: 2)
        XCTAssertEqual(events, ["first-transfer", "second-transfer"])
        releaseCompletion?.resume()
        await queue.finish()
        XCTAssertEqual(events, ["first-transfer", "second-transfer", "first-complete", "second-complete"])
    }

    @MainActor
    func testFailedAndAlreadyTransferredItemsDoNotBreakEarlierTransferBarrier() async {
        let queue = StoryBatchTransferQueue(maxConcurrentPhotos: 2)
        let firstStarted = expectation(description: "earlier photo")
        let bypassed = expectation(description: "receipt bypass")
        var release: CheckedContinuation<Void, Never>?
        var videoStarted = false
        queue.enqueueStages(assetKind: .image) { stages, complete in
            try? await stages.beforeTransfer()
            await withCheckedContinuation { release = $0; firstStarted.fulfill() }
            stages.didTransfer()
            try? await complete()
        }
        queue.enqueueStages(assetKind: .image) { _, _ in /* preparation fails */ }
        queue.enqueueStages(assetKind: .image) { stages, complete in
            stages.didTransfer() // Receipt needs no network permit, but preserves prior dependencies.
            bypassed.fulfill()
            try? await complete()
        }
        queue.enqueueStages(assetKind: .video) { stages, complete in
            try? await stages.beforeTransfer()
            videoStarted = true
            stages.didTransfer()
            try? await complete()
        }
        await fulfillment(of: [firstStarted, bypassed], timeout: 2)
        XCTAssertFalse(videoStarted)
        release?.resume()
        await queue.finish()
        XCTAssertTrue(videoStarted)
    }

    @MainActor
    func testCancellingTransferOrCompletionWaitSettlesWithoutCancellingPredecessor() async {
        for waitForCompletion in [false, true] {
            let queue = StoryBatchTransferQueue()
            let firstStarted = expectation(description: "blocked predecessor")
            let waiting = expectation(description: "later operation waits")
            let settled = expectation(description: "cancelled operation settles promptly")
            var release: CheckedContinuation<Void, Never>?
            var worker: Task<Void, Error>?
            var firstFinished = false
            queue.enqueueStages(assetKind: .video) { stages, _ in
                try? await stages.beforeTransfer()
                if waitForCompletion { stages.didTransfer() }
                await withCheckedContinuation { release = $0; firstStarted.fulfill() }
                stages.didTransfer()
                firstFinished = true
            }
            queue.enqueueStages(assetKind: .video) { stages, complete in
                let task = Task {
                    waiting.fulfill()
                    if waitForCompletion { stages.didTransfer(); try await complete() }
                    else { try await stages.beforeTransfer() }
                    XCTFail("Cancelled waiter reached network/publication")
                }
                worker = task
                do { try await task.value; XCTFail("Expected cancellation") }
                catch { XCTAssertTrue(error is CancellationError) }
                settled.fulfill()
            }
            await fulfillment(of: [firstStarted, waiting], timeout: 2)
            worker?.cancel()
            await fulfillment(of: [settled], timeout: 2)
            XCTAssertFalse(firstFinished)
            release?.resume()
            await queue.finish()
            XCTAssertTrue(firstFinished)
        }
    }
}
