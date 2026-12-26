import UIKit
import XCTest
@testable import UBEYE

final class StoryUploadAccountScopeTests: XCTestCase {
    @MainActor
    func testVideoOwnerAndOriginSurviveRelaunchAndFenceRequestsAndPreviews() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.mp4")
        try Data("owned original bytes".utf8).write(to: source)
        var preparations = 0
        let api = makeAPI()
        let queue = root.appendingPathComponent("queue")
        let store = PendingStoryUploadStore(storageRoot: queue)
        store.beginBatch("owner-batch", totalCount: 1, api: api)
        let pending = try await store.createSubmittedVideoUpload(sourceURL: source, source: .library,
            draft: draft, textOverlays: [], batchId: "owner-batch", batchPosition: 1, batchCount: 1, api: api)
        let owner = try XCTUnwrap(api.accountScope)
        XCTAssertEqual(pending.ownerScope, owner)
        _ = await store.flushPersistence()
        let restored = PendingStoryUploadStore(storageRoot: queue, videoPreparer: { _, _, _ in
            preparations += 1
            throw APIClientError.invalidResponse
        })
        restored.activateSession(api: api)
        await restored.awaitRestoration()
        XCTAssertEqual(restored.visibleUploads.map(\.id), [pending.id])
        XCTAssertNotNil(restored.latestBatchSummary)

        // Signing out removes every preview and the batch summary immediately.
        api.authToken = nil
        XCTAssertTrue(restored.visibleUploads.isEmpty)
        XCTAssertNil(restored.latestBatchSummary)
        let signedOutResponses = await restored.resumeInterruptedUploads(api: api)
        XCTAssertTrue(signedOutResponses.isEmpty)
        api.accountIdentifier = "different@example.invalid"
        api.authToken = "other-token"
        do { _ = try await restored.performUpload(id: pending.id, api: api); XCTFail("A new account cannot prepare an old upload") }
        catch {
            guard case APIClientError.missingAuth = error else { return XCTFail("Expected missingAuth, got \(error)") }
        }
        XCTAssertEqual(preparations, 0)
        XCTAssertTrue(restored.visibleUploads.isEmpty)

        api.accountIdentifier = "owner@example.invalid"
        api.authToken = "refreshed-owner-token"
        XCTAssertEqual(api.accountScope, owner, "Token refresh retains stable account ownership")
        XCTAssertEqual(restored.visibleUploads.map(\.id), [pending.id])
        api.baseURLString = "https://other-api.invalid"
        XCTAssertTrue(restored.visibleUploads.isEmpty)
        do { _ = try await restored.retry(id: pending.id, api: api); XCTFail("A different server cannot receive an old upload") }
        catch {
            guard case APIClientError.missingAuth = error else { return XCTFail("Expected missingAuth, got \(error)") }
        }
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(try Data(contentsOf: pending.mediaFileURL), Data("owned original bytes".utf8))
        _ = await restored.flushPersistence()
        let manifest = try String(contentsOf: queue.appendingPathComponent("uploads.json"), encoding: .utf8)
        XCTAssertFalse(manifest.contains("owner-token"))
        XCTAssertFalse(manifest.contains("owner@example.invalid"))
    }

    @MainActor
    func testLegacyUnownedUploadsAreRetainedAndQuarantinedWithoutPreparation() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("legacy.mp4")
        try Data("legacy bytes".utf8).write(to: source)
        let queue = root.appendingPathComponent("queue")
        let localStore = PendingStoryUploadStore(storageRoot: queue)
        let pending = try await localStore.createSubmittedVideoUpload(sourceURL: source, source: .library,
            draft: draft, textOverlays: [])
        _ = await localStore.flushPersistence()
        // The original format lacked an owner marker. Never guess from today's login.
        try JSONEncoder().encode([pending]).write(to: queue.appendingPathComponent("uploads.json"), options: .atomic)
        var preparations = 0
        let restored = PendingStoryUploadStore(storageRoot: queue, videoPreparer: { _, _, _ in
            preparations += 1
            throw APIClientError.invalidResponse
        })
        let api = makeAPI()
        restored.activateSession(api: api)
        await restored.awaitRestoration()
        XCTAssertTrue(restored.visibleUploads.isEmpty)
        XCTAssertNil(restored.latestBatchSummary)
        XCTAssertNil(restored.upload(id: pending.id)?.ownerScope)
        let recovered = await restored.resumeInterruptedUploads(api: api)
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(try Data(contentsOf: pending.mediaFileURL), Data("legacy bytes".utf8))
        do { _ = try await restored.performUpload(id: pending.id, api: api); XCTFail("A legacy upload cannot be silently adopted") }
        catch {
            guard case APIClientError.missingAuth = error else { return XCTFail("Expected missingAuth, got \(error)") }
        }
        _ = await restored.flushPersistence()
    }

    @MainActor
    func testSwitchingAwayAndBackWhilePreparationIgnoresCancellationCannotPrepareLeaseOrPublish() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("raw.mp4")
        let replacement = root.appendingPathComponent("prepared.mp4")
        try Data("raw original".utf8).write(to: source)
        try Data("normalized output".utf8).write(to: replacement)
        let started = expectation(description: "preparation running")
        var release: CheckedContinuation<PreparedStoryVideo, Never>?
        let store = PendingStoryUploadStore(storageRoot: root.appendingPathComponent("queue"), videoPreparer: { _, _, _ in
            await withCheckedContinuation { release = $0; started.fulfill() }
        })
        let api = makeAPI()
        let pending = try await store.createSubmittedVideoUpload(sourceURL: source, source: .library,
            draft: draft, textOverlays: [], api: api)
        var publications = 0
        let observer = NotificationCenter.default.addObserver(forName: .storyUploadDidRegister, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { publications += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let worker = Task { try await store.performUpload(id: pending.id, api: api) }
        await fulfillment(of: [started], timeout: 2)
        let owner = api.accountScope
        api.accountIdentifier = "different@example.invalid"
        api.authToken = "other-token"
        XCTAssertTrue(store.visibleUploads.isEmpty)
        api.accountIdentifier = "owner@example.invalid"
        api.authToken = "owner-token"
        XCTAssertEqual(api.accountScope, owner)
        let inspection = StoryVideoInspection(source: .library, originalURL: source, byteSize: 17,
            durationMs: 1000, naturalSize: nil, preferredTransform: nil, codecTypes: [], hasFastStart: true)
        release?.resume(returning: PreparedStoryVideo(url: replacement, durationMs: 1000, byteSize: 17,
            strategy: .streamPassthrough, inspection: inspection))
        do { _ = try await worker.value; XCTFail("A stale worker cannot continue even when the original owner returns") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(publications, 0)
        let retained = try XCTUnwrap(store.upload(id: pending.id))
        XCTAssertEqual(retained.state, .paused)
        XCTAssertNil(retained.preparedVideoUpload)
        XCTAssertTrue(retained.requiresVideoPreparation == true)
        XCTAssertEqual(retained.mediaFileURL, pending.mediaFileURL)
        XCTAssertEqual(try Data(contentsOf: retained.mediaFileURL), Data("raw original".utf8))
        store.remove(id: pending.id) // Retire its immediate recovery timer before fixture teardown.
        _ = await store.flushPersistence()
    }

    @MainActor
    func testComposerDoesNotReturnAcceptedStoryAfterSessionChangesDuringRegistration() async throws {
        try await checkComposerRegistration(changeAccount: true)
    }

    @MainActor
    func testAcceptedUploadDoesNotClearNewSelectionOrCaption() async throws {
        try await checkComposerRegistration(changeAccount: false)
    }

    @MainActor
    private func checkComposerRegistration(changeAccount: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UploadScopeURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); UploadScopeURLProtocol.handler = nil }
        let api = APIClient(session: session, tusChunkUploader: { request, _ in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
        })
        api.baseURLString = "https://scope-test.invalid"
        api.accountIdentifier = "owner@example.invalid"
        api.authToken = "owner-token"
        let image = try XCTUnwrap(StoryImageUpload(data: UIGraphicsImageRenderer(size: CGSize(width: 24, height: 32))
            .jpegData(withCompressionQuality: 1) { context in
                UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
            }))
        let source = ImageUploadPart(pathname: "stories/scope-test/source.jpg",
            uploadUrl: URL(string: "https://upload.invalid/source.jpg")!, clientToken: "fixture",
            contentType: image.mimeType, maxSizeBytes: Int64(image.data.count), access: "private", provider: "cloudflare-r2")
        let prepared = ImageUploadResponse(ok: true, storageProvider: "cloudflare-r2", basePathname: "stories/scope-test",
            uploadSessionId: "scope-test-session", source: source, display: nil, thumbnail: nil)
        let preparedData = try JSONEncoder().encode(prepared)
        let accepted = try response("scope-return-story")
        let acceptedData = try JSONEncoder().encode(accepted)
        UploadScopeURLProtocol.handler = { request in
            let data = request.url!.path.hasSuffix("image-upload") ? preparedData
                : request.url!.path.hasSuffix("image-complete") ? acceptedData : Data("{\"ok\":true}".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!, data)
        }
        let observer = NotificationCenter.default.addObserver(forName: .storyUploadDidRegister, object: nil, queue: nil) { notification in
            MainActor.assumeIsolated {
                guard changeAccount, (notification.object as? StoryUploadResponse)?.storyId == accepted.storyId else { return }
                api.accountIdentifier = "different@example.invalid"
                api.authToken = "other-token"
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let store = PendingStoryUploadStore(storageRoot: root.appendingPathComponent("queue"))
        let composer = StoryComposerStore()
        composer.selectedMedia = .image(image)
        let result = await composer.upload(api: api, pendingUploads: store) { _ in
            XCTAssertFalse(composer.isUploading)
            XCTAssertNil(composer.selectedMedia)
            if !changeAccount {
                composer.selectedMedia = .image(image)
                composer.caption = "Second story"
            }
        }
        if changeAccount {
            XCTAssertEqual(api.accountIdentifier, "different@example.invalid", "The test must switch after the accepted response is registered")
            XCTAssertNil(result, "The old composer's callback cannot register an accepted story under replacement credentials")
        } else {
            XCTAssertEqual(result?.storyId, accepted.storyId)
            XCTAssertNotNil(composer.selectedMedia)
            XCTAssertEqual(composer.caption, "Second story")
            XCTAssertNil(composer.uploadStatus)
        }
        XCTAssertTrue(store.visibleUploads.isEmpty)
        _ = await store.flushPersistence()
    }

    func testScopedReceiptConsumptionRetainsOtherAccountsAndUnownedLegacyReceipts() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("receipts.json")
        let receipts = StoryUploadReceiptStore()
        let old = try response("legacy-story")
        try JSONEncoder().encode([RecoveredStoryUploadReceipt(response: old, completedAt: Date())])
            .write(to: url, options: .atomic)
        let ownerA = try response("owner-a-story")
        let ownerB = try response("owner-b-story")
        let appendedA = await receipts.append(ownerA, ownerScope: "scope-a", to: url)
        let appendedB = await receipts.append(ownerB, ownerScope: "scope-b", to: url)
        XCTAssertTrue(appendedA)
        XCTAssertTrue(appendedB)
        let takenA = await receipts.take(from: url, ownerScope: "scope-a")
        XCTAssertEqual(takenA.map(\.storyId), [ownerA.storyId])
        let retained = try JSONDecoder().decode([RecoveredStoryUploadReceipt].self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(retained.map { $0.response.storyId }), [old.storyId, ownerB.storyId])
        let takenAgain = await receipts.take(from: url, ownerScope: "scope-a")
        XCTAssertTrue(takenAgain.isEmpty)
        let takenB = await receipts.take(from: url, ownerScope: "scope-b")
        XCTAssertEqual(takenB.map(\.storyId), [ownerB.storyId])
        XCTAssertEqual(try JSONDecoder().decode([RecoveredStoryUploadReceipt].self, from: Data(contentsOf: url)).count, 1)
    }

    @MainActor
    private func makeAPI() -> APIClient {
        let api = APIClient()
        api.baseURLString = "https://scope-test.invalid"
        api.accountIdentifier = "owner@example.invalid"
        api.authToken = "owner-token"
        return api
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("upload-owner-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func response(_ id: String) throws -> StoryUploadResponse {
        try JSONDecoder().decode(StoryUploadResponse.self, from: Data("""
        {"ok":true,"storyId":"\(id)","asset":{"assetKind":"video","mediaUrl":"https://media.invalid/\(id).mp4"},"processingStatus":"processing","moderationStatus":"pending"}
        """.utf8))
    }

    private var draft: PendingStoryUploadDraft {
        .init(caption: "owned draft", brandTags: "", textOverlay: "", textOverlayPositionX: 50,
            textOverlayPositionY: 74, linkLabel: "", linkUrl: "", linkOverlayPositionX: 50,
            linkOverlayPositionY: 74, quoteReplyId: "", quoteReplyPositionX: 50, quoteReplyPositionY: 74)
    }
}

private final class UploadScopeURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw APIClientError.invalidResponse }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
