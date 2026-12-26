import XCTest
@testable import UBEYE

@MainActor
final class StoryImageReadinessTests: XCTestCase {
    func testPlaceholderNeverCountsAsUsableAndFullKeepsOriginalNavigationStart() {
        var events: [(String, Date?)] = []
        let measurements = StoryImageReadinessMeasurements { events.append(($0, $1)) }
        let start = Date(timeIntervalSince1970: 100)
        measurements.begin(storyID: "image-a", startedAt: start)
        XCTAssertFalse(measurements.observe(storyID: "image-a", stage: .placeholder, source: "loader_callback"))
        XCTAssertEqual(phases(events), ["image_requested", "placeholder"])
        XCTAssertTrue(measurements.observe(storyID: "image-a", stage: .thumbnail, source: "loader_callback"))
        // Hydration and repeated callbacks must not reset the tap-time origin.
        measurements.begin(storyID: "image-a", startedAt: start.addingTimeInterval(10))
        measurements.observe(storyID: "image-a", stage: .medium, source: "loader_callback")
        measurements.observe(storyID: "image-a", stage: .full, source: "loader_callback")
        measurements.observe(storyID: "image-a", stage: .full, source: "loader_callback")
        XCTAssertEqual(phases(events), ["image_requested", "placeholder", "usable", "full"])
        XCTAssertTrue(events.dropFirst().allSatisfy { $0.1 == start })
        XCTAssertTrue(events.allSatisfy { $0.0.contains("endpoint=decoded_image_state") })
    }

    func testCachedFullImageHasUsableAndFullReadinessForEveryVisit() {
        var events: [(String, Date?)] = []
        let measurements = StoryImageReadinessMeasurements { events.append(($0, $1)) }
        let first = Date(timeIntervalSince1970: 100), reopened = first.addingTimeInterval(1)
        measurements.begin(storyID: "same-image", startedAt: first)
        measurements.observe(storyID: "same-image", stage: .full, source: "cache_at_activation")
        measurements.finish()
        measurements.begin(storyID: "same-image", startedAt: reopened)
        measurements.observe(storyID: "same-image", stage: .full, source: "cache_at_activation")
        XCTAssertEqual(phases(events), ["image_requested", "usable", "full", "image_finished", "image_requested", "usable", "full"])
        let starts = events.filter { $0.0.contains("phase=image_requested") }
        let ids = starts.compactMap { MediaPerformance.parsedEventForTesting($0.0)?.metadata["navigation"] }
        XCTAssertEqual(Set(ids).count, 2, "Immediate reopening must not share delivery-correlation dedup")
        XCTAssertEqual(events.last?.1, reopened)
    }

    func testNavigationEndsUnreadyAndRejectsLateCallbacksFromPreviousImage() {
        var events: [(String, Date?)] = []
        let measurements = StoryImageReadinessMeasurements { events.append(($0, $1)) }
        measurements.begin(storyID: "first", startedAt: Date())
        measurements.begin(storyID: "second", startedAt: Date())
        XCTAssertTrue(events[1].0.contains("result=unready"))
        XCTAssertFalse(measurements.observe(storyID: "first", stage: .full, source: "loader_callback"))
        measurements.finish(storyID: "first")
        XCTAssertEqual(events.count, 3, "A disappearing old buffered view cannot finish the active visit")
        measurements.observe(storyID: "second", stage: .placeholder, source: "loader_callback")
        measurements.finish()
        XCTAssertTrue(events.last!.0.contains("result=placeholder"))
    }

    func testMediumIsUsableAndNeverFalselyReportsFullQuality() {
        var events: [(String, Date?)] = []
        let measurements = StoryImageReadinessMeasurements { events.append(($0, $1)) }
        measurements.begin(storyID: "medium", startedAt: Date())
        XCTAssertTrue(measurements.observe(storyID: "medium", stage: .medium, source: "loader_callback"))
        measurements.finish()
        XCTAssertEqual(phases(events), ["image_requested", "usable", "image_finished"])
        XCTAssertTrue(events[1].0.contains("rendition=medium"))
        XCTAssertTrue(events.last!.0.contains("result=usable"))
    }

    private func phases(_ events: [(String, Date?)]) -> [String] {
        events.compactMap { MediaPerformance.parsedEventForTesting($0.0)?.metadata["phase"] }
    }
}
