import UIKit
import XCTest
@testable import UBEYE

final class StoryDraftImageHandoffTests: XCTestCase {
    @MainActor
    func testSubmissionOwnsImageOnlyAfterDurableManifestAndFinishedReceiptSurvivesRelaunch() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let transfer = fixture.transfer(task: Task { fixture.receipt })
        _ = try await transfer.task.value
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draftTransfer: transfer, draft: draft, textOverlays: [])
        XCTAssertTrue(transfer.ownership.isSubmitted)
        let manifest = try JSONDecoder().decode(PendingStoryUploadManifest.self,
            from: Data(contentsOf: fixture.queue.appendingPathComponent("uploads.json")))
        XCTAssertEqual(manifest.uploads.first?.id, pending.id)
        XCTAssertEqual(manifest.uploads.first?.imageUploadAccountScope, fixture.api.accountScope)
        XCTAssertEqual(try Data(contentsOf: pending.mediaFileURL), fixture.image.data)

        let adopted = try await fixture.store.adoptDraftImageTransferIfNeeded(id: pending.id, api: fixture.api)
        XCTAssertEqual(adopted.preuploadedImageSource, fixture.receipt.source)
        let restored = PendingStoryUploadStore(storageRoot: fixture.queue)
        await restored.awaitRestoration()
        let persisted = try XCTUnwrap(restored.upload(id: pending.id))
        XCTAssertEqual(persisted.preparedImageUpload, fixture.receipt.upload)
        XCTAssertEqual(persisted.preuploadedImageSource, fixture.receipt.source)
        XCTAssertEqual(persisted.imageUploadAccountScope, fixture.api.accountScope)
        XCTAssertEqual(try Data(contentsOf: persisted.mediaFileURL), fixture.image.data)
        _ = await restored.flushPersistence()
    }

    @MainActor
    func testFailedManifestWriteLeavesPrivateDraftOwnershipWithComposer() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.queue.appendingPathComponent("uploads.json"),
            withIntermediateDirectories: true)
        let transfer = fixture.transfer(task: Task { fixture.receipt })
        do {
            _ = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
                draftTransfer: transfer, draft: draft, textOverlays: [])
            XCTFail("An unwritten manifest cannot take ownership")
        } catch { XCTAssertFalse(transfer.ownership.isSubmitted) }
        XCTAssertTrue(fixture.store.uploads.isEmpty)
        XCTAssertFalse(transfer.task.isCancelled)
        XCTAssertEqual(try Data(contentsOf: fixture.source), fixture.image.data)
        _ = await fixture.store.flushPersistence()
    }

    @MainActor
    func testInFlightTransferIsAdoptedWithoutPreparingOrSendingTheImageAgain() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let started = expectation(description: "draft transfer started")
        let gate = DraftImageReceiptGate()
        let transfer = fixture.transfer(task: Task {
            started.fulfill()
            return try await gate.wait()
        })
        await fulfillment(of: [started], timeout: 1)
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draftTransfer: transfer, draft: draft, textOverlays: [])
        var calls: [String] = []
        DraftImageHandoffURLProtocol.handler = { request in
            calls.append(request.url!.lastPathComponent)
            XCTAssertEqual(request.url!.lastPathComponent, "image-complete")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!, Data("""
                {"ok":true,"storyId":"image-fixture","asset":{"assetKind":"image","mediaUrl":"https://media.invalid/image.jpg"},"processingStatus":"processing","moderationStatus":"pending"}
                """.utf8))
        }
        defer { DraftImageHandoffURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DraftImageHandoffURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = APIClient(session: session)
        api.baseURLString = fixture.api.baseURLString
        api.authToken = fixture.api.authToken
        let posting = Task { try await fixture.store.performUpload(id: pending.id, api: api) }
        await Task.yield()
        XCTAssertNil(fixture.store.upload(id: pending.id)?.preuploadedImageSource)
        await gate.finish(fixture.receipt)
        let result = try await posting.value
        XCTAssertEqual(result.storyId, "image-fixture")
        XCTAssertEqual(calls, ["image-complete"])
        XCTAssertNil(fixture.store.upload(id: pending.id))
        _ = await fixture.store.flushPersistence()
    }

    @MainActor
    func testInterruptedPrivateTransferFallsBackToDurableSubmittedBytes() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let transfer = fixture.transfer(task: Task { throw URLError(.networkConnectionLost) })
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draftTransfer: transfer, draft: draft, textOverlays: [])
        let recovered = try await fixture.store.adoptDraftImageTransferIfNeeded(id: pending.id, api: fixture.api)
        XCTAssertNil(recovered.preuploadedImageSource)
        XCTAssertNil(recovered.preparedImageUpload)
        XCTAssertEqual(try Data(contentsOf: recovered.mediaFileURL), fixture.image.data)
        let restored = PendingStoryUploadStore(storageRoot: fixture.queue)
        await restored.awaitRestoration()
        XCTAssertEqual(restored.upload(id: pending.id)?.mediaFileURL, recovered.mediaFileURL)
        _ = await restored.flushPersistence()
    }

    @MainActor
    func testCancelingSubmissionCancelsThePrivateWaiterAndRetainsSubmittedBytes() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let started = expectation(description: "private transfer started")
        let task = Task<StoryDraftImageUpload, Error> {
            started.fulfill()
            try await Task.sleep(for: .seconds(30))
            return fixture.receipt
        }
        await fulfillment(of: [started], timeout: 1)
        let transfer = fixture.transfer(task: task)
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draftTransfer: transfer, draft: draft, textOverlays: [])
        let waiting = Task { try await fixture.store.adoptDraftImageTransferIfNeeded(id: pending.id, api: fixture.api) }
        await Task.yield()
        waiting.cancel()
        let canceledAt = Date()
        do { _ = try await waiting.value; XCTFail("Canceled submission cannot adopt the receipt") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(canceledAt), 1)
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(try Data(contentsOf: pending.mediaFileURL), fixture.image.data)
        XCTAssertNil(fixture.store.upload(id: pending.id)?.preuploadedImageSource)
        _ = await fixture.store.flushPersistence()
    }

    @MainActor
    func testMismatchedDraftChecksumIsRejectedBeforeTakingOwnership() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let valid = fixture.transfer(task: Task { fixture.receipt })
        let transfer = StoryDraftImageTransfer(clientUploadId: valid.clientUploadId, account: valid.account,
            accountScope: valid.accountScope, origin: valid.origin, sourceChecksum: "wrong",
            byteSize: valid.byteSize, fileURL: valid.fileURL, ownership: valid.ownership, task: valid.task)
        do {
            _ = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
                draftTransfer: transfer, draft: draft, textOverlays: [])
            XCTFail("A draft receipt must belong to these exact image bytes")
        } catch { XCTAssertFalse(transfer.ownership.isSubmitted) }
        XCTAssertTrue(fixture.store.uploads.isEmpty)
    }

    @MainActor
    func testChangedSubmittedBytesCannotAdoptAnOldImageReceipt() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let transfer = fixture.transfer(task: Task { fixture.receipt })
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draftTransfer: transfer, draft: draft, textOverlays: [])
        try Data(repeating: 0x41, count: fixture.image.data.count).write(to: pending.mediaFileURL, options: .atomic)
        do {
            _ = try await fixture.store.adoptDraftImageTransferIfNeeded(id: pending.id, api: fixture.api)
            XCTFail("An old receipt cannot authenticate altered submitted bytes")
        } catch { XCTAssertNotNil(fixture.store.upload(id: pending.id)) }
        XCTAssertNil(fixture.store.upload(id: pending.id)?.preuploadedImageSource)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.mediaFileURL.path))
        _ = await fixture.store.flushPersistence()
    }

    @MainActor
    func testAccountAndOriginFencesSurviveRelaunchBeforeAnyImageRequest() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let transfer = fixture.transfer(task: Task { fixture.receipt })
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draftTransfer: transfer, draft: draft, textOverlays: [])
        _ = try await fixture.store.adoptDraftImageTransferIfNeeded(id: pending.id, api: fixture.api)
        let restored = PendingStoryUploadStore(storageRoot: fixture.queue)
        await restored.awaitRestoration()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DraftImageHandoffURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); DraftImageHandoffURLProtocol.handler = nil }
        DraftImageHandoffURLProtocol.handler = { _ in XCTFail("A different owner/origin must not transfer or complete this image"); throw APIClientError.invalidResponse }
        let api = APIClient(session: session)
        api.baseURLString = fixture.api.baseURLString
        api.authToken = "different-account"
        do { _ = try await restored.performUpload(id: pending.id, api: api); XCTFail("Account changed") }
        catch { XCTAssertNotNil(error as? APIClientError) }
        api.authToken = fixture.api.authToken
        api.baseURLString = "https://other.invalid"
        do { _ = try await restored.performUpload(id: pending.id, api: api); XCTFail("Origin changed") }
        catch { XCTAssertNotNil(error as? APIClientError) }
        api.baseURLString = fixture.api.baseURLString
        XCTAssertEqual(try Data(contentsOf: pending.mediaFileURL), fixture.image.data)
        _ = await restored.flushPersistence()
    }

    @MainActor
    func testOldImageManifestWithoutReceiptOrScopeFieldsStillDecodes() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let pending = try await fixture.store.createImageUpload(upload: fixture.image, contentMode: .fit,
            draft: draft, textOverlays: [])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String: Any])
        for key in ["preparedImageUpload", "preuploadedImageSource", "imageUploadAccountScope", "preparedSourceChecksum", "preparedSourceFingerprint"] { json[key] = nil }
        let legacy = try JSONSerialization.data(withJSONObject: [json])
        try legacy.write(to: fixture.queue.appendingPathComponent("uploads.json"), options: .atomic)
        let restored = PendingStoryUploadStore(storageRoot: fixture.queue)
        await restored.awaitRestoration()
        let recovered = try XCTUnwrap(restored.upload(id: pending.id))
        XCTAssertNil(recovered.preuploadedImageSource)
        XCTAssertNil(recovered.preparedImageUpload)
        XCTAssertNil(recovered.imageUploadAccountScope)
        XCTAssertEqual(try Data(contentsOf: recovered.mediaFileURL), fixture.image.data)
        _ = await restored.flushPersistence()
    }

    @MainActor
    private func makeFixture() throws -> DraftImageFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("image-handoff-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = try XCTUnwrap(StoryImageUpload(data: UIGraphicsImageRenderer(size: CGSize(width: 24, height: 32)).jpegData(withCompressionQuality: 1) { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
        }))
        let source = root.appendingPathComponent("draft.jpg")
        try image.data.write(to: source)
        let api = APIClient()
        api.authToken = "draft-account"
        let id = UUID().uuidString.lowercased()
        let part = ImageUploadPart(pathname: "stories/private/\(id)/source.jpg", uploadUrl: URL(string: "https://upload.invalid/source.jpg")!,
            clientToken: "fixture", contentType: image.mimeType, maxSizeBytes: Int64(image.data.count), access: "private", provider: "cloudflare-r2")
        let receipt = StoryDraftImageUpload(clientUploadId: id,
            upload: ImageUploadResponse(ok: true, storageProvider: "cloudflare-r2", basePathname: "stories/private/\(id)",
                uploadSessionId: "private-lease", source: part, display: nil, thumbnail: nil),
            source: PreparedImageDerivativeUpload(pathname: part.pathname, contentType: part.contentType,
                byteSize: Int64(image.data.count), checksum: image.sourceChecksum, width: 1080, height: 1920))
        let queue = root.appendingPathComponent("queue")
        let store = PendingStoryUploadStore(storageRoot: queue)
        store.activateSession(api: api)
        return DraftImageFixture(root: root, queue: queue, source: source, image: image, api: api,
            receipt: receipt, store: store)
    }

    private var draft: PendingStoryUploadDraft {
        .init(caption: "Submitted caption", brandTags: "", textOverlay: "", textOverlayPositionX: 50,
            textOverlayPositionY: 50, linkLabel: "", linkUrl: "", linkOverlayPositionX: 50,
            linkOverlayPositionY: 50, quoteReplyId: "", quoteReplyPositionX: 50, quoteReplyPositionY: 50)
    }
}

@MainActor
private struct DraftImageFixture {
    let root: URL
    let queue: URL
    let source: URL
    let image: StoryImageUpload
    let api: APIClient
    let receipt: StoryDraftImageUpload
    let store: PendingStoryUploadStore
    func transfer(task: Task<StoryDraftImageUpload, Error>) -> StoryDraftImageTransfer {
        StoryDraftImageTransfer(clientUploadId: receipt.clientUploadId, account: api.authToken!,
            accountScope: api.accountScope, origin: api.baseURLString, sourceChecksum: image.sourceChecksum,
            byteSize: Int64(image.data.count), fileURL: source, ownership: StoryDraftImageOwnership(), task: task)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor DraftImageReceiptGate {
    private var receipt: StoryDraftImageUpload?
    private var continuation: CheckedContinuation<StoryDraftImageUpload, Error>?
    func wait() async throws -> StoryDraftImageUpload {
        if let receipt { return receipt }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish(_ receipt: StoryDraftImageUpload) {
        self.receipt = receipt
        continuation?.resume(returning: receipt)
        continuation = nil
    }
}

private final class DraftImageHandoffURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (response, data) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
