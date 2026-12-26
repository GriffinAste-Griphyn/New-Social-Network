import Foundation

/// Correlation uses a random installation ID, never a hardware identifier. Each
/// phase is bounded/deduplicated for cross-device delivery correlation. Image
/// readiness and per-navigation latency use a separate tracker below.
@MainActor
final class StoryDeliveryMeasurements {
    static let shared = StoryDeliveryMeasurements()
    static let installationID: String = {
        let key = "media-delivery-installation-v1"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let value = UUID().uuidString.lowercased()
        UserDefaults.standard.set(value, forKey: key)
        return value
    }()
    private var observations: [String: Date] = [:]

    func observe(storyID: String, phase: String, openedAt: Date? = nil, endpoint: String? = nil, rendition: String? = nil) {
        guard !PendingStoryUploadStore.isPendingStoryId(storyID), storyID != "my-story",
              ["feed_visible", "first_frame"].contains(phase) else { return }
        let key = storyID + ":" + phase, now = Date()
        guard observations[key].map({ now.timeIntervalSince($0) < 300 }) != true else { return }
        observations[key] = now
        if observations.count > 500 { observations = observations.filter { now.timeIntervalSince($0.value) < 300 } }
        if observations.count > 500 { observations.removeAll(); observations[key] = now }
        var event = "media_delivery_observed story=\(storyID) phase=\(phase) installation=\(Self.installationID)"
        if let endpoint { event += " endpoint=\(endpoint)" }
        if let rendition { event += " rendition=\(rendition)" }
        if let openedAt { MediaPerformance.measure(event, since: openedAt) }
        else { MediaPerformance.mark(event) }
    }
}

/// Measures decoded-image state callbacks from one story visit's navigation input.
/// These are readiness endpoints, not proof that pixels reached the display. Keep
/// each visit independent: the delivery observer's five-minute dedup is unrelated.
@MainActor
final class StoryImageReadinessMeasurements {
    private struct Navigation {
        let storyID: String
        let id: String
        let startedAt: Date
        let networkClass: String
        var phases: Set<String> = []
    }

    private var navigation: Navigation?
    private let emit: (String, Date?) -> Void
    private(set) var hasStarted = false

    init(emit: @escaping (String, Date?) -> Void = { event, startedAt in
        if let startedAt { MediaPerformance.measure(event, since: startedAt) }
        else { MediaPerformance.mark(event) }
    }) {
        self.emit = emit
    }

    func begin(storyID: String, startedAt: Date) {
        guard navigation?.storyID != storyID else { return }
        finish()
        guard !PendingStoryUploadStore.isPendingStoryId(storyID), storyID != "my-story" else { return }
        let visit = Navigation(storyID: storyID, id: UUID().uuidString.lowercased(), startedAt: startedAt, networkClass: NetworkQualityMonitor.shared.telemetryNetworkClass)
        navigation = visit
        hasStarted = true
        emit("story_open phase=image_requested \(metadata(visit))", nil)
    }

    @discardableResult
    func observe(storyID: String, stage: ProgressiveImageStage, source: String) -> Bool {
        guard stage != .none, var visit = navigation, visit.storyID == storyID else { return false }
        let usable = stage > .placeholder
        let phases = stage == .placeholder ? ["placeholder"] : stage == .full ? ["usable", "full"] : ["usable"]
        for phase in phases where visit.phases.insert(phase).inserted {
            emit("image_ready phase=\(phase) rendition=\(stage) source=\(source) \(metadata(visit))", visit.startedAt)
        }
        navigation = visit
        return usable
    }

    func finish(storyID: String? = nil) {
        guard let visit = navigation, storyID == nil || visit.storyID == storyID else { return }
        navigation = nil
        let result = visit.phases.contains("full") ? "full" : visit.phases.contains("usable") ? "usable" : visit.phases.contains("placeholder") ? "placeholder" : "unready"
        emit("story_open phase=image_finished result=\(result) \(metadata(visit))", nil)
    }

    private func metadata(_ visit: Navigation) -> String {
        "measurement=story_navigation endpoint=decoded_image_state story=\(visit.storyID) navigation=\(visit.id) network_class=\(visit.networkClass)"
    }
}
