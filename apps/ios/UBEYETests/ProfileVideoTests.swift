import SwiftUI
import XCTest
@testable import UBEYE

@MainActor
final class ProfileVideoTests: XCTestCase {
    func testDiscoverLoadsTheSelectedCreatorsGridEvenWithAnActiveStory() async throws {
        let creator = DiscoverCreator(id: "other", name: "Griffin", handle: "graf", imageUrl: nil,
                                      activeStoryId: "active-story", isFollowing: false)
        try await render(DiscoverCreatorProfileView(creator: creator, isFollowing: false, onFollow: { true }),
                         expectedQuery: "creatorId=other")
    }

    func testMyPublicProfileUsesTheSignedInAccount() async throws {
        let owner = MobileAccount(email: "owner@example.invalid", displayName: "Griffin",
                                  handle: "graf", avatarUrl: nil, mobileToken: "fixture")
        try await render(DiscoverCreatorProfileView(owner: owner, hasActiveStory: false), expectedQuery: nil)
    }

    private func render(_ view: some View, expectedQuery: String?) async throws {
        let loaded = expectation(description: "Requested profile videos")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProfileVideoFixture.self]
        let session = URLSession(configuration: configuration)
        let api = APIClient(session: session)
        api.authToken = "fixture"
        ProfileVideoFixture.onRequest = { request in
            XCTAssertEqual(request.url?.path, "/api/mobile/profile-videos")
            XCTAssertEqual(request.url?.query, expectedQuery)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            loaded.fulfill()
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: view.environmentObject(api))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
            session.invalidateAndCancel()
            ProfileVideoFixture.onRequest = nil
        }
        host.view.layoutIfNeeded()
        await fulfillment(of: [loaded], timeout: 5)
        try await Task.sleep(for: .milliseconds(500))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let snapshot = XCTAttachment(image: image)
        snapshot.name = expectedQuery == nil ? "My public profile" : "Discover profile"
        snapshot.lifetime = .keepAlways
        add(snapshot)
    }
}

private final class ProfileVideoFixture: URLProtocol, @unchecked Sendable {
    static var onRequest: ((URLRequest) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.onRequest?(request)
        let colors: [UIColor] = [.systemIndigo, .systemTeal, .systemOrange, .systemCyan, .systemPurple, .systemGray]
        let urls = colors.enumerated().map { index, color in
            let size = CGSize(width: 30, height: 40)
            let data = UIGraphicsImageRenderer(size: size).pngData { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            return ["id": String(index), "thumbnailUrl": "data:image/png;base64," + data.base64EncodedString(),
                    "videoUrl": "https://video.invalid/\(index).mp4"]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["videos": urls])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class HandleDestinationTests: XCTestCase {
    @MainActor
    func testRecentAskCreatorsAreBoundedAndAccountScoped() throws {
        let api = APIClient()
        let viewer = UUID().uuidString
        api.accountIdentifier = viewer
        api.authToken = "test.invalid"
        let scope = try XCTUnwrap(api.accountScope)
        defer { UserDefaults.standard.removeObject(forKey: "ubeye.ask.ids.\(scope)") }
        for handle in ["first", "second", "third", "second"] {
            api.rememberAskCreator(handle)
        }
        XCTAssertEqual(api.recentAskCreatorIDs, ["second", "third"])
        api.accountIdentifier = UUID().uuidString
        XCTAssertEqual(api.recentAskCreatorIDs, [])
        api.accountIdentifier = viewer
        api.authToken = nil
        XCTAssertEqual(api.recentAskCreatorIDs, [])
        api.authToken = "renewed.invalid"
        XCTAssertEqual(api.recentAskCreatorIDs, ["second", "third"])
    }

    func testSelectedAccountAndHandleMustBothMatch() {
        let id = UUID().uuidString
        let target = AskTarget(handle: "test", creatorID: id)
        XCTAssertTrue(target.matches(handle: "test", creatorID: id, isOwner: false))
        XCTAssertFalse(target.matches(handle: "test", creatorID: "another", isOwner: false))
        XCTAssertFalse(target.matches(handle: "renamed", creatorID: id, isOwner: false))
        XCTAssertFalse(AskTarget(handle: "test", creatorID: "self").matches(handle: "test", creatorID: id, isOwner: false))
        let url = HandleDestination.url(asking: target)
        XCTAssertEqual(url.absoluteString, "https://www.ubeye.ai/handle?app=1&ask=test&creator=\(id)")
    }

    func testWorkspaceHasIsolatedCredential() throws {
        let cookie = try XCTUnwrap(HandleDestination.cookie(token: "test-id.fixture_abc"))
        XCTAssertTrue(cookie.isSecure && cookie.isHTTPOnly)
        XCTAssertEqual(cookie.path, "/api/handle")
        XCTAssertEqual(cookie.domain, "www.ubeye.ai")
        XCTAssertNil(HandleDestination.cookie(token: "bad; Domain=elsewhere"))
    }
    func testOnlyWorkspaceNavigationAllowed() {
        XCTAssertTrue(HandleDestination.permits(HandleDestination.url(asking: AskTarget(handle: "griffin", creatorID: "self"))))
        for value in ["https://other.example/handle","https://www.ubeye.ai/","http://www.ubeye.ai/handle","https://www.ubeye.ai:88/handle"] {
            XCTAssertFalse(HandleDestination.permits(URL(string: value)!))
        }
    }
}

extension HandleDestinationTests {
    func testNativeLibraryRequestIsScopedAndDoesNotUseSessionCookies() throws {
        let service = HandleService(token: "test-only.fixture")
        let request = try service.request(data: Data(), type: "application/json")
        XCTAssertEqual(request.url?.absoluteString, "https://www.ubeye.ai/api/handle")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://www.ubeye.ai")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "ubeye_handle_mobile=test-only.fixture")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertThrowsError(try HandleService(token: "bad;extra=x").request(data: Data(), type: "application/json"))
    }

    func testDraftPayloadAndLimits() throws {
        var note = HandleEntry.draft(title: "What do you do?", category: "do")
        XCTAssertFalse(note.valid)
        note.body = String(repeating: "😀", count: 1000)
        XCTAssertTrue(note.valid)
        let data = try JSONSerialization.data(withJSONObject: note.payload)
        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
        XCTAssertEqual(command["approved"] as? Bool,false)
        for field in ["link","previous","videoId"] { XCTAssertTrue(command[field] is NSNull) }
        XCTAssertEqual(command.count, 9)
        note.body.append("a")
        XCTAssertFalse(note.valid)
    }

    func testSharedLibraryExcludesDraftsAndEditsKeepSourceRevision() throws {
        let json = """
        {"handle":"test","items":[
          {"id":"a","revision":12,"category":"know","kind":"link","body":"My site","link":"https://example.org","title":"Site","approved":true},
          {"id":"b","revision":1,"category":"do","kind":"note","body":"Draft","title":"A draft","approved":false}
        ]}
        """
        let library = try JSONDecoder().decode(HandleLibrary.self,from: Data(json.utf8))
        XCTAssertEqual(library.shared.map(\.id), ["a"])
        let payload = try XCTUnwrap(library.shared.first?.payload)
        let previous = try XCTUnwrap(payload["previous"] as? [String:Any])
        XCTAssertEqual(previous["id"] as? String, "a")
        XCTAssertEqual(previous["revision"] as? Int, 12)
        XCTAssertEqual(payload["link"] as? String, "https://example.org")
        XCTAssertNil(payload["id"])
    }

    func testPreviewKeepsSourceBodyAndCitations() throws {
        let json = """
        {"mode":"ai","sentences":[{"text":"Reply","citations":[0]}],
         "sources":[{"ref":"a","title":"Source","body":"Original text","link":null}]}
        """
        let reply = try JSONDecoder().decode(HandleReply.self,from: Data(json.utf8))
        let citation = try XCTUnwrap(reply.sentences.first?.citations.first)
        XCTAssertEqual(reply.sources[citation].body,"Original text")
    }
}

final class HandleComposerTests: XCTestCase {
    func testChangingAndRotatingPromptsStaysInCategory() {
        var note = HandleEntry.draft(title: HandlePrompts.questions("know")[0], category: "know")
        for key in ["recommend", "do", "know"] {
            let previous = note.title
            note.selectCategory(key)
            XCTAssertNotEqual(note.title, previous)
            let options = HandlePrompts.questions(key)
            for title in options {
                XCTAssertEqual(note.title, title)
                XCTAssertEqual(note.category, key)
                XCTAssertFalse(note.hasNewContent)
                note.nextQuestion()
            }
            XCTAssertEqual(note.title, options.first)
        }
    }

    func testPromptFreeDraftRetainsTextAndUsesFirstLineAsTitle() {
        var note = HandleEntry.draft(title: HandlePrompts.questions("do")[0], category: "do")
        note.body = "My new project\nDetails."
        note.selectCategory("recommend")
        XCTAssertEqual(note.title, HandlePrompts.questions("recommend").first)
        note.togglePrompt()
        note.selectCategory("know")
        XCTAssertTrue(note.title.isEmpty)
        XCTAssertFalse(note.canRotate)
        XCTAssertTrue(note.valid)
        XCTAssertEqual(note.payload["title"] as? String, "My new project")
        XCTAssertEqual(note.payload["kind"] as? String, "note")
        XCTAssertEqual(note.payload["body"] as? String, "My new project\nDetails.")
        note.body = String(repeating: "😀", count: 90)
        XCTAssertEqual(note.displayTitle, String(repeating: "😀", count: 49) + "…")
        note.togglePrompt()
        XCTAssertEqual(note.title, HandlePrompts.questions("know").first)
        XCTAssertEqual(note.body.utf16.count, 180)
    }

    func testChangingCategoryDoesNotReplaceCustomSavedOrImportedTitles() {
        var custom = HandleEntry.draft(title: "My question?", category: "know")
        custom.selectCategory("do")
        custom.nextQuestion()
        XCTAssertEqual(custom.title, "My question?")
        let title = HandlePrompts.questions("know")[0]
        var saved = HandleEntry(id: "id", revision: 1, title: title, body: "Text", category: "know",
                                kind: "interview", link: nil, videoId: nil, approved: false)
        saved.selectCategory("recommend")
        XCTAssertEqual(saved.title, title)
        var file = HandleEntry.draft(title: title, category: "know")
        file.kind = "file"
        file.selectCategory("recommend")
        XCTAssertEqual(file.title, title)
    }

    func testTextImportStaysLocalAndRejectsOversizedFiles() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(" A local note. ".utf8).write(to: url)
        let file = try await HandleImport.open(url)
        let draft = try await HandleService(token: "").importDraft(file)
        XCTAssertEqual(draft.title, url.lastPathComponent)
        XCTAssertEqual(draft.body, "A local note.")
        for text in ["  ", String(repeating: "a", count: 2001)] {
            try Data(text.utf8).write(to: url)
            let invalid = try await HandleImport.open(url)
            XCTAssertThrowsError(try invalid.localText())
        }
        try Data(count: 4_000_001).write(to: url)
        do {
            _ = try await HandleImport.open(url)
            XCTFail("Oversized upload accepted")
        } catch is HandleFailure {}
    }
}
