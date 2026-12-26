import XCTest
@testable import UBEYE

final class StoryUploadRestorationTests: XCTestCase {
    @MainActor
    func testBlockedRestoreLeavesMainActorResponsiveAndManifestIntactAcrossAccountChanges() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try Data(contentsOf: fixture.manifest)
        let gate = RestorationGate()
        defer { gate.release() }
        let store = PendingStoryUploadStore(storageRoot: fixture.queue, manifestLoader: { gate.load($0) })
        store.activateSession(api: fixture.api)
        store.beginBatch("owner-waiting-batch", totalCount: 1)
        await fulfillment(of: [gate.started], timeout: 2)
        XCTAssertTrue(store.isRestoring)
        XCTAssertTrue(store.visibleUploads.isEmpty)
        let heartbeat = expectation(description: "main actor continues while the disk worker is blocked")
        Task { @MainActor in heartbeat.fulfill() }
        await fulfillment(of: [heartbeat], timeout: 1)
        fixture.api.accountIdentifier = "other@example.invalid"
        fixture.api.authToken = "replacement-token"
        let flush = Task { await store.flushPersistence() }
        await Task.yield()
        XCTAssertEqual(try Data(contentsOf: fixture.manifest), original)
        gate.release()
        let persisted = await flush.value
        XCTAssertTrue(persisted)
        XCTAssertFalse(store.isRestoring)
        XCTAssertTrue(store.visibleUploads.isEmpty)
        XCTAssertEqual(store.upload(id: fixture.pending.id)?.state, .paused)
        XCTAssertEqual(store.uploads.map(\.id), [fixture.pending.id])
        fixture.api.accountIdentifier = "owner@example.invalid"
        fixture.api.authToken = "refreshed-token"
        XCTAssertEqual(store.visibleUploads.map(\.id), [fixture.pending.id])
        XCTAssertEqual(store.latestBatchSummary?.id, "owner-waiting-batch")
        store.finishBatchPreparation("owner-waiting-batch")
        _ = await store.flushPersistence()
    }

    @MainActor
    func testConcurrentStagingAndQueuedMutationsCannotOverwriteRestoredUploads() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let seed = PendingStoryUploadStore(storageRoot: fixture.queue)
        let retained = try await seed.createSubmittedVideoUpload(sourceURL: fixture.source, source: .library,
            draft: draft, textOverlays: [], api: fixture.api)
        _ = await seed.flushPersistence()
        let original = try Data(contentsOf: fixture.manifest)
        let gate = RestorationGate()
        defer { gate.release() }
        let store = PendingStoryUploadStore(storageRoot: fixture.queue, manifestLoader: { gate.load($0) })
        store.activateSession(api: fixture.api)
        store.beginBatch("new-batch", totalCount: 1)
        store.remove(id: fixture.pending.id)
        store.finishBatchPreparation("new-batch")
        let stagingStarted = expectation(description: "staging waits for restore")
        var stagingFinished = false
        let staging = Task {
            stagingStarted.fulfill()
            let pending = try await store.createSubmittedVideoUpload(sourceURL: fixture.source, source: .library,
                draft: draft, textOverlays: [], batchId: "new-batch", batchPosition: 1, batchCount: 1, api: fixture.api)
            stagingFinished = true
            return pending
        }
        await fulfillment(of: [gate.started, stagingStarted], timeout: 2)
        XCTAssertFalse(stagingFinished)
        XCTAssertEqual(try Data(contentsOf: fixture.manifest), original)
        gate.release()
        let added = try await staging.value
        _ = await store.flushPersistence()
        XCTAssertEqual(Set(store.uploads.map(\.id)), [retained.id, added.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.pending.mediaFileURL.path))
        XCTAssertEqual(try Data(contentsOf: retained.mediaFileURL), Data("durable upload source".utf8))
        let manifest = try JSONDecoder().decode(PendingStoryUploadManifest.self, from: Data(contentsOf: fixture.manifest))
        XCTAssertEqual(Set(manifest.uploads.map(\.id)), [retained.id, added.id])
        XCTAssertTrue(try XCTUnwrap(manifest.batches["new-batch"]).preparationFinished)
        XCTAssertEqual(manifest.batches["new-batch"]?.completedCount, 0)
    }

    @MainActor
    func testCanceledStagingWaiterDoesNotCancelSharedRestoreOrAnotherStagingOperation() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let gate = RestorationGate()
        defer { gate.release() }
        let store = PendingStoryUploadStore(storageRoot: fixture.queue, manifestLoader: { gate.load($0) })
        let started = expectation(description: "both stage requests waiting")
        started.expectedFulfillmentCount = 2
        let canceled = Task {
            started.fulfill()
            return try await store.createSubmittedVideoUpload(sourceURL: fixture.source, source: .library,
                draft: draft, textOverlays: [], api: fixture.api)
        }
        let surviving = Task {
            started.fulfill()
            return try await store.createSubmittedVideoUpload(sourceURL: fixture.source, source: .library,
                draft: draft, textOverlays: [], api: fixture.api)
        }
        await fulfillment(of: [gate.started, started], timeout: 2)
        canceled.cancel()
        gate.release()
        do { _ = try await canceled.value; XCTFail("Canceled staging must not write a new upload") }
        catch { XCTAssertTrue(error is CancellationError) }
        let added = try await surviving.value
        _ = await store.flushPersistence()
        XCTAssertEqual(Set(store.uploads.map(\.id)), [fixture.pending.id, added.id])
    }

    @MainActor
    func testAccountRoundTripDuringRestoreFencesStagingAndBackgroundRecovery() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let gate = RestorationGate()
        defer { gate.release() }
        var preparations = 0
        let store = PendingStoryUploadStore(storageRoot: fixture.queue, manifestLoader: { gate.load($0) },
            videoPreparer: { _, _, _ in preparations += 1; throw APIClientError.invalidResponse })
        let started = expectation(description: "staging and recovery waiting")
        started.expectedFulfillmentCount = 2
        let staging = Task {
            started.fulfill()
            return try await store.createSubmittedVideoUpload(sourceURL: fixture.source, source: .library,
                draft: draft, textOverlays: [], api: fixture.api)
        }
        let recovery = Task { started.fulfill(); return await store.resumeInterruptedUploads(api: fixture.api) }
        await fulfillment(of: [gate.started, started], timeout: 2)
        fixture.api.accountIdentifier = "other@example.invalid"
        fixture.api.authToken = "other-token"
        fixture.api.accountIdentifier = "owner@example.invalid"
        fixture.api.authToken = "owner-token"
        gate.release()
        do { _ = try await staging.value; XCTFail("An operation cannot outlive its credential generation") }
        catch { XCTAssertTrue(error is CancellationError) }
        let recovered = await recovery.value
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(store.uploads.map(\.id), [fixture.pending.id])
        _ = await store.flushPersistence()
    }

    @MainActor
    func testBackgroundReceiptConsumptionWaitsAndRetainsOldOwnersReceipt() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let response = try JSONDecoder().decode(StoryUploadResponse.self, from: Data("""
        {"ok":true,"storyId":"accepted","asset":{"assetKind":"video","mediaUrl":"https://media.invalid/accepted.mp4"},"processingStatus":"processing","moderationStatus":"pending"}
        """.utf8))
        let receiptsURL = fixture.queue.appendingPathComponent("recovered-completions.json")
        let bytes = try JSONEncoder().encode([RecoveredStoryUploadReceipt(response: response,
            completedAt: Date(), ownerScope: fixture.api.accountScope)])
        try bytes.write(to: receiptsURL, options: .atomic)
        let gate = RestorationGate()
        defer { gate.release() }
        let store = PendingStoryUploadStore(storageRoot: fixture.queue, manifestLoader: { gate.load($0) })
        let started = expectation(description: "receipt consumption waits")
        let consumption = Task { started.fulfill(); return await store.takeRecoveredCompletions(api: fixture.api) }
        await fulfillment(of: [gate.started, started], timeout: 2)
        XCTAssertEqual(try Data(contentsOf: receiptsURL), bytes)
        fixture.api.accountIdentifier = "other@example.invalid"
        fixture.api.authToken = "other-token"
        gate.release()
        let staleResponses = await consumption.value
        XCTAssertTrue(staleResponses.isEmpty)
        XCTAssertEqual(try Data(contentsOf: receiptsURL), bytes)
        fixture.api.accountIdentifier = "owner@example.invalid"
        fixture.api.authToken = "owner-token"
        let ownedResponses = await store.takeRecoveredCompletions(api: fixture.api)
        XCTAssertEqual(ownedResponses.map(\.storyId), ["accepted"])
        _ = await store.flushPersistence()
    }

    @MainActor
    func testBackgroundSettlingWaitsForRestoreWithoutWaitingForIdleRecoveringRows() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let gate = RestorationGate()
        defer { gate.release() }
        let store = PendingStoryUploadStore(storageRoot: fixture.queue, manifestLoader: { gate.load($0) })
        store.activateSession(api: fixture.api)
        let started = expectation(description: "background settling enters readiness barrier")
        let settled = expectation(description: "idle restored rows do not impose a 25 second wait")
        var didSettle = false
        let waiter = Task {
            started.fulfill()
            await store.waitForActiveUploadsToSettle()
            didSettle = true
            settled.fulfill()
        }
        await fulfillment(of: [gate.started, started], timeout: 2)
        XCTAssertFalse(didSettle)
        gate.release()
        await fulfillment(of: [settled], timeout: 1)
        waiter.cancel()
        await waiter.value
        XCTAssertEqual(store.upload(id: fixture.pending.id)?.state, .recovering)
        _ = await store.flushPersistence()
    }

    @MainActor
    func testCorruptManifestIsPreservedWhenAuthenticationAndStagingArrive() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let corrupt = Data("incomplete persisted manifest".utf8)
        try corrupt.write(to: fixture.manifest, options: .atomic)
        let store = PendingStoryUploadStore(storageRoot: fixture.queue)
        store.activateSession(api: fixture.api)
        store.beginBatch("blocked", totalCount: 1)
        let restored = await store.awaitRestoration()
        XCTAssertFalse(restored)
        do {
            _ = try await store.createSubmittedVideoUpload(sourceURL: fixture.source, source: .library,
                draft: draft, textOverlays: [], api: fixture.api)
            XCTFail("Unreadable persisted work must not be discarded for a new upload")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileReadCorruptFile.rawValue) }
        let flushed = await store.flushPersistence()
        XCTAssertFalse(flushed)
        XCTAssertEqual(try Data(contentsOf: fixture.manifest), corrupt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.pending.mediaFileURL.path))
    }

    @MainActor
    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("upload-restore-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.mp4")
        try Data("durable upload source".utf8).write(to: source)
        let api = APIClient()
        api.baseURLString = "https://restore-test.invalid"
        api.accountIdentifier = "owner@example.invalid"
        api.authToken = "owner-token"
        let queue = root.appendingPathComponent("queue")
        let store = PendingStoryUploadStore(storageRoot: queue)
        let pending = try await store.createSubmittedVideoUpload(sourceURL: source, source: .library,
            draft: draft, textOverlays: [], api: api)
        _ = await store.flushPersistence()
        return Fixture(root: root, queue: queue, source: source, api: api, pending: pending)
    }

    private struct Fixture {
        let root: URL
        let queue: URL
        let source: URL
        let api: APIClient
        let pending: PendingStoryUpload
        var manifest: URL { queue.appendingPathComponent("uploads.json") }
    }

    private var draft: PendingStoryUploadDraft {
        PendingStoryUploadDraft(caption: "restored caption", brandTags: "", textOverlay: "", textOverlayPositionX: 50,
            textOverlayPositionY: 74, linkLabel: "", linkUrl: "", linkOverlayPositionX: 50, linkOverlayPositionY: 74,
            quoteReplyId: "", quoteReplyPositionX: 50, quoteReplyPositionY: 74)
    }
}

/// Blocks only the injected disk worker; the test main actor must remain free to
/// deliver account switches, staging calls and background-session callbacks.
private final class RestorationGate: @unchecked Sendable {
    let started = XCTestExpectation(description: "background manifest loader started")
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var released = false

    func load(_ url: URL) -> PendingStoryUploadManifest? {
        XCTAssertFalse(Thread.isMainThread, "Manifest IO and decoding must stay off the main thread")
        started.fulfill()
        let result = semaphore.wait(timeout: .now() + 5)
        XCTAssertEqual(result, .success, "The main actor must be free to release restoration")
        return StoryUploadManifestLoader.load(url)
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return }
        released = true
        semaphore.signal()
    }
}
