import Foundation

/// All manifest writes share one queue so a delayed progress checkpoint can never
/// overwrite a newer completion/removal. Durable ownership transitions still wait
/// for their write before permitting a transfer or deleting the previous source.
final class StoryUploadManifestWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ubeye.upload-manifest", qos: .utility)

    @discardableResult
    func write(_ manifest: PendingStoryUploadManifest, to url: URL, wait: Bool) -> Bool {
        let operation = {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(manifest)
                try data.write(to: url, options: .atomic)
                return true
            } catch {
                MediaPerformance.mark("pending_story_upload_persist_failed")
                return false
            }
        }
        if wait { return queue.sync(execute: operation) }
        queue.async { _ = operation() }
        return true // Queued checkpoint; not a durability acknowledgement.
    }
}


/// Serial actor ownership keeps receipt append/take atomic without filesystem work
/// on the main actor. A failed consume retains the receipt for a later attempt.
actor StoryUploadReceiptStore {
    func append(_ response: StoryUploadResponse, ownerScope: String, to url: URL) -> Bool {
        var receipts = read(url)
        receipts.removeAll { $0.response.storyId == response.storyId && $0.ownerScope == ownerScope }
        receipts.append(RecoveredStoryUploadReceipt(response: response, completedAt: Date(), ownerScope: ownerScope))
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(receipts.suffix(48))).write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    func take(from url: URL, ownerScope: String) -> [StoryUploadResponse] {
        let receipts = read(url)
        let owned = receipts.filter { $0.ownerScope == ownerScope }
        guard !owned.isEmpty else { return [] }
        let retained = receipts.filter { $0.ownerScope != ownerScope }
        do {
            if retained.isEmpty { try FileManager.default.removeItem(at: url) }
            else { try JSONEncoder().encode(retained).write(to: url, options: .atomic) }
            return owned.map(\.response)
        } catch { return [] }
    }

    private func read(_ url: URL) -> [RecoveredStoryUploadReceipt] {
        guard let data = try? Data(contentsOf: url),
              let receipts = try? JSONDecoder().decode([RecoveredStoryUploadReceipt].self, from: data) else { return [] }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        return receipts.filter { $0.completedAt >= cutoff }
    }
}

/// Called only by the restoration worker. Missing manifests are an empty queue;
/// unreadable/corrupt manifests stay untouched instead of being replaced by an
/// empty launch snapshot. Legacy migration and filesystem checks also run here.
enum StoryUploadManifestLoader {
    static func load(_ url: URL) -> PendingStoryUploadManifest? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch {
            let error = error as NSError
            return error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
                ? PendingStoryUploadManifest(uploads: [], batches: [:]) : nil
        }
        let decoded: [PendingStoryUpload]
        var batches: [String: StoryUploadBatchProgress]
        if let manifest = try? JSONDecoder().decode(PendingStoryUploadManifest.self, from: data) {
            decoded = manifest.uploads
            batches = manifest.batches
        } else if let legacy = try? JSONDecoder().decode([PendingStoryUpload].self, from: data) {
            decoded = legacy
            batches = [:]
            for upload in legacy {
                guard let batchId = upload.batchId else { continue }
                if batches[batchId] == nil {
                    batches[batchId] = StoryUploadBatchProgress(id: batchId,
                        totalCount: upload.batchCount ?? 1, createdAt: upload.createdAt)
                }
                batches[batchId]?.register(upload.id, progress: upload.displayProgress)
            }
        } else { return nil }
        for id in Array(batches.keys) { batches[id]?.preparationFinished = true }
        let uploads = decoded.compactMap { upload -> PendingStoryUpload? in
            guard FileManager.default.fileExists(atPath: upload.mediaFileURL.path) else {
                if let batchId = upload.batchId { batches[batchId]?.remove(upload.id) }
                return nil
            }
            var restored = upload
            restored.ownerScope = upload.ownerScope ?? upload.imageUploadAccountScope
            if restored.state != .failed && restored.state != .paused {
                restored.state = .recovering
                restored.errorMessage = nil
                restored.updatedAt = Date()
                MediaPerformance.mark("background_upload_resume id=\(restored.id) pipeline=\(restored.pipeline.rawValue) prepared=\(restored.preparedVideoUpload != nil)")
            }
            return restored
        }
        for id in Array(batches.keys) where batches[id]?.ownerScope == nil {
            let owned = uploads.filter { $0.batchId == id }
            let scopes = Set(owned.compactMap(\.ownerScope))
            if scopes.count == 1, owned.allSatisfy({ $0.ownerScope != nil }) {
                batches[id]?.ownerScope = scopes.first
            }
        }
        return PendingStoryUploadManifest(uploads: uploads, batches: batches)
    }
}
