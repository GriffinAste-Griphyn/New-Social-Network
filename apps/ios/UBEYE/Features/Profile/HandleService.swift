import Foundation
import UniformTypeIdentifiers

struct HandleEntry: Decodable, Equatable, Identifiable {
    let id: String
    let revision: Int
    var title: String
    var body: String
    var category: String
    var kind: String
    var link: String?
    let videoId: String?
    var approved: Bool

    static func draft(title: String, category: String) -> Self {
        Self(
            id: UUID().uuidString, revision: 0, title: title, body: "", category: category,
            kind: "interview", link: nil, videoId: nil, approved: false)
    }

    var isInterview: Bool { kind == "interview" }

    private var suggested: Bool {
        revision == 0 && isInterview && HandlePrompts.questions(category).contains(title)
    }

    var canRotate: Bool { suggested && body.isEmpty }

    mutating func selectCategory(_ key: String) {
        guard category != key else { return }
        if suggested { title = HandlePrompts.questions(key)[0] }
        category = key
    }

    mutating func nextQuestion() {
        let options = HandlePrompts.questions(category)
        guard canRotate, let index = options.firstIndex(of: title) else { return }
        title = options[(index + 1) % options.count]
    }

    mutating func togglePrompt() {
        guard revision == 0 else { return }
        if isInterview {
            if suggested { title = "" }
            kind = "note"
        } else if kind == "note" && title.isEmpty {
            kind = "interview"
            title = HandlePrompts.questions(category)[0]
        }
    }

    var hasNewContent: Bool {
        !body.isEmpty || (isInterview ? !suggested : !title.isEmpty)
    }

    var displayTitle: String {
        guard kind == "note", title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return title }
        let firstLine = body.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        return Self.shortTitle(String(firstLine))
    }

    static func shortTitle(_ text: String) -> String {
        guard text.utf16.count > 100 else { return text }
        var prefix = ""
        for character in text {
            guard prefix.utf16.count + character.utf16.count <= 99 else { break }
            prefix.append(character)
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    var identity: [String: Any] { ["id": id, "revision": revision] }

    var payload: [String: Any] {
        var data: [String: Any] = [
            "action": "save", "category": category, "kind": kind, "approved": approved,
            "title": displayTitle, "body": body, "previous": NSNull(),
            "link": link as Any? ?? NSNull(), "videoId": videoId as Any? ?? NSNull(),
        ]
        if revision > 0 { data["previous"] = identity }
        return data
    }

    var valid: Bool {
        let present = [displayTitle, body].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return present && displayTitle.utf16.count <= 100 && body.utf16.count <= 2000
    }
}

enum HandlePrompts {
    static func questions(_ category: String) -> [String] {
        switch category {
        case "do":
            ["What can people hire you to do?", "What are you working on right now?", "What are you learning right now?"]
        case "recommend":
            ["What’s a place you’d go back to?", "Which product do you recommend most often?",
             "Where would you send a friend for dinner, and what should they order?", "Which tool do you use every day and why?"]
        default:
            ["What do friends ask you for advice about?", "What have you learned from a recent project?",
             "What’s one thing you wish you’d learned sooner?"]
        }
    }
}

struct HandleLibrary: Decodable {
    let handle: String
    let items: [HandleEntry]
    var shared: [HandleEntry] { items.filter(\.approved) }
}

struct HandleReply: Decodable {
    struct Sentence: Decodable {
        let text: String
        let citations: [Int]
    }
    struct Source: Decodable, Identifiable {
        struct Clip: Decodable { let videoUrl: String }
        let ref: String
        var id: String { ref }
        let title: String
        let body: String
        let link: String?
        let clip: Clip?
    }
    let sources: [Source]
    let sentences: [Sentence]
    let mode: String
}

struct HandleFailure: Decodable, LocalizedError {
    let error: String
    var errorDescription: String? { error }
}

private final class HandleRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct HandleService {
    let token: String
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: HandleRedirectPolicy(), delegateQueue: nil)
    }()

    func request(data: Data, type: String) throws -> URLRequest {
        guard let cookie = HandleDestination.cookie(token: token) else {
            throw HandleFailure(error: "Sign in to continue.")
        }
        let url = HandleDestination.origin.appendingPathComponent("api/handle")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 75)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("\(cookie.name)=\(cookie.value)", forHTTPHeaderField: "Cookie")
        request.setValue(HandleDestination.origin.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await Self.session.data(for: request)
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw (try? decoder.decode(HandleFailure.self, from: data))
                ?? HandleFailure(error: "Couldn’t complete the request. Refresh your library and try again.")
        }
        return try decoder.decode(T.self, from: data)
    }

    func library(_ command: [String: Any] = ["action": "library"]) async throws -> HandleLibrary {
        try await send(request(data: JSONSerialization.data(withJSONObject: command), type: "application/json"))
    }

    func profile(_ target: AskTarget) async throws -> AskProfile {
        let command = ["action": "profile", "target": target.handle, "creatorId": target.creatorID]
        return try await send(request(data: JSONEncoder().encode(command), type: "application/json"))
    }

    func preview(handle: String, question: String) async throws -> HandleReply {
        let command = ["action": "ask", "creatorId": "self", "target": handle, "question": question]
        return try await send(request(data: JSONEncoder().encode(command), type: "application/json"))
    }

    func transcribe(_ audio: Data) async throws -> String {
        guard !audio.isEmpty, audio.count <= 4_000_000 else {
            throw HandleFailure(error: "Record a new answer under two minutes.")
        }
        struct Transcript: Decodable { let text: String }
        let result: Transcript = try await send(
            multipart(audio, mime: "audio/mp4", action: "transcribe", filename: "answer.m4a"))
        return result.text
    }

    func importDraft(_ file: HandleImport) async throws -> HandleImport.Text {
        if file.mime == "text/plain" { return try file.localText() }
        return try await send(multipart(file.data, mime: file.mime, action: "extract", filename: "source"))
    }

    private func multipart(_ content: Data, mime: String, action: String, filename: String) throws -> URLRequest {
        let boundary = UUID().uuidString
        var data = Data()
        for (name, value) in [("action", action), ("consent", "yes")] {
            data.append(
                Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        data.append(
            Data(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n"
                    .utf8))
        data.append(content)
        data.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return try request(data: data, type: "multipart/form-data; boundary=\(boundary)")
    }
}

struct HandleImport {
    struct Text: Decodable {
        let title: String
        let body: String
    }

    let name: String
    let mime: String
    let data: Data

    private static let formats = [
        "txt": "text/plain", "pdf": "application/pdf", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "png": "image/png", "webp": "image/webp", "mp3": "audio/mpeg", "m4a": "audio/mp4",
        "wav": "audio/wav", "aac": "audio/aac", "mp4": "video/mp4", "mov": "video/quicktime",
        "webm": "video/webm",
    ]
    static let types = formats.keys.compactMap { UTType(filenameExtension: $0) }

    static func open(_ url: URL) async throws -> Self {
        guard let mime = formats[url.pathExtension.lowercased()] else {
            throw HandleFailure(error: "Choose a supported document, image, audio or video file.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 4_000_001), !data.isEmpty, data.count <= 4_000_000 else {
            throw HandleFailure(error: "Choose a nonempty file up to 4 MB.")
        }
        return Self(name: url.lastPathComponent, mime: mime, data: data)
    }

    func localText() throws -> Text {
        guard let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty, !body.contains("\0"), body.utf16.count <= 2000 else {
            throw HandleFailure(error: "Choose a UTF-8 text file with 1–2,000 characters, or paste an excerpt into a note.")
        }
        return Text(title: HandleEntry.shortTitle(name), body: body)
    }
}
