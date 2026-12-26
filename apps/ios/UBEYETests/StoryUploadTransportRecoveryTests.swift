import XCTest
@testable import UBEYE

final class StoryUploadTransportRecoveryTests: XCTestCase {
    func testProgressDeadlineAllowsSlowActiveTransferButDetectsIdleAndResponseWait() {
        var deadline = UploadProgressDeadline(now: 0)
        XCTAssertFalse(deadline.isStalled(sent: 0, received: 0, now: 44, timeout: 45))
        XCTAssertTrue(deadline.isStalled(sent: 0, received: 0, now: 45, timeout: 45))
        for second in stride(from: 50, through: 650, by: 20) {
            XCTAssertFalse(deadline.isStalled(sent: Int64(second), received: 0, now: Double(second), timeout: 45))
        }
        XCTAssertTrue(deadline.isStalled(sent: 650, received: 0, now: 695, timeout: 45))
        XCTAssertFalse(deadline.isStalled(sent: 650, received: 1, now: 696, timeout: 45))
    }

    func testNetworkWaitDoesNotConsumeStallDeadlineAndReconnectGetsGrace() {
        var deadline = UploadProgressDeadline(now: 0)
        XCTAssertFalse(deadline.isStalled(sent: 0, received: 0, now: 500, timeout: 45, waitingForNetwork: true))
        XCTAssertFalse(deadline.isStalled(sent: 0, received: 0, now: 540, timeout: 45))
        XCTAssertTrue(deadline.isStalled(sent: 0, received: 0, now: 545, timeout: 45))
        var request = URLRequest(url: URL(string: "https://upload.invalid")!)
        request.allowsCellularAccess = false
        XCTAssertFalse(BackgroundTusUploadTransport.allowsNetwork(connected: true, cellular: true, expensive: false, constrained: false, request: request))
        XCTAssertFalse(BackgroundTusUploadTransport.allowsNetwork(connected: false, cellular: false, expensive: false, constrained: false, request: request))
        XCTAssertTrue(BackgroundTusUploadTransport.allowsNetwork(connected: true, cellular: false, expensive: false, constrained: false, request: request))
        request.allowsConstrainedNetworkAccess = false
        XCTAssertFalse(BackgroundTusUploadTransport.allowsNetwork(connected: true, cellular: false, expensive: false, constrained: true, request: request))
    }

    func testUploadRecoveryClassifiesProviderFailuresAndHonorsRetryAfter() {
        for status in [400, 401, 403, 404, 410, 413, 415, 422] {
            XCTAssertFalse(MediaUploadRetryPolicy.isRetryable(APIClientError.uploadResponse("error", status, nil)))
        }
        for status in [408, 409, 412, 429, 500, 502, 503, 504] {
            XCTAssertTrue(MediaUploadRetryPolicy.isRetryable(APIClientError.uploadResponse("error", status, nil)))
        }
        XCTAssertFalse(MediaUploadRetryPolicy.isRetryable(CancellationError()))
        XCTAssertFalse(MediaUploadRetryPolicy.isRetryable(APIClientError.invalidResponse))
        let error = APIClientError.uploadResponse("busy", 429, 60)
        XCTAssertEqual(MediaUploadRetryPolicy.delay(attempt: 1, error: error, jitter: 0), 60)
        XCTAssertTrue(StoryUploadRecoveryPolicy.isTransient(error))
        XCTAssertEqual(MediaUploadRetryPolicy.retryAfter("120"), 120)
        XCTAssertNil(MediaUploadRetryPolicy.retryAfter("nan"))
        XCTAssertNil(MediaUploadRetryPolicy.retryAfter("-1"))
        XCTAssertEqual(MediaUploadRetryPolicy.retryAfter("Thu, 01 Jan 1970 00:02:00 GMT", now: Date(timeIntervalSince1970: 0)), 120)
        XCTAssertEqual(MediaUploadRetryPolicy.delay(attempt: 20, error: URLError(.timedOut), jitter: 1), 30)
    }

    @MainActor
    func testPermanentPatchFailureReturnsImmediatelyForSessionReplacement() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-upload-\(UUID()).mp4")
        try Data("bytes".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        var calls = 0
        let api = APIClient(tusChunkUploader: { request, _ in
            calls += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
        })
        let upload = VideoUploadResponse(ok: true, uid: "video", uploadSessionId: "lease",
            uploadUrl: URL(string: "https://upload.invalid/\(UUID())")!, uploadProtocol: "tus", poster: nil, freshUpload: true)
        do { _ = try await api.uploadVideoFile(fileURL: source, upload: upload); XCTFail("Expected terminal failure") }
        catch { XCTAssertEqual((error as? APIClientError)?.statusCode, 403) }
        XCTAssertEqual(calls, 1)
    }

    func testBackgroundTransferRespectsProviderMaximumAndFinalRemainder() {
        XCTAssertEqual(TusUploadChunkPolicy.backgroundLength(remaining: 43_227_279), 43_227_279)
        XCTAssertEqual(TusUploadChunkPolicy.backgroundLength(remaining: 300_000_000), 209_715_200)
        XCTAssertEqual(TusUploadChunkPolicy.backgroundLength(remaining: 19), 19)
    }

    @MainActor
    func testReported43MBVideoUsesOneBackgroundPatchWithExactOriginalBytes() async throws {
        let bytes = Data(repeating: 0x6d, count: 43_227_279)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("single-background-\(UUID()).mp4")
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let patches = expectation(description: "one PATCH")
        patches.assertForOverFulfill = true
        RecoveryUploadURLProtocol.handler = { loader in
            XCTAssertEqual(loader.request.httpMethod, "PATCH")
            XCTAssertEqual(loader.request.value(forHTTPHeaderField: "Upload-Offset"), "0")
            XCTAssertEqual(loader.body(), bytes)
            patches.fulfill()
            loader.finish(offset: bytes.count)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryUploadURLProtocol.self]
        let transport = BackgroundTusUploadTransport(configuration: configuration)
        defer { transport.invalidateAndCancel(); RecoveryUploadURLProtocol.handler = nil }
        let api = APIClient(backgroundTusTransport: transport)
        let upload = VideoUploadResponse(ok: true, uid: "video", uploadSessionId: "lease",
            uploadUrl: URL(string: "https://upload.invalid/\(UUID())")!, uploadProtocol: "tus", poster: nil, freshUpload: true)
        _ = try await api.uploadVideoFile(fileURL: source, upload: upload,
            maxChunkBytes: 5_242_880,
            chunkController: AdaptiveTusChunkController(maximum: 5_242_880, initial: 5_242_880, enabled: true))
        await fulfillment(of: [patches], timeout: 1)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor
    func testPartialSuccessResponseReconcilesBeforeResendingRemainder() async throws {
        let bytes = Data("0123456789".utf8)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("partial-success-\(UUID()).mp4")
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let state = RecoveryUploadState()
        RecoveryUploadURLProtocol.handler = { loader in
            if loader.request.httpMethod == "HEAD" { state.record("HEAD"); loader.finish(offset: 4); return }
            let offset = loader.request.value(forHTTPHeaderField: "Upload-Offset")!
            state.record("PATCH \(offset)")
            if offset == "0" { loader.finish(offset: 4) }
            else { XCTAssertEqual(loader.body(), Data("456789".utf8)); loader.finish(offset: 10) }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryUploadURLProtocol.self]
        let session = URLSession(configuration: config)
        let transport = BackgroundTusUploadTransport(configuration: config)
        defer { transport.invalidateAndCancel(); session.invalidateAndCancel(); RecoveryUploadURLProtocol.handler = nil }
        let api = APIClient(session: session, backgroundTusTransport: transport)
        let upload = VideoUploadResponse(ok: true, uid: "video", uploadSessionId: "lease",
            uploadUrl: URL(string: "https://upload.invalid/\(UUID())")!, uploadProtocol: "tus", poster: nil, freshUpload: true)
        _ = try await api.uploadVideoFile(fileURL: source, upload: upload, attemptId: "partial-success")
        XCTAssertEqual(state.calls, ["PATCH 0", "HEAD", "PATCH 4"])
    }

    @MainActor
    func testSubmittedWifiToCellularPromotionSettlesPatchThenHeadsAndResumesRemainder() async throws {
        let bytes = Data("0123456789".utf8)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("promoted-background-\(UUID()).mp4")
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let started = expectation(description: "private PATCH started")
        let state = RecoveryUploadState()
        RecoveryUploadURLProtocol.handler = { loader in
            if loader.request.httpMethod == "HEAD" {
                XCTAssertTrue(state.cancelled, "The old restricted PATCH must settle before offset reconciliation")
                state.record("HEAD")
                loader.finish(offset: 4)
                return
            }
            let offset = loader.request.value(forHTTPHeaderField: "Upload-Offset")!
            state.record("PATCH \(offset)")
            if offset == "0" {
                XCTAssertFalse(loader.request.allowsCellularAccess)
                XCTAssertFalse(loader.request.allowsExpensiveNetworkAccess)
                XCTAssertFalse(loader.request.allowsConstrainedNetworkAccess)
                XCTAssertEqual(loader.body(), bytes)
                loader.onStop = { state.cancel() }
                started.fulfill()
            } else {
                XCTAssertTrue(state.cancelled)
                XCTAssertTrue(loader.request.allowsCellularAccess)
                XCTAssertTrue(loader.request.allowsExpensiveNetworkAccess)
                XCTAssertTrue(loader.request.allowsConstrainedNetworkAccess)
                XCTAssertEqual(offset, "4")
                XCTAssertEqual(loader.body(), Data("456789".utf8))
                loader.finish(offset: 10)
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryUploadURLProtocol.self]
        let session = URLSession(configuration: config)
        let transport = BackgroundTusUploadTransport(configuration: config)
        defer { transport.invalidateAndCancel(); session.invalidateAndCancel(); RecoveryUploadURLProtocol.handler = nil }
        let api = APIClient(session: session, backgroundTusTransport: transport)
        let owner = StoryUploadJobOwnership(clientUploadId: UUID().uuidString.lowercased(), observeNetwork: false)
        let upload = VideoUploadResponse(ok: true, uid: "video", uploadSessionId: "same-private-lease",
            uploadUrl: URL(string: "https://upload.invalid/\(UUID())")!, uploadProtocol: "tus", poster: nil, freshUpload: true)
        let task = Task {
            try await owner.transfer { restricted in
                try await api.uploadVideoFile(fileURL: source, upload: upload,
                    attemptId: owner.jobID, unmeteredOnly: restricted)
            }
        }
        owner.own(task)
        await fulfillment(of: [started], timeout: 2)
        owner.promote()
        owner.networkChanged(limited: true)
        _ = try await task.value
        owner.finish()
        XCTAssertEqual(state.calls, ["PATCH 0", "HEAD", "PATCH 4"])
        XCTAssertFalse(task.isCancelled)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor
    func testStalledBackgroundPatchCancelsBeforeHeadAndResumesOnlyUnacceptedBytes() async throws {
        let bytes = Data("0123456789".utf8)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("recover-background-\(UUID()).mp4")
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let state = RecoveryUploadState()
        RecoveryUploadURLProtocol.handler = { loader in
            switch loader.request.httpMethod {
            case "HEAD":
                XCTAssertTrue(state.cancelled, "HEAD must wait for the stalled PATCH cancellation")
                state.record("HEAD")
                loader.finish(offset: 4)
            default:
                let offset = loader.request.value(forHTTPHeaderField: "Upload-Offset")!
                state.record("PATCH \(offset)")
                if offset == "0" {
                    XCTAssertEqual(loader.body(), bytes)
                    loader.onStop = { state.cancel() }
                    // Leave the request open until the real progress monitor cancels it.
                } else {
                    XCTAssertEqual(offset, "4")
                    XCTAssertEqual(loader.body(), Data("456789".utf8))
                    loader.finish(offset: 10)
                }
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryUploadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let transport = BackgroundTusUploadTransport(configuration: configuration, stallTimeout: 0.25)
        defer { transport.invalidateAndCancel(); session.invalidateAndCancel(); RecoveryUploadURLProtocol.handler = nil }
        let api = APIClient(session: session, backgroundTusTransport: transport)
        let upload = VideoUploadResponse(ok: true, uid: "video", uploadSessionId: "lease",
            uploadUrl: URL(string: "https://upload.invalid/\(UUID())")!, uploadProtocol: "tus", poster: nil, freshUpload: true)
        _ = try await api.uploadVideoFile(fileURL: source, upload: upload, attemptId: "recovery-test")
        XCTAssertEqual(state.calls, ["PATCH 0", "HEAD", "PATCH 4"])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}

private final class RecoveryUploadState: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var events: [String] = []
    var cancelled: Bool { lock.withLock { stopped } }
    var calls: [String] { lock.withLock { events } }
    func cancel() { lock.withLock { stopped = true } }
    func record(_ value: String) { lock.withLock { events.append(value) } }
}

private final class RecoveryUploadURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((RecoveryUploadURLProtocol) -> Void)?
    var onStop: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(self) }
    override func stopLoading() { onStop?() }
    func finish(offset: Int) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil,
                                       headerFields: ["Upload-Offset": String(offset)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    func body() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }
}
