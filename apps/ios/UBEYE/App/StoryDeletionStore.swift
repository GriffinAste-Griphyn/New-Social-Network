import Combine
import SwiftUI
import UIKit

/// Account-scoped intent outlives the viewer. Undo is only legal before sending.
@MainActor
final class StoryDeletionStore: ObservableObject {
    enum Phase: String, Codable { case undoable, sending, committed, failed }
    struct Entry: Codable, Identifiable {
        let id: String
        let deadline: Date
        var phase: Phase
    }

    @Published private(set) var revision = 0
    private(set) var entries: [Entry] = []
    private weak var api: APIClient?
    private let defaults: UserDefaults
    private let undoInterval: TimeInterval
    private let deleteRequest: ((String) async throws -> Void)?
    private var scope: String?
    private var sessionIdentity: String?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var backgroundTasks: [String: UIBackgroundTaskIdentifier] = [:]

    init(api: APIClient, defaults: UserDefaults = .standard, undoInterval: TimeInterval = 4.5,
         deleteRequest: ((String) async throws -> Void)? = nil) {
        self.api = api
        self.defaults = defaults
        self.undoInterval = undoInterval
        self.deleteRequest = deleteRequest
    }

    var hiddenIDs: Set<String> { Set(entries.filter { $0.phase != .failed }.map(\.id)) }
    var undoableEntry: Entry? { entries.last { $0.phase == .undoable && $0.deadline > Date() } }
    var failedEntry: Entry? { entries.last { $0.phase == .failed } }

    func activate() {
        guard let api else { return }
        let nextScope = api.accountScope
        guard scope != nextScope || sessionIdentity != api.feedSessionIdentity else { return }
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        for id in Array(backgroundTasks.keys) { endBackgroundTask(id) }
        scope = nextScope
        sessionIdentity = api.feedSessionIdentity
        entries = []
        if let key = persistenceKey, let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            // Stories expire after 24h; retain successful tombstones for 48h.
            entries = saved.filter { $0.phase != .committed || $0.deadline > Date().addingTimeInterval(-172_800) }
        }
        changed()
        resume()
    }

    func resume() {
        for entry in entries where entry.phase == .undoable || entry.phase == .sending {
            schedule(entry)
        }
    }

    @discardableResult
    func begin(_ id: String) -> Bool {
        activate()
        guard scope != nil, !PendingStoryUploadStore.isPendingStoryId(id), !hiddenIDs.contains(id) else { return false }
        entries.removeAll { $0.id == id }
        let entry = Entry(id: id, deadline: Date().addingTimeInterval(undoInterval), phase: .undoable)
        entries.append(entry)
        changed()
        schedule(entry)
        MediaPerformance.mark("undo_action kind=story_delete phase=offered")
        return true
    }

    @discardableResult
    func undo(_ id: String) -> Bool {
        guard let entry = entries.first(where: { $0.id == id }),
              entry.phase == .undoable, entry.deadline > Date() else { return false }
        tasks.removeValue(forKey: id)?.cancel()
        endBackgroundTask(id)
        entries.removeAll { $0.id == id }
        changed()
        UBEYEFeedback.success()
        MediaPerformance.mark("undo_action kind=story_delete phase=undone")
        return true
    }

    func retry(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.phase == .failed }) else { return }
        entries[index].phase = .sending
        changed()
        schedule(entries[index])
    }

    func dismissFailure(_ id: String) {
        entries.removeAll { $0.id == id && $0.phase == .failed }
        changed()
    }

    private var persistenceKey: String? { scope.map { "ubeye.story-deletions.v1.\($0)" } }

    private func changed() {
        if let key = persistenceKey, let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
        revision &+= 1
    }

    private func schedule(_ entry: Entry) {
        guard tasks[entry.id] == nil, let api, let scope else { return }
        let identity = api.feedSessionIdentity
        backgroundTasks[entry.id] = UIApplication.shared.beginBackgroundTask(withName: "Delete story") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask(entry.id) }
        }
        tasks[entry.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            if entry.phase == .undoable {
                let delay = max(0, entry.deadline.timeIntervalSinceNow)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, self.scope == scope, api.feedSessionIdentity == identity,
                  let index = entries.firstIndex(where: { $0.id == entry.id && $0.phase != .failed && $0.phase != .committed }) else { return }
            // Publish and persist this boundary BEFORE the first network suspension.
            entries[index].phase = .sending
            changed()
            do {
                if let deleteRequest { try await deleteRequest(entry.id) }
                else { let _: BasicOkResponse = try await api.deleteEmpty("/api/mobile/stories/\(entry.id)") }
                guard self.scope == scope, api.feedSessionIdentity == identity, !Task.isCancelled else { return }
                finish(entry.id, success: true)
                api.invalidateStoryStacks()
                api.invalidateMobileFeedCache()
                NotificationCenter.default.post(name: .storyDidDelete, object: entry.id)
            } catch {
                guard self.scope == scope, api.feedSessionIdentity == identity, !Task.isCancelled else { return }
                finish(entry.id, success: false)
                UBEYEFeedback.error()
            }
        }
    }

    private func finish(_ id: String, success: Bool) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].phase = success ? .committed : .failed }
        tasks.removeValue(forKey: id)
        endBackgroundTask(id)
        changed()
        MediaPerformance.mark("undo_action kind=story_delete phase=\(success ? "committed" : "failed")")
    }

    private func endBackgroundTask(_ id: String) {
        if let task = backgroundTasks.removeValue(forKey: id), task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }

    func filtering(_ stack: StoryStack) -> StoryStack {
        let hidden = hiddenIDs
        guard stack.items.contains(where: { hidden.contains($0.id) }) else { return stack }
        return StoryStack(id: stack.id, creatorId: stack.creatorId, creator: stack.creator,
                          handle: stack.handle, avatarUrl: stack.avatarUrl,
                          items: stack.items.filter { !hidden.contains($0.id) })
    }

    func filtering(_ feed: MobileFeedResponse) -> MobileFeedResponse {
        let hidden = hiddenIDs
        guard !hidden.isEmpty else { return feed }
        let myStory = feed.myStory.removingStories(ids: hidden)
        return MobileFeedResponse(ok: feed.ok, session: feed.session, followingProfiles: feed.followingProfiles,
            followingStories: feed.followingStories.filter { !hidden.contains($0.id) },
            followingTimelineStories: feed.followingTimelineStories?.filter { !hidden.contains($0.id) },
            nextCursor: feed.nextCursor,
            discoverTiles: feed.discoverTiles.filter { !hidden.contains($0.id) && !hidden.contains($0.activeStoryId ?? "") },
            initialStoryStacks: feed.initialStoryStacks?.mapValues { StoryStackResponse(ok: $0.ok, story: filtering($0.story)) },
            suggestedAccounts: feed.suggestedAccounts, myStory: myStory,
            initialPlaybackDescriptors: feed.initialPlaybackDescriptors?.filter { !hidden.contains($0.stackId) && !hidden.contains($0.item.id) })
    }
}

struct StoryDeletionNotice: View {
    @EnvironmentObject private var deletions: StoryDeletionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let failed = deletions.failedEntry {
                notice("Couldn’t delete story.", icon: "exclamationmark.circle") {
                    Button("Retry") { deletions.retry(failed.id) }
                    Button { deletions.dismissFailure(failed.id) } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Dismiss deletion error")
                }
            }
            if let entry = deletions.undoableEntry {
                notice("Story removed", icon: "trash") {
                    Button("Undo") { deletions.undo(entry.id) }
                        .accessibilityIdentifier("story-delete-undo")
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: deletions.revision)
    }

    private func notice<Actions: View>(_ title: String, icon: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
            Text(title).font(UBEYETypography.body)
            Spacer(minLength: 4)
            actions().font(UBEYETypography.button).foregroundStyle(Color.ubeyeYellow)
                .buttonStyle(.plain).frame(minHeight: 44)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(Color.black.opacity(0.96), in: Capsule())
        .accessibilityElement(children: .contain)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}
