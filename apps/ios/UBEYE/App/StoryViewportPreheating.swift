import SwiftUI

struct StoryViewportCandidate: Equatable {
    let key: String
    let storyId: String
    let group: String
    let imageURL: URL?
}

struct StoryViewportIntent: Equatable {
    let keys: [String]
    let direction: Int
    let velocityItemsPerSecond: Double
}

/// Measures intersection and sustained visibility. SwiftUI may construct offscreen
/// children eagerly; construction is deliberately not an input to this policy.
struct StoryViewportRanking {
    static let minimumDwell: TimeInterval = 0.12
    private(set) var visibleSince: [String: TimeInterval] = [:]
    private var previousFrames: [String: CGRect] = [:]
    private var previousTime: TimeInterval?
    private(set) var direction = 1
    private(set) var velocity = 0.0

    mutating func observe(frames: [String: CGRect], viewport: CGRect, now: TimeInterval) {
        let visible = frames.filter { Self.fraction($0.value, in: viewport) >= 0.35 }
        visibleSince = visibleSince.filter { visible[$0.key] != nil }
        for key in visible.keys where visibleSince[key] == nil { visibleSince[key] = now }
        if let previousTime, now > previousTime {
            let movements = visible.compactMap { key, rect -> Double? in
                guard let previous = previousFrames[key] else { return nil }
                let dx = rect.midX - previous.midX, dy = rect.midY - previous.midY
                let horizontal = abs(dx) > abs(dy)
                let distance = horizontal ? dx : dy
                guard abs(distance) > 0.5 else { return nil }
                return -Double(distance / max(1, horizontal ? rect.width : rect.height)) / (now - previousTime)
            }
            if let movement = movements.sorted(by: { abs($0) > abs($1) }).first {
                direction = movement >= 0 ? 1 : -1
                velocity = min(30, abs(movement))
            } else { velocity = 0 }
        }
        previousFrames = frames
        previousTime = now
    }

    func rank(candidates: [StoryViewportCandidate], frames: [String: CGRect], viewport: CGRect,
              now: TimeInterval, limit: Int = 3) -> StoryViewportIntent {
        let visible = candidates.filter { candidate in
            guard let since = visibleSince[candidate.key], now - since >= Self.minimumDwell,
                  let rect = frames[candidate.key] else { return false }
            return Self.fraction(rect, in: viewport) >= 0.35
        }.sorted { lhs, rhs in
            let left = frames[lhs.key]!, right = frames[rhs.key]!
            let leftFraction = Self.fraction(left, in: viewport), rightFraction = Self.fraction(right, in: viewport)
            if abs(leftFraction - rightFraction) > 0.05 { return leftFraction > rightFraction }
            let leftDistance = abs(left.midY - viewport.midY) + abs(left.midX - viewport.midX)
            let rightDistance = abs(right.midY - viewport.midY) + abs(right.midX - viewport.midX)
            return leftDistance == rightDistance ? lhs.key < rhs.key : leftDistance < rightDistance
        }
        guard limit > 0, let first = visible.first else {
            return StoryViewportIntent(keys: [], direction: direction, velocityItemsPerSecond: velocity)
        }
        var keys = visible.map(\.key)
        // One directional neighbor may follow the actually visible candidates.
        let group = candidates.filter { $0.group == first.group }
        if let index = group.firstIndex(where: { $0.key == first.key }) {
            let next = index + direction
            if group.indices.contains(next), !keys.contains(group[next].key) { keys.append(group[next].key) }
        }
        return StoryViewportIntent(keys: Array(keys.prefix(velocity >= 4 ? 1 : limit)),
                                   direction: direction, velocityItemsPerSecond: velocity)
    }

    static func fraction(_ rect: CGRect, in viewport: CGRect) -> Double {
        guard rect.width > 0, rect.height > 0, !viewport.isEmpty else { return 0 }
        let intersection = rect.intersection(viewport)
        guard !intersection.isNull else { return 0 }
        return Double(intersection.width * intersection.height / (rect.width * rect.height))
    }
}

/// Image visibility is immediate; the longer dwell rule is only for speculative
/// story preparation. Keep hidden leases suspended so scrolling can promote the
/// same transfer without discarding cached pixels or waiting another 120 ms.
enum StoryViewportImagePriorityPolicy {
    static func purposes(frames: [String: CGRect], viewport: CGRect,
                         predictedKeys: Set<String>, enabled: Bool) -> [String: MediaImageRequestPurpose] {
        guard enabled else { return [:] }
        return frames.reduce(into: [:]) { result, entry in
            if StoryViewportRanking.fraction(entry.value, in: viewport) > 0 {
                result[entry.key] = .visible
            } else {
                result[entry.key] = predictedKeys.contains(entry.key) ? .next : .deferred
            }
        }
    }
}

private struct StoryViewportImagePurposesKey: EnvironmentKey {
    static let defaultValue: [String: MediaImageRequestPurpose]? = nil
}

extension EnvironmentValues {
    var storyViewportImagePurposes: [String: MediaImageRequestPurpose]? {
        get { self[StoryViewportImagePurposesKey.self] }
        set { self[StoryViewportImagePurposesKey.self] = newValue }
    }
}

private struct StoryViewportFrames: Equatable {
    var frames: [String: CGRect] = [:]
    var viewport: CGRect = .zero
}
private struct StoryViewportPreference: PreferenceKey {
    static var defaultValue = StoryViewportFrames()
    static func reduce(value: inout StoryViewportFrames, nextValue: () -> StoryViewportFrames) {
        let next = nextValue()
        value.frames.merge(next.frames, uniquingKeysWith: { _, new in new })
        if !next.viewport.isEmpty { value.viewport = next.viewport }
    }
}

private struct StoryViewportPreheatingModifier: ViewModifier {
    let enabled: Bool
    let candidates: [StoryViewportCandidate]
    let onIntent: (UUID, [StoryViewportCandidate], Int, Double) -> Void
    let onDeactivate: (UUID) -> Void
    @State private var owner = UUID()
    @State private var hasActiveIntent = false
    @State private var isAppeared = false
    @State private var ranking = StoryViewportRanking()
    @State private var sample = StoryViewportFrames()
    @State private var dwellTask: Task<Void, Never>?
    @State private var generation = 0
    @State private var lastCandidates: [StoryViewportCandidate] = []
    @State private var lastDirection = 1
    @State private var lastFast = false

    func body(content: Content) -> some View {
        content.environment(\.storyViewportImagePurposes,
            StoryViewportImagePriorityPolicy.purposes(frames: sample.frames, viewport: sample.viewport,
                predictedKeys: Set(lastCandidates.map(\.key)), enabled: enabled && isAppeared))
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: StoryViewportPreference.self,
                    value: StoryViewportFrames(viewport: geometry.frame(in: .global)))
            }
        }
        .onAppear {
            isAppeared = true
            update()
        }
        .onPreferenceChange(StoryViewportPreference.self) { next in
            sample = next
            update()
        }
        .onChange(of: enabled) { _, _ in update() }
        .onChange(of: candidates) { _, _ in update() }
        .onDisappear {
            isAppeared = false
            generation += 1
            dwellTask?.cancel()
            deactivate()
        }
    }

    private func update() {
        generation += 1
        dwellTask?.cancel()
        guard enabled, isAppeared else {
            deactivate()
            return
        }
        ranking.observe(frames: sample.frames, viewport: sample.viewport, now: Date.timeIntervalSinceReferenceDate)
        emit()
        let current = generation
        dwellTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(130))
            guard !Task.isCancelled, generation == current else { return }
            emit()
        }
    }

    private func deactivate() {
        ranking = StoryViewportRanking()
        lastCandidates = []
        lastDirection = 1
        lastFast = false
        guard hasActiveIntent else { return }
        hasActiveIntent = false
        // A hidden tab may keep receiving layout/feed updates. Release only its
        // own intent once; the shared engine checks ownership before clearing.
        onDeactivate(owner)
    }

    private func emit() {
        let intent = ranking.rank(candidates: candidates, frames: sample.frames,
            viewport: sample.viewport, now: Date.timeIntervalSinceReferenceDate)
        let fast = intent.velocityItemsPerSecond >= 4
        let selected = intent.keys.compactMap { key in candidates.first { $0.key == key } }
        guard selected != lastCandidates || intent.direction != lastDirection || fast != lastFast else { return }
        lastCandidates = selected
        lastDirection = intent.direction
        lastFast = fast
        hasActiveIntent = true
        for candidate in selected where ranking.visibleSince[candidate.key] != nil {
            StoryDeliveryMeasurements.shared.observe(storyID: candidate.storyId, phase: "feed_visible")
        }
        onIntent(owner, selected, intent.direction, intent.velocityItemsPerSecond)
    }
}

extension View {
    func storyViewportCandidate(_ key: String) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: StoryViewportPreference.self,
                    value: StoryViewportFrames(frames: [key: geometry.frame(in: .global)]))
            }
        }
    }

    func storyViewportPreheating(enabled: Bool, candidates: [StoryViewportCandidate],
        onIntent: @escaping (UUID, [StoryViewportCandidate], Int, Double) -> Void,
        onDeactivate: @escaping (UUID) -> Void) -> some View {
        modifier(StoryViewportPreheatingModifier(enabled: enabled, candidates: candidates,
            onIntent: onIntent, onDeactivate: onDeactivate))
    }
}

struct StoryTouchPreparationLease: Equatable {
    let id = UUID()
    let storyId: String
    let session: String
    let expiresAt: Date

    init(storyId: String, session: String, now: Date = Date()) {
        self.storyId = storyId
        self.session = session
        expiresAt = now.addingTimeInterval(0.7)
    }

    func matches(storyId: String, session: String, now: Date = Date()) -> Bool {
        self.storyId == storyId && self.session == session && now < expiresAt
    }

    static func isAllowed(connected: Bool, viewerActive: Bool, resourceMode: UBEYEAdaptiveMode) -> Bool {
        connected && !viewerActive && resourceMode != .critical
    }
}
