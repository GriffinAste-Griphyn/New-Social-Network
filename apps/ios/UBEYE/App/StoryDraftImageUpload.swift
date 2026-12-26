import Foundation

struct StoryDraftImageUpload {
    let clientUploadId: String
    let upload: ImageUploadResponse
    let source: PreparedImageDerivativeUpload
}

typealias StoryDraftImageOwnership = StoryUploadJobOwnership

@MainActor
struct StoryDraftImageTransfer {
    let clientUploadId: String
    let account: String
    var accountScope: String? = nil
    let origin: String
    let sourceChecksum: String
    let byteSize: Int64
    let fileURL: URL
    let ownership: StoryDraftImageOwnership
    let task: Task<StoryDraftImageUpload, Error>
}
