import Foundation
import XCTest
@testable import UBEYE

final class MobileResponseDiskCacheTests: XCTestCase {
    private struct Marker: Codable, Equatable { let name: String }

    func testInvalidationRejectsAnOlderWriteArrivingAfterRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("feed-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.writeFeed(Marker(name: "old"), namespace: "account", revision: 1)
        await cache.invalidateFeed(namespace: "account", revision: 2)
        await cache.writeFeed(Marker(name: "late-old"), namespace: "account", revision: 1)
        let restored = await cache.read(Marker.self, namespace: "account", key: "feed", maxAge: 60)
        XCTAssertNil(restored)
    }

    func testNewSnapshotSurvivesSameRevisionInvalidationArrivingLate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("feed-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.writeFeed(Marker(name: "new"), namespace: "account", revision: 2)
        await cache.invalidateFeed(namespace: "account", revision: 2)
        await cache.writeFeed(Marker(name: "old"), namespace: "account", revision: 1)
        await cache.invalidateFeed(namespace: "account", revision: 1)
        let restored = await cache.read(Marker.self, namespace: "account", key: "feed", maxAge: 60)
        XCTAssertEqual(restored, Marker(name: "new"))
    }

    func testWriteAfterInvalidationAndSeparateAccountRemainIndependent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("feed-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.invalidateFeed(namespace: "a", revision: 10)
        await cache.writeFeed(Marker(name: "fresh-a"), namespace: "a", revision: 10)
        await cache.writeFeed(Marker(name: "fresh-b"), namespace: "b", revision: 1)
        let a = await cache.read(Marker.self, namespace: "a", key: "feed", maxAge: 60)
        let b = await cache.read(Marker.self, namespace: "b", key: "feed", maxAge: 60)
        XCTAssertEqual(a, Marker(name: "fresh-a"))
        XCTAssertEqual(b, Marker(name: "fresh-b"))
    }

    func testNamespaceClearPreservesNewFeedButRemovesStackFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("feed-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.write(Marker(name: "stack"), namespace: "account", key: "story-stack-one")
        await cache.writeFeed(Marker(name: "fresh"), namespace: "account", revision: 3)
        await cache.removeNamespace("account", feedRevision: 3)
        let feed = await cache.read(Marker.self, namespace: "account", key: "feed", maxAge: 60)
        let stack = await cache.read(Marker.self, namespace: "account", key: "story-stack-one", maxAge: 60)
        XCTAssertEqual(feed, Marker(name: "fresh"))
        XCTAssertNil(stack)
    }

    func testSelectiveStoryInvalidationRejectsDelayedWriteAndPreservesUnrelatedStory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("story-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.writeStoryStack(Marker(name: "old"), namespace: "a", key: "story-stack-one", revision: 0)
        await cache.writeStoryStack(Marker(name: "unrelated"), namespace: "a", key: "story-stack-two", revision: 0)
        await cache.invalidateStoryStack(namespace: "a", key: "story-stack-one", revision: 1)
        let accepted = await cache.writeStoryStack(Marker(name: "late-old"), namespace: "a", key: "story-stack-one", revision: 0)
        let affected = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 1, maxAge: 60)
        let unrelated = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-two", revision: 0, maxAge: 60)
        XCTAssertFalse(accepted)
        XCTAssertNil(affected)
        XCTAssertEqual(unrelated, Marker(name: "unrelated"))
    }

    func testPostInvalidationReadCannotRestoreOldDiskValueBeforeQueuedRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("story-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        // Existing persisted files have no in-memory revision on app launch.
        await cache.write(Marker(name: "launch-cache"), namespace: "a", key: "story-stack-one")
        let launch = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 0, maxAge: 60)
        XCTAssertEqual(launch, Marker(name: "launch-cache"))
        let invalidated = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 1, maxAge: 60)
        XCTAssertNil(invalidated, "A new reader must fence old bytes even if its removal task has not run yet")
        await cache.writeStoryStack(Marker(name: "replacement"), namespace: "a", key: "story-stack-one", revision: 1)
        await cache.invalidateStoryStack(namespace: "a", key: "story-stack-one", revision: 1)
        await cache.invalidateStoryStack(namespace: "a", key: "story-stack-one", revision: 0)
        let oldReader = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 0, maxAge: 60)
        let replacement = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 1, maxAge: 60)
        XCTAssertNil(oldReader)
        XCTAssertEqual(replacement, Marker(name: "replacement"))
    }

    func testFullStoryClearFencesUnknownLateKeysAndRetainsNewRevisionAndOtherAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("story-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.write(Marker(name: "persisted"), namespace: "a", key: "story-stack-old")
        await cache.writeStoryStack(Marker(name: "new"), namespace: "a", key: "story-stack-new", revision: 2)
        await cache.writeStoryStack(Marker(name: "other-account"), namespace: "b", key: "story-stack-new", revision: 0)
        await cache.writeFeed(Marker(name: "new-feed"), namespace: "a", revision: 3)
        await cache.removeNamespace("a", feedRevision: 3, storyRevision: 2)
        let accepted = await cache.writeStoryStack(Marker(name: "late-unknown"), namespace: "a", key: "story-stack-unknown", revision: 0)
        let old = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-old", revision: 2, maxAge: 60)
        let new = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-new", revision: 2, maxAge: 60)
        let other = await cache.readStoryStack(Marker.self, namespace: "b", key: "story-stack-new", revision: 0, maxAge: 60)
        let feed = await cache.read(Marker.self, namespace: "a", key: "feed", maxAge: 60)
        XCTAssertFalse(accepted)
        XCTAssertNil(old)
        XCTAssertEqual(new, Marker(name: "new"))
        XCTAssertEqual(other, Marker(name: "other-account"))
        XCTAssertEqual(feed, Marker(name: "new-feed"))
    }

    func testExpiredEntryCannotBeRevivedByAnInvalidatedWriteButFreshWriteStillWorks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("story-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.writeStoryStack(Marker(name: "old"), namespace: "a", key: "story-stack-one", revision: 0)
        let expired = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 0, maxAge: -1)
        XCTAssertNil(expired)
        await cache.invalidateStoryStack(namespace: "a", key: "story-stack-one", revision: 1)
        let oldAccepted = await cache.writeStoryStack(Marker(name: "late-old"), namespace: "a", key: "story-stack-one", revision: 0)
        let newAccepted = await cache.writeStoryStack(Marker(name: "fresh"), namespace: "a", key: "story-stack-one", revision: 1)
        let fresh = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 1, maxAge: 60)
        XCTAssertFalse(oldAccepted)
        XCTAssertTrue(newAccepted)
        XCTAssertEqual(fresh, Marker(name: "fresh"))
    }


    func testFailedReplacementDoesNotRestoreInvalidatedBytesOrBlockNextSuccessfulWrite() async throws {
        struct InvalidValue: Codable {
            enum Failure: Error { case encoding }
            func encode(to encoder: Encoder) throws { throw Failure.encoding }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("story-disk-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileResponseDiskCache(rootURL: root)
        await cache.writeStoryStack(Marker(name: "old"), namespace: "a", key: "story-stack-one", revision: 0)
        let accepted = await cache.writeStoryStack(InvalidValue(), namespace: "a", key: "story-stack-one", revision: 1)
        // The failing newer write may run before the queued invalidation task.
        let afterFailure = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 1, maxAge: 60)
        let persisted = await cache.read(Marker.self, namespace: "a", key: "story-stack-one", maxAge: 60)
        XCTAssertFalse(accepted)
        XCTAssertNil(afterFailure)
        XCTAssertNil(persisted)
        await cache.writeStoryStack(Marker(name: "fresh"), namespace: "a", key: "story-stack-one", revision: 1)
        await cache.invalidateStoryStack(namespace: "a", key: "story-stack-one", revision: 1)
        let restored = await cache.readStoryStack(Marker.self, namespace: "a", key: "story-stack-one", revision: 1, maxAge: 60)
        XCTAssertEqual(restored, Marker(name: "fresh"))
    }

}
