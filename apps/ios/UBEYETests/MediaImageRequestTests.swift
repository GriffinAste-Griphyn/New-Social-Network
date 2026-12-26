import Foundation
import UIKit
import XCTest
@testable import UBEYE

@MainActor
final class MediaImageRequestTests: XCTestCase {
    func testRetryPolicyStopsAuthorizationMissingObjectsAndInvalidBytes() {
        for status in [400, 401, 403, 404, 410, 422] {
            XCTAssertNil(MediaImageLoadFailure.http(status, retryAfter: nil).retryDelay(afterAttempt: 1))
        }
        XCTAssertNil(MediaImageLoadFailure.invalidResponse.retryDelay(afterAttempt: 1))
        XCTAssertNil(MediaImageLoadFailure.cancelled.retryDelay(afterAttempt: 1))
        XCTAssertNil(MediaImageLoadFailure.transport(NSURLErrorServerCertificateUntrusted).retryDelay(afterAttempt: 1))
        for failure in [MediaImageLoadFailure.transport(NSURLErrorTimedOut), .transport(NSURLErrorNotConnectedToInternet),
                        .http(503, retryAfter: nil), .http(429, retryAfter: 3)] {
            XCTAssertNotNil(failure.retryDelay(afterAttempt: 1))
            XCTAssertNil(failure.retryDelay(afterAttempt: 4))
        }
        XCTAssertEqual(MediaImageLoadFailure.http(429, retryAfter: 3).retryDelay(afterAttempt: 1), 3)
        XCTAssertNil(MediaImageLoadFailure.http(503, retryAfter: 60).retryDelay(afterAttempt: 1))
        XCTAssertFalse(MediaImageLoadFailure.http(429, retryAfter: 3).canResultFromDeferral)
        XCTAssertFalse(MediaImageLoadFailure.http(503, retryAfter: nil).canResultFromDeferral)
        XCTAssertTrue(MediaImageLoadFailure.transport(NSURLErrorTimedOut).canResultFromDeferral)
    }

    func testHTTPRetryBudgetIsSharedAndPermanentFailuresStopAfterOneRequest() async throws {
        for status in [401, 403, 404, 503] {
            let setup = makeSetup()
            defer { setup.close() }
            let gate = ImageRequestGate()
            ImageRequestURLProtocol.handler = { gate.add($0) }
            let url = imageURL()
            let first = Task { await setup.cache.loadImage(for: url, maxPixelDimension: 128) }
            let second = Task { await setup.cache.loadImage(for: url, maxPixelDimension: 512) }
            try await waitUntil { gate.count == 1 }
            await drainActorTurns()
            for index in 0..<(status == 503 ? 4 : 1) {
                try await waitUntil { gate.count == index + 1 }
                gate.at(index)?.finish(status: status)
            }
            let images = await (first.value, second.value)
            XCTAssertNil(images.0)
            XCTAssertNil(images.1)
            XCTAssertEqual(gate.count, status == 503 ? 4 : 1)
        }
    }

    func testVisibleConsumerSurvivesSpeculativeConsumerCancellationAcrossPixelBudgets() async throws {
        let disk = ImageRequestDiskLookupGate()
        let setup = ImageRequestSetup(diskLookup: { _, _ in await disk.lookup() })
        defer { setup.close() }
        defer { Task { await disk.release() } }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let url = imageURL()
        let cancelled = expectation(description: "Cancelled consumer returns without waiting for the shared response")
        let speculative = Task {
            let result = await setup.cache.loadImage(for: url, maxPixelDimension: 128,
                request: MediaImageRequest(purpose: .speculative))
            XCTAssertNil(result)
            cancelled.fulfill()
        }
        try await waitUntil { gate.count == 1 }
        let visible = Task { await setup.cache.loadImage(for: url, maxPixelDimension: 512) }
        // The visible presentation already owns an image lease, but has not yet
        // joined the byte load. Exercise that boundary deterministically.
        try await waitUntilAsync { await disk.secondLookupIsWaiting }
        speculative.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        setup.environment.value.speculativeLimit = 0
        setup.cache.trimForMemoryPressure()
        let sharedTasks = await setup.session.allTasks
        XCTAssertEqual(sharedTasks.first?.state, .running)
        XCTAssertEqual(sharedTasks.first?.priority, URLSessionTask.highPriority)
        await disk.release()
        gate.at(0)?.finish(data: fixture())
        let image = await visible.value
        await speculative.value
        XCTAssertNotNil(image)
        XCTAssertEqual(gate.count, 1)
    }

    func testBudgetSuspendsNeighborAndVisibilityPromotesSameTransfer() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let request = MediaImageRequest(purpose: .next)
        let loading = Task { await setup.cache.loadImage(for: imageURL(), request: request) }
        try await waitUntil { gate.count == 1 }
        let tasks = await setup.session.allTasks
        let task = try XCTUnwrap(tasks.first)
        setup.environment.value.speculativeLimit = 0
        setup.cache.refreshRequestScheduling()
        XCTAssertEqual(task.state, .suspended)
        request.updatePurpose(.visible)
        XCTAssertEqual(task.state, .running)
        XCTAssertEqual(task.priority, URLSessionTask.highPriority)
        gate.at(0)?.finish(data: fixture())
        let image = await loading.value
        XCTAssertNotNil(image)
        XCTAssertEqual(gate.count, 1, "Promotion must not restart the shared transfer")
    }

    func testNextImagePreemptsSpeculationAndReleasesItsSlotWhenBytesComplete() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        setup.environment.value.speculativeLimit = 1
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let speculativeURL = imageURL()
        let nextURL = imageURL()
        let speculative = Task { await setup.cache.loadImage(for: speculativeURL,
            request: MediaImageRequest(purpose: .speculative)) }
        try await waitUntil { gate.count == 1 }
        let originalTasks = await setup.session.allTasks
        let originalTask = try XCTUnwrap(originalTasks.first)
        let next = Task { await setup.cache.loadImage(for: nextURL,
            request: MediaImageRequest(purpose: .next)) }
        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(originalTask.state, .suspended)
        gate.at(1)?.finish(data: fixture())
        try await waitUntil { originalTask.state == .running }
        gate.at(0)?.finish(data: fixture())
        let images = await (speculative.value, next.value)
        XCTAssertNotNil(images.0)
        XCTAssertNotNil(images.1)
        XCTAssertEqual(gate.count, 2)
    }

    func testDeferredTimeoutDoesNotConsumeActiveRetryBudget() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let loading = Task { await setup.cache.loadImage(for: imageURL(), request: MediaImageRequest(purpose: .next)) }
        try await waitUntil { gate.count == 1 }
        setup.environment.value.speculativeLimit = 0
        setup.cache.refreshRequestScheduling()
        // Simulate Foundation expiring its 25s timeout while intentionally parked.
        // No wall-clock wait or invented speed measurement is needed.
        gate.at(0)?.fail(URLError(.timedOut))
        await drainActorTurns()
        XCTAssertEqual(gate.count, 1)
        setup.environment.value.speculativeLimit = 1
        setup.cache.refreshRequestScheduling()
        for attempt in 1...3 {
            try await waitUntil { gate.count == attempt + 1 }
            gate.at(attempt)?.finish(status: 503)
        }
        try await waitUntil { gate.count == 5 }
        gate.at(4)?.finish(data: fixture())
        let image = await loading.value
        XCTAssertNotNil(image, "A deferred timeout must leave all four actual attempts available")
    }

    func testProviderRetryAfterStillAppliesAfterARequestWasDeferred() async throws {
        let retry = ImageRequestRetryGate()
        let setup = ImageRequestSetup(retrySleep: { delay in await retry.wait(delay) })
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let request = MediaImageRequest(purpose: .next)
        let loading = Task { await setup.cache.loadImage(for: imageURL(), request: request) }
        try await waitUntil { gate.count == 1 }
        setup.environment.value.speculativeLimit = 0
        setup.cache.refreshRequestScheduling()
        request.updatePurpose(.visible)
        gate.at(0)?.finish(status: 429, retryAfter: "3")
        try await waitUntilAsync { await retry.delay == 3 }
        XCTAssertEqual(gate.count, 1, "Deferral cannot bypass a provider's Retry-After")
        await retry.release()
        try await waitUntil { gate.count == 2 }
        gate.at(1)?.finish(data: fixture())
        let image = await loading.value
        XCTAssertNotNil(image)
    }

    func testRetryAfterDoesNotOccupyTheOnlySpeculativeTransferSlot() async throws {
        let retry = ImageRequestRetryGate()
        let setup = ImageRequestSetup(retrySleep: { delay in await retry.wait(delay) })
        defer { setup.close() }
        setup.environment.value.speculativeLimit = 1
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let firstURL = imageURL()
        let secondURL = imageURL()
        let first = Task { await setup.cache.loadImage(for: firstURL, request: MediaImageRequest(purpose: .next)) }
        try await waitUntil { gate.count == 1 }
        gate.at(0)?.finish(status: 429, retryAfter: "3")
        try await waitUntilAsync { await retry.delay == 3 }
        let second = Task { await setup.cache.loadImage(for: secondURL, request: MediaImageRequest(purpose: .next)) }
        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(gate.at(1)?.request.url, secondURL)
        gate.at(1)?.finish(data: fixture())
        let secondImage = await second.value
        XCTAssertNotNil(secondImage)
        await retry.release()
        try await waitUntil { gate.count == 3 }
        XCTAssertEqual(gate.at(2)?.request.url, firstURL)
        gate.at(2)?.finish(data: fixture())
        let firstImage = await first.value
        XCTAssertNotNil(firstImage)
    }

    func testOfflineRequestWaitsForReconnectButVisibleDiskHitDoesNot() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        setup.environment.value.connected = false
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let url = imageURL()
        let loading = Task { await setup.cache.loadImage(for: url) }
        await drainActorTurns()
        XCTAssertEqual(gate.count, 0)
        setup.environment.value.connected = true
        setup.cache.refreshRequestScheduling()
        try await waitUntil { gate.count == 1 }
        gate.at(0)?.finish(data: fixture())
        let image = await loading.value
        XCTAssertNotNil(image)

        let localURL = imageURL()
        let stored = await setup.disk.storeImageData(fixture(), for: localURL, contentType: "image/png", namespace: "image-test")
        XCTAssertNotNil(stored)
        setup.environment.value.connected = false
        setup.environment.value.speculativeLimit = 0
        setup.cache.refreshRequestScheduling()
        let cached = await setup.cache.loadImage(for: localURL)
        XCTAssertNotNil(cached)
        XCTAssertEqual(gate.count, 1)
    }

    func testCancellingParkedConsumerDoesNotStartAfterBudgetReturns() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        setup.environment.value.speculativeLimit = 0
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let loading = Task { await setup.cache.loadImage(for: imageURL(), request: MediaImageRequest(purpose: .speculative)) }
        await drainActorTurns()
        loading.cancel()
        let cancelled = await loading.value
        XCTAssertNil(cancelled)
        setup.environment.value.speculativeLimit = 4
        setup.cache.refreshRequestScheduling()
        await drainActorTurns()
        XCTAssertEqual(gate.count, 0)
    }

    func testMemoryTrimDropsCacheButPreservesVisibleAndMountedNeighborLeases() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let bytes = fixture()
        let cachedURL = imageURL()
        _ = await setup.disk.storeImageData(bytes, for: cachedURL, contentType: "image/png", namespace: "image-test")
        let cached = await setup.cache.loadImage(for: cachedURL)
        XCTAssertNotNil(cached)
        XCTAssertNotNil(setup.cache.cachedImage(for: cachedURL))
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let visibleURL = imageURL()
        let nextURL = imageURL()
        let nextLease = MediaImageRequest(purpose: .next)
        let visible = Task { await setup.cache.loadImage(for: visibleURL) }
        let next = Task { await setup.cache.loadImage(for: nextURL, request: nextLease) }
        try await waitUntil { gate.count == 2 }
        let transfers = await setup.session.allTasks
        let visibleTransfer = try XCTUnwrap(transfers.first { $0.originalRequest?.url == visibleURL })
        let nextTransfer = try XCTUnwrap(transfers.first { $0.originalRequest?.url == nextURL })
        setup.environment.value.speculativeLimit = 0
        setup.cache.trimForMemoryPressure()
        XCTAssertNil(setup.cache.cachedImage(for: cachedURL))
        XCTAssertEqual(visibleTransfer.state, .running)
        XCTAssertEqual(nextTransfer.state, .suspended)
        gate.matching(visibleURL)?.finish(data: bytes)
        let visibleImage = await visible.value
        XCTAssertNotNil(visibleImage)
        nextLease.updatePurpose(.visible)
        XCTAssertEqual(nextTransfer.state, .running)
        gate.matching(nextURL)?.finish(data: bytes)
        let nextImage = await next.value
        XCTAssertNotNil(nextImage, "A mounted neighbor must still complete after memory trim and promotion")
        XCTAssertEqual(gate.count, 2)
    }

    func testAccountChangeRetiresInflightRequestEvenWhenNamespaceReturns() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let url = imageURL()
        let previous = Task { await setup.cache.loadImage(for: url) }
        try await waitUntil { gate.count == 1 }
        setup.cache.activate(namespace: "other-account")
        setup.cache.activate(namespace: "image-test")
        let cancelled = await previous.value
        XCTAssertNil(cancelled)
        let current = Task { await setup.cache.loadImage(for: url) }
        try await waitUntil { gate.count == 2 }
        gate.at(1)?.finish(data: fixture())
        let image = await current.value
        XCTAssertNotNil(image)
        XCTAssertEqual(gate.count, 2)
    }

    func testProgressivePromotionRetainsThumbnailAndSharesRetryPolicy() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let thumbnailURL = imageURL()
        let fullURL = imageURL()
        let bytes = fixture()
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { loader in
            if loader.request.url == thumbnailURL { loader.finish(data: bytes) }
            else { gate.add(loader) }
        }
        let loader = ProgressiveImageLoader(cache: setup.cache)
        loader.updatePurpose(.next)
        let loading = Task { await loader.load(placeholderURL: nil, thumbnailURL: thumbnailURL, fullURL: fullURL) }
        try await waitUntil { loader.stage == .thumbnail && gate.count == 1 }
        let displayed = try XCTUnwrap(loader.image)
        setup.environment.value.speculativeLimit = 0
        setup.cache.refreshRequestScheduling()
        loader.updatePurpose(.visible)
        XCTAssertTrue(loader.image === displayed)
        XCTAssertEqual(loader.stage, .thumbnail)
        gate.at(0)?.finish(status: 503)
        try await waitUntil { gate.count == 2 }
        XCTAssertTrue(loader.image === displayed)
        gate.at(1)?.finish(data: bytes)
        await loading.value
        XCTAssertEqual(loader.stage, .full)
    }

    func testRetiredProgressiveLoadCannotChangeReplacementPresentation() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let loader = ProgressiveImageLoader(cache: setup.cache)
        let oldURL = imageURL()
        let newURL = imageURL()
        let previous = Task { await loader.load(placeholderURL: nil, thumbnailURL: nil, fullURL: oldURL) }
        try await waitUntil { gate.count == 1 }
        previous.cancel()
        let replacement = Task { await loader.load(placeholderURL: nil, thumbnailURL: nil, fullURL: newURL) }
        try await waitUntil { gate.count == 2 }
        gate.at(1)?.finish(data: fixture())
        await replacement.value
        let current = try XCTUnwrap(loader.image)
        await previous.value
        XCTAssertTrue(loader.image === current)
        XCTAssertEqual(loader.stage, .full)
        XCTAssertNil(setup.cache.cachedImage(for: oldURL))
    }

    func testDeferredImageDoesNotUseIdleCapacityAndResumesSameTransferWhenVisible() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let request = MediaImageRequest(purpose: .visible)
        let loading = Task { await setup.cache.loadImage(for: imageURL(), request: request) }
        try await waitUntil { gate.count == 1 }
        let tasks = await setup.session.allTasks
        let transfer = try XCTUnwrap(tasks.first)
        request.updatePurpose(.deferred)
        XCTAssertEqual(transfer.state, .suspended)
        setup.environment.value.speculativeLimit = 10
        setup.cache.refreshRequestScheduling()
        XCTAssertEqual(transfer.state, .suspended, "Offscreen views cannot consume spare speculative capacity")
        request.updatePurpose(.visible)
        XCTAssertEqual(transfer.state, .running)
        gate.at(0)?.finish(data: fixture())
        let image = await loading.value
        XCTAssertNotNil(image)
        XCTAssertEqual(gate.count, 1)
    }

    func testOptionalMediumDeadlineAllowsTheBoundedBytesToTransferOnSlowNetworks() {
        XCTAssertEqual(ProgressiveImageDeliveryPolicy.mediumTimeout(throughput: 1_000_000), .seconds(4.6))
        XCTAssertEqual(ProgressiveImageDeliveryPolicy.mediumTimeout(throughput: nil), .seconds(8))
        XCTAssertEqual(ProgressiveImageDeliveryPolicy.mediumTimeout(throughput: 100_000), .seconds(8))
        XCTAssertEqual(ProgressiveImageDeliveryPolicy.mediumTimeout(throughput: 20_000_000), .seconds(2))
        XCTAssertEqual(ProgressiveImageDeliveryPolicy.mediumTimeout(throughput: .nan), .seconds(8))
    }

    func testPhotoDeliveryPolicyPreservesFullOnGoodNetworksAndUsesMediumForBoundedDisplays() {
        XCTAssertFalse(ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1920, constrained: false, throughput: 8_000_000).mediumFirst)
        XCTAssertTrue(ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1920, constrained: true, throughput: nil).mediumFirst)
        XCTAssertTrue(ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1920, constrained: false, throughput: 1_000_000).mediumFirst)
        XCTAssertTrue(ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1280, constrained: false, throughput: nil).mediumSatisfiesDisplay)
        XCTAssertFalse(ProgressiveImageDeliveryPolicy(hasMedium: false, maxPixelDimension: 1280, constrained: true, throughput: nil).mediumFirst)
    }

    func testSlowPhotoRequestsMediumBeforeFullAndRetainsItDuringUpgrade() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let medium = imageURL(), full = imageURL(), thumbnail = imageURL()
        let loader = ProgressiveImageLoader(cache: setup.cache)
        let loading = Task { await loader.load(placeholderURL: nil, thumbnailURL: thumbnail, mediumURL: medium, fullURL: full,
            deliveryPolicy: ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1920, constrained: true, throughput: nil)) }
        try await waitUntil { gate.count == 1 }
        XCTAssertEqual(gate.at(0)?.request.url, medium)
        gate.at(0)?.finish(data: fixture())
        try await waitUntil { gate.count == 2 && loader.stage == .medium }
        let displayed = try XCTUnwrap(loader.image)
        XCTAssertEqual(gate.at(1)?.request.url, full)
        XCTAssertTrue(loader.image === displayed)
        gate.at(1)?.finish(data: fixture())
        await loading.value
        XCTAssertEqual(loader.stage, .full)
        XCTAssertEqual(gate.count, 2)
    }

    func testMediumFailureFallsBackToFullForSmallDisplay() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let medium = imageURL(), full = imageURL()
        let loader = ProgressiveImageLoader(cache: setup.cache)
        let loading = Task { await loader.load(placeholderURL: nil, thumbnailURL: nil, mediumURL: medium, fullURL: full,
            maxPixelDimension: 1280) }
        try await waitUntil { gate.count == 1 }
        gate.at(0)?.finish(status: 404)
        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(gate.at(1)?.request.url, full)
        gate.at(1)?.finish(data: fixture())
        await loading.value
        XCTAssertEqual(loader.stage, .full)
    }

    func testMediumRenditionDecodesOptionallyWithoutBreakingHistoricalResponses() throws {
        let old = Data(#"{"mediaUrl":"https://images.invalid/full.webp"}"#.utf8)
        let current = Data(#"{"mediaUrl":"https://images.invalid/full.webp","mediumUrl":"https://images.invalid/medium.webp"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(StoryMediaRendition.self, from: old).mediumUrl)
        XCTAssertEqual(try JSONDecoder().decode(StoryMediaRendition.self, from: current).mediumUrl?.lastPathComponent, "medium.webp")
    }

    func testStalledOptionalMediumFallsBackWithoutWaitingForTransportRetryBudget() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let medium = imageURL(), full = imageURL()
        let loader = ProgressiveImageLoader(cache: setup.cache)
        let loading = Task { await loader.load(placeholderURL: nil, thumbnailURL: nil, mediumURL: medium, fullURL: full,
            deliveryPolicy: ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1920, constrained: true, throughput: nil),
            mediumDeadline: .milliseconds(50)) }
        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(gate.at(0)?.request.url, medium)
        XCTAssertEqual(gate.at(1)?.request.url, full)
        gate.at(1)?.finish(data: fixture())
        await loading.value
        XCTAssertEqual(loader.stage, .full)
    }

    func testMediumDeadlinePreservesAnotherConsumersRequest() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let medium = imageURL(), full = imageURL()
        let other = Task { await setup.cache.loadImage(for: medium, maxPixelDimension: 1280) }
        try await waitUntil { gate.count == 1 }
        let loader = ProgressiveImageLoader(cache: setup.cache)
        let loading = Task { await loader.load(placeholderURL: nil, thumbnailURL: nil, mediumURL: medium, fullURL: full,
            deliveryPolicy: ProgressiveImageDeliveryPolicy(hasMedium: true, maxPixelDimension: 1920, constrained: true, throughput: nil),
            mediumDeadline: .milliseconds(50)) }
        try await waitUntil { gate.count == 2 }
        gate.at(0)?.finish(data: fixture())
        gate.at(1)?.finish(data: fixture())
        let otherImage = await other.value
        await loading.value
        XCTAssertNotNil(otherImage, "Timing out an optional stage must release only its own consumer")
        XCTAssertEqual(loader.stage, .full)
        XCTAssertEqual(gate.count, 2)
    }

    func testDirectPosterTransportPreservesSizesAndCanonicalCacheAcrossCredentialRotation() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let canonical = posterURL()
        let delivery = posterDelivery(token: "old", expiresAt: Date().addingTimeInterval(120))
        setup.cache.registerPosterDelivery(delivery, for: canonical, namespace: "image-test")
        let variants = [(StoryMediaURLPolicy.thumbnail(canonical)!, delivery.thumbnailUrl!, CGFloat(640)),
                        (StoryMediaURLPolicy.card(canonical)!, delivery.cardUrl!, CGFloat(1280)),
                        (canonical, delivery.displayUrl!, CGFloat(1920))]
        var images: [UIImage] = []
        for (index, variant) in variants.enumerated() {
            let task = Task { await setup.cache.loadImage(for: variant.0) }
            try await waitUntil { gate.count == index + 1 }
            XCTAssertEqual(gate.at(index)?.request.url, variant.1)
            XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: variant.0), variant.2)
            gate.at(index)?.finish(data: fixture())
            let loaded = await task.value
            images.append(try XCTUnwrap(loaded))
        }
        setup.cache.registerPosterDelivery(posterDelivery(token: "new", expiresAt: Date().addingTimeInterval(180)),
            for: canonical, namespace: "image-test")
        for (index, variant) in variants.enumerated() {
            let rotated = URL(string: variant.0.absoluteString.replacingOccurrences(of: "token=app-old", with: "token=app-new"))!
            let cached = await setup.cache.loadImage(for: rotated)
            XCTAssertTrue(cached === images[index], "JWT rotation must reuse canonical decoded bytes")
        }
        XCTAssertEqual(gate.count, 3)
    }

    func testDirectPosterFailuresShareOneCanonicalFallbackAndPreserveSurvivingConsumer() async throws {
        for failure in ["authorization", "network", "invalid-bytes"] {
            let persistence = PosterPersistenceRecorder()
            let setup = ImageRequestSetup(persistence: { data, url, _, namespace in
                await persistence.record(data: data, url: url, namespace: namespace)
            })
            defer { setup.close() }
            let gate = ImageRequestGate()
            ImageRequestURLProtocol.handler = { gate.add($0) }
            let canonical = posterURL()
            let delivery = posterDelivery(token: failure, expiresAt: Date().addingTimeInterval(120))
            setup.cache.registerPosterDelivery(delivery, for: canonical, namespace: "image-test")
            let cancelled = Task { await setup.cache.loadImage(for: canonical, maxPixelDimension: 128) }
            let survivor = Task { await setup.cache.loadImage(for: canonical, maxPixelDimension: 512) }
            try await waitUntil { gate.count == 1 }
            XCTAssertEqual(gate.at(0)?.request.url, delivery.displayUrl)
            switch failure {
            case "authorization": gate.at(0)?.finish(status: 403)
            case "network": gate.at(0)?.fail(URLError(.networkConnectionLost))
            default: gate.at(0)?.finish(data: Data("not an image".utf8))
            }
            try await waitUntil { gate.count == 2 }
            XCTAssertEqual(gate.at(1)?.request.url, canonical)
            cancelled.cancel()
            await drainActorTurns()
            let transfers = await setup.session.allTasks
            XCTAssertEqual(transfers.first(where: { $0.originalRequest?.url == canonical })?.priority, URLSessionTask.highPriority)
            let bytes = fixture()
            gate.at(1)?.finish(data: bytes)
            let results = await (cancelled.value, survivor.value)
            XCTAssertNil(results.0)
            XCTAssertNotNil(results.1)
            try await waitUntilAsync { await persistence.count == 1 }
            let persisted = await persistence.last
            XCTAssertEqual(persisted?.data, bytes, "Rejected direct bytes must never enter the disk cache")
            XCTAssertEqual(persisted?.url, canonical)
            XCTAssertEqual(persisted?.namespace, "image-test")
            XCTAssertEqual(gate.count, 2, "Both pixel consumers must share the same canonical fallback")
        }
    }

    func testDeferredPosterUsesRequestTimeExpiryOrRefreshedCredential() async throws {
        for refresh in [false, true] {
            let clock = PosterTestClock()
            let setup = ImageRequestSetup(posterNow: { clock.now })
            defer { setup.close() }
            let gate = ImageRequestGate()
            ImageRequestURLProtocol.handler = { gate.add($0) }
            let canonical = posterURL()
            setup.cache.registerPosterDelivery(posterDelivery(token: "old", expiresAt: clock.now.addingTimeInterval(60)),
                for: canonical, namespace: "image-test")
            let request = MediaImageRequest(purpose: .deferred)
            let task = Task { await setup.cache.loadImage(for: canonical, request: request) }
            await drainActorTurns()
            XCTAssertEqual(gate.count, 0)
            clock.now = clock.now.addingTimeInterval(120)
            let latest = posterDelivery(token: "fresh", expiresAt: clock.now.addingTimeInterval(120))
            if refresh { setup.cache.registerPosterDelivery(latest, for: canonical, namespace: "image-test") }
            request.updatePurpose(.visible)
            try await waitUntil { gate.count == 1 }
            XCTAssertEqual(gate.at(0)?.request.url, refresh ? latest.displayUrl : canonical)
            gate.at(0)?.finish(data: fixture())
            let image = await task.value
            XCTAssertNotNil(image)
        }
    }

    func testAccountSwitchClearsPosterTransportAndRejectsOldScopeRegistration() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let canonical = posterURL()
        let delivery = posterDelivery(token: "account-a", expiresAt: Date().addingTimeInterval(120))
        setup.cache.registerPosterDelivery(delivery, for: canonical, namespace: "image-test")
        setup.cache.activate(namespace: "account-b")
        setup.cache.registerPosterDelivery(delivery, for: canonical, namespace: "image-test")
        let task = Task { await setup.cache.loadImage(for: canonical) }
        try await waitUntil { gate.count == 1 }
        XCTAssertEqual(gate.at(0)?.request.url, canonical)
        gate.at(0)?.finish(data: fixture())
        let image = await task.value
        XCTAssertNotNil(image)
    }

    func testLateDirectFailureDoesNotDiscardRefreshedPosterTransport() async throws {
        let setup = makeSetup()
        defer { setup.close() }
        let gate = ImageRequestGate()
        ImageRequestURLProtocol.handler = { gate.add($0) }
        let canonical = posterURL()
        let small = StoryMediaURLPolicy.thumbnail(canonical)!
        let card = StoryMediaURLPolicy.card(canonical)!
        setup.cache.registerPosterDelivery(posterDelivery(token: "old", expiresAt: Date().addingTimeInterval(60)),
            for: canonical, namespace: "image-test")
        let first = Task { await setup.cache.loadImage(for: small) }
        try await waitUntil { gate.count == 1 }
        let latest = posterDelivery(token: "fresh", expiresAt: Date().addingTimeInterval(180))
        setup.cache.registerPosterDelivery(latest, for: canonical, namespace: "image-test")
        gate.at(0)?.finish(status: 403)
        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(gate.at(1)?.request.url, small)
        let second = Task { await setup.cache.loadImage(for: card) }
        try await waitUntil { gate.count == 3 }
        XCTAssertEqual(gate.at(2)?.request.url, latest.cardUrl)
        gate.at(1)?.finish(data: fixture())
        gate.at(2)?.finish(data: fixture())
        let images = await (first.value, second.value)
        XCTAssertNotNil(images.0)
        XCTAssertNotNil(images.1)
    }

    private func posterURL() -> URL {
        URL(string: "https://app.invalid/api/story-media/cloudflare-stream/video123/thumbnails/thumbnail.jpg?v=7&token=app-old")!
    }

    private func posterDelivery(token: String, expiresAt: Date) -> StoryPosterDelivery {
        func url(_ width: Int, _ height: Int) -> URL {
            URL(string: "https://customer.cloudflarestream.com/\(token)/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=\(width)&height=\(height)")!
        }
        return StoryPosterDelivery(thumbnailUrl: url(360, 640), cardUrl: url(720, 1280), displayUrl: url(1080, 1920),
            expiresAt: ISO8601DateFormatter().string(from: expiresAt))
    }

    private func makeSetup() -> ImageRequestSetup { ImageRequestSetup() }
    private func imageURL() -> URL { URL(string: "https://images.invalid/\(UUID()).png")! }
    private func fixture() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 24, height: 32)).pngData { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
        }
    }
    private func drainActorTurns() async { for _ in 0..<30 { await Task.yield() } }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate())
    }
    private func waitUntilAsync(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await predicate()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let satisfied = await predicate()
        XCTAssertTrue(satisfied)
    }
}

@MainActor
private final class ImageRequestEnvironment {
    var value = MediaImageRequestEnvironment(connected: true, speculativeLimit: 4)
}

@MainActor
private final class ImageRequestSetup {
    let environment = ImageRequestEnvironment()
    let session: URLSession
    let disk: MediaFileDiskCache
    let cache: MediaImageCache
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("image-request-\(UUID())")
    init(diskLookup: (@Sendable (URL, String) async -> URL?)? = nil,
         persistence: @escaping @Sendable (Data, URL, String?, String) async -> Void = { _, _, _, _ in },
         posterNow: @escaping @MainActor () -> Date = Date.init,
         retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in }) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageRequestURLProtocol.self]
        session = URLSession(configuration: configuration)
        disk = MediaFileDiskCache(rootURL: directory, maximumBytes: 4 * 1024 * 1024, minimumAvailableCapacity: 0)
        let environment = self.environment
        cache = MediaImageCache(session: session, diskCache: disk, namespace: "image-test",
            persistence: persistence, diskLookup: diskLookup,
            requestEnvironment: { environment.value }, retrySleep: retrySleep, posterNow: posterNow)
    }
    func close() {
        cache.removeAll()
        session.invalidateAndCancel()
        ImageRequestURLProtocol.handler = nil
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor ImageRequestRetryGate {
    private(set) var delay: TimeInterval?
    private var continuation: CheckedContinuation<Void, Never>?
    func wait(_ delay: TimeInterval) async {
        self.delay = delay
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor ImageRequestDiskLookupGate {
    private var lookups = 0
    private(set) var secondLookupIsWaiting = false
    private var continuation: CheckedContinuation<Void, Never>?
    func lookup() async -> URL? {
        lookups += 1
        if lookups == 2 {
            secondLookupIsWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }
        return nil
    }
    func release() { continuation?.resume(); continuation = nil }
}

private final class ImageRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var loaders: [ImageRequestURLProtocol] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return loaders.count }
    func add(_ loader: ImageRequestURLProtocol) { lock.lock(); loaders.append(loader); lock.unlock() }
    func at(_ index: Int) -> ImageRequestURLProtocol? {
        lock.lock(); defer { lock.unlock() }
        return loaders.indices.contains(index) ? loaders[index] : nil
    }
    func matching(_ url: URL) -> ImageRequestURLProtocol? {
        lock.lock(); defer { lock.unlock() }
        return loaders.first { $0.request.url == url }
    }
}

private final class ImageRequestURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((ImageRequestURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(self) }
    override func stopLoading() {}
    func fail(_ error: Error) { client?.urlProtocol(self, didFailWithError: error) }
    func finish(status: Int = 200, data: Data = Data(), retryAfter: String? = nil) {
        var headers = ["Content-Type": "image/png"]
        headers["Retry-After"] = retryAfter
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
private final class PosterTestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

private actor PosterPersistenceRecorder {
    struct Entry { let data: Data; let url: URL; let namespace: String }
    private(set) var count = 0
    private(set) var last: Entry?
    func record(data: Data, url: URL, namespace: String) {
        count += 1
        last = Entry(data: data, url: url, namespace: namespace)
    }
}
