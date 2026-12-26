import Foundation

private struct DiskCacheEnvelope<Value: Codable>: Codable {
    let cachedAt: Date
    let value: Value
}


actor MobileResponseDiskCache {
    static let shared = MobileResponseDiskCache()
    private let rootURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let fileManager = FileManager.default
    private struct FeedRevision {
        var minimum: UInt64 = 0
        var stored: UInt64?
    }
    private var feedRevisions: [String: FeedRevision] = [:]
    private var storyNamespaceMinimums: [String: UInt64] = [:]
    private var storyRevisions: [String: [String: FeedRevision]] = [:]

    init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UBEYE", isDirectory: true)
            .appendingPathComponent("response-cache", isDirectory: true)

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func read<Value: Codable>(
        _ type: Value.Type,
        namespace: String,
        key: String,
        maxAge: TimeInterval,
        allowExpired: Bool = false
    ) -> Value? {
        let url = fileURL(namespace: namespace, key: key)

        do {
            let data = try Data(contentsOf: url)
            let envelope = try decoder.decode(DiskCacheEnvelope<Value>.self, from: data)
            guard allowExpired || Date().timeIntervalSince(envelope.cachedAt) <= maxAge else {
                try? fileManager.removeItem(at: url)
                return nil
            }
            return envelope.value
        } catch {
            return nil
        }
    }

    @discardableResult
    func write<Value: Codable>(_ value: Value, namespace: String, key: String) -> Bool {
        let url = fileURL(namespace: namespace, key: key)

        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(DiskCacheEnvelope(cachedAt: Date(), value: value))
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            MediaPerformance.mark("media_disk_cache_write_failed key=\(key)")
            return false
        }
    }

    /// Actor queues may reorder callers. Fence writes and removals by the
    /// originating main-actor revision, rather than relying on enqueue order.
    func writeFeed<Value: Codable>(_ value: Value, namespace: String, revision: UInt64) {
        var state = feedRevisions[namespace] ?? FeedRevision()
        guard revision >= state.minimum else { return }
        state.minimum = revision
        if write(value, namespace: namespace, key: "feed") { state.stored = revision }
        feedRevisions[namespace] = state
    }

    func invalidateFeed(namespace: String, revision: UInt64) {
        var state = feedRevisions[namespace] ?? FeedRevision()
        guard revision >= state.minimum else { return }
        state.minimum = revision
        // A new snapshot can reach this actor before its earlier invalidation.
        // Preserve a successfully written snapshot from that same revision.
        if state.stored == nil || state.stored! < revision {
            remove(namespace: namespace, key: "feed")
            state.stored = nil
        }
        feedRevisions[namespace] = state
    }

    func readStoryStack<Value: Codable>(_ type: Value.Type, namespace: String, key: String,
                                       revision: UInt64, maxAge: TimeInterval) -> Value? {
        let cacheKey = sanitized(key)
        let minimum = max(storyNamespaceMinimums[namespace] ?? 0,
                          storyRevisions[namespace]?[cacheKey]?.minimum ?? 0)
        guard revision >= minimum else { return nil }
        // A post-invalidation read may overtake its queued removal. Apply its
        // revision before reading, while revision zero preserves launch caches.
        if revision > minimum { invalidateStoryStack(namespace: namespace, key: key, revision: revision) }
        return read(type, namespace: namespace, key: key, maxAge: maxAge)
    }

    @discardableResult
    func writeStoryStack<Value: Codable>(_ value: Value, namespace: String, key: String,
                                        revision: UInt64) -> Bool {
        let cacheKey = sanitized(key)
        var state = storyRevisions[namespace]?[cacheKey] ?? FeedRevision()
        guard revision >= max(state.minimum, storyNamespaceMinimums[namespace] ?? 0) else { return false }
        state.minimum = revision
        let stored = write(value, namespace: namespace, key: key)
        if stored {
            state.stored = revision
        } else if state.stored == nil || state.stored! < revision {
            // A failed replacement must not leave older bytes readable under
            // the new invalidation epoch, including after the next app launch.
            remove(namespace: namespace, key: key)
            state.stored = nil
        }
        storyRevisions[namespace, default: [:]][cacheKey] = state
        return stored
    }

    func invalidateStoryStack(namespace: String, key: String, revision: UInt64) {
        let cacheKey = sanitized(key)
        var state = storyRevisions[namespace]?[cacheKey] ?? FeedRevision()
        guard revision >= max(state.minimum, storyNamespaceMinimums[namespace] ?? 0) else { return }
        state.minimum = revision
        if state.stored == nil || state.stored! < revision {
            remove(namespace: namespace, key: key)
            state.stored = nil
        }
        storyRevisions[namespace, default: [:]][cacheKey] = state
    }

    func invalidateStoryStacks(namespace: String, revision: UInt64) {
        guard revision >= (storyNamespaceMinimums[namespace] ?? 0) else { return }
        storyNamespaceMinimums[namespace] = revision
        let directory = rootURL.appendingPathComponent(sanitized(namespace), isDirectory: true)
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("story-stack-") {
            let key = file.deletingPathExtension().lastPathComponent
            // A replacement write can arrive before the earlier namespace clear.
            if (storyRevisions[namespace]?[key]?.stored ?? 0) < revision {
                try? fileManager.removeItem(at: file)
            }
        }
        for key in storyRevisions[namespace].map({ Array($0.keys) }) ?? [] {
            guard var state = storyRevisions[namespace]?[key] else { continue }
            state.minimum = max(state.minimum, revision)
            if let stored = state.stored, stored < revision { state.stored = nil }
            storyRevisions[namespace]?[key] = state
        }
    }

    func remove(namespace: String, key: String) {
        try? fileManager.removeItem(at: fileURL(namespace: namespace, key: key))
    }

    func removeNamespace(_ namespace: String, feedRevision: UInt64? = nil, storyRevision: UInt64? = nil) {
        let directory = rootURL.appendingPathComponent(sanitized(namespace), isDirectory: true)
        guard let feedRevision else {
            try? fileManager.removeItem(at: directory)
            return
        }
        invalidateFeed(namespace: namespace, revision: feedRevision)
        if let storyRevision {
            invalidateStoryStacks(namespace: namespace, revision: storyRevision)
            return
        }
        // Feed removal was versioned above; clearing stacks must not erase a
        // replacement feed that arrived before this namespace invalidation.
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != "feed.json" { try? fileManager.removeItem(at: file) }
    }

    private func fileURL(namespace: String, key: String) -> URL {
        rootURL
            .appendingPathComponent(sanitized(namespace), isDirectory: true)
            .appendingPathComponent("\(sanitized(key)).json", isDirectory: false)
    }

    private func sanitized(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : "-"
        }
        .joined()
    }
}

