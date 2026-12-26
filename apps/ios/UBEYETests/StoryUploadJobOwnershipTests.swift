import XCTest
@testable import UBEYE

final class StoryUploadJobOwnershipTests: XCTestCase {
    @MainActor
    func testPromotingOnHealthyWifiKeepsTheSameTransferAndIdentity() async throws {
        let id = UUID().uuidString.lowercased()
        let owner = StoryUploadJobOwnership(clientUploadId: id, observeNetwork: false)
        let started = expectation(description: "private transfer")
        var release: CheckedContinuation<Int, Error>?
        var policies: [Bool] = []
        let task = Task {
            try await owner.transfer { restricted in
                policies.append(restricted)
                return try await withCheckedThrowingContinuation { release = $0; started.fulfill() }
            }
        }
        owner.own(task)
        await fulfillment(of: [started], timeout: 2)
        owner.promote()
        XCTAssertEqual(owner.jobID, "pending-story-\(id)")
        XCTAssertEqual(owner.priority, .submitted)
        XCTAssertFalse(task.isCancelled)
        XCTAssertEqual(policies, [true])
        release?.resume(returning: 7)
        let value = try await task.value
        XCTAssertEqual(value, 7)
        XCTAssertEqual(policies, [true])
        owner.finish()
    }

    @MainActor
    func testPolicyReplayWaitsForCancelledChildToSettle() async throws {
        let owner = StoryUploadJobOwnership(observeNetwork: false)
        let started = expectation(description: "private transfer")
        let cancelled = expectation(description: "policy cancels child")
        var settle: CheckedContinuation<Void, Never>?
        var events: [String] = []
        let task = Task {
            try await owner.transfer { restricted in
                if restricted {
                    events.append("private")
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { settle = $0; started.fulfill() }
                    } onCancel: { cancelled.fulfill() }
                    events.append("settled")
                    try Task.checkCancellation()
                }
                events.append("submitted")
                return 9
            }
        }
        owner.own(task)
        await fulfillment(of: [started], timeout: 2)
        owner.promote()
        owner.networkChanged(limited: true)
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(events, ["private"])
        XCTAssertFalse(task.isCancelled, "Policy interruption must not cancel the submitted operation")
        settle?.resume()
        let result = try await task.value
        XCTAssertEqual(result, 9)
        XCTAssertEqual(events, ["private", "settled", "submitted"])
        owner.finish()
    }

    @MainActor
    func testUserCancellationDuringPolicySettlementCannotReplay() async throws {
        let owner = StoryUploadJobOwnership(observeNetwork: false)
        let started = expectation(description: "private request")
        let cancelled = expectation(description: "request cancel")
        var settle: CheckedContinuation<Void, Never>?
        var calls = 0
        let task = Task {
            try await owner.transfer { _ in
                calls += 1
                await withTaskCancellationHandler {
                    await withCheckedContinuation { settle = $0; started.fulfill() }
                } onCancel: { cancelled.fulfill() }
                try Task.checkCancellation()
                return 1
            }
        }
        owner.own(task)
        await fulfillment(of: [started], timeout: 2)
        owner.promote()
        owner.networkChanged(limited: true)
        await fulfillment(of: [cancelled], timeout: 2)
        owner.cancel()
        settle?.resume()
        do { _ = try await task.value; XCTFail("Cancelled submission cannot resume") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls, 1)
        owner.finish()
    }

    @MainActor
    func testAccountChangeCancelsOwnedOperationWithoutPolicyReplay() async throws {
        let api = APIClient()
        api.authToken = "owner-one"
        let owner = StoryUploadJobOwnership(api: api, observeNetwork: false)
        let started = expectation(description: "owned request")
        var calls = 0
        let task = Task {
            try await owner.transfer { _ in
                calls += 1
                started.fulfill()
                try await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        owner.own(task)
        await fulfillment(of: [started], timeout: 2)
        owner.promote()
        api.authToken = "owner-two"
        do { _ = try await task.value; XCTFail("Another account cannot continue an upload") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(owner.isCancelled)
        XCTAssertEqual(calls, 1)
        owner.finish()
    }

    @MainActor
    func testQueuedPromotionChangesPriorityAndSpeculationCannotStarve() async throws {
        let pool = StoryUploadPermitPool(limit: 1)
        try await pool.acquire()
        let promoted = StoryUploadJobOwnership(observeNetwork: false)
        var events: [String] = []
        var tasks: [Task<Void, Error>] = []
        func enqueue(_ name: String, priority: StoryUploadWorkPriority, owner: StoryUploadJobOwnership? = nil) async {
            let waiting = expectation(description: name)
            tasks.append(Task {
                waiting.fulfill()
                try await pool.acquire(priority: priority, owner: owner)
                events.append(name)
                pool.release()
            })
            await fulfillment(of: [waiting], timeout: 2)
        }
        await enqueue("speculative", priority: .speculative)
        await enqueue("promoted", priority: .speculative, owner: promoted)
        for index in 1...4 { await enqueue("submitted-\(index)", priority: .submitted) }
        promoted.promote()
        pool.release()
        for task in tasks { try await task.value }
        XCTAssertEqual(events, ["promoted", "submitted-1", "submitted-2", "speculative", "submitted-3", "submitted-4"])
    }

    func testLegacyDraftTransportIdentityOnlyAliasesExactValidatedUUID() {
        let id = UUID().uuidString.lowercased()
        let url = URL(string: "https://upload.invalid/private?token=one")!
        let identity = StoryTransferIdentity(attemptID: "draft-\(id)", uploadURL: url, bodyURL: URL(fileURLWithPath: "/tmp/body"))
        XCTAssertTrue(identity.matches(attemptID: "pending-story-\(id)", uploadURL: url))
        XCTAssertFalse(identity.matches(attemptID: "pending-story-\(UUID())", uploadURL: url))
        XCTAssertFalse(identity.matches(attemptID: "pending-story-\(id)", uploadURL: URL(string: "https://upload.invalid/private?token=two")!))
        XCTAssertFalse(StoryTransferIdentity(attemptID: "draft-invalid", uploadURL: url, bodyURL: URL(fileURLWithPath: "/tmp/body"))
            .matchesAttempt("pending-story-invalid"))
    }
}
