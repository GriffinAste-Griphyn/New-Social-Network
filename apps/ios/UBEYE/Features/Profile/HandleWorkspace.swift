import SwiftUI
import WebKit

struct AskTarget: Identifiable {
    let handle: String
    let creatorID: String
    var id: String { creatorID }

    func matches(handle: String, creatorID: String, isOwner: Bool) -> Bool {
        self.handle == handle && (self.creatorID == "self" ? isOwner : self.creatorID == creatorID)
    }
}

struct AskProfile: Decodable {
    let creatorId: String
    let handle: String
    let name: String
    let avatar: URL?
    let activeStoryId: String?
    let isFollowing: Bool
    let isOwner: Bool

    var creator: DiscoverCreator {
        DiscoverCreator(id: creatorId, name: name, handle: handle, imageUrl: avatar,
                        activeStoryId: activeStoryId, isFollowing: isFollowing)
    }
}

// Re-check visibility when the profile opens. Keep the conversation mounted underneath.
struct AskPublicProfile: View {
    let target: AskTarget
    let returningToAsk: Bool
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = DiscoverStore()
    @State private var profile: AskProfile?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Group {
            if let profile {
                DiscoverCreatorProfileView(
                    creator: profile.creator, isFollowing: profile.isFollowing,
                    returningToAsk: returningToAsk,
                    onFollow: profile.isOwner ? nil : { await store.follow(creatorId: profile.creatorId, api: api) }
                )
            } else {
                VStack(spacing: 18) {
                    if let error {
                        Text(error).multilineTextAlignment(.center)
                        Button("Try again") { retry += 1 }
                    } else {
                        ProgressView("Loading profile…")
                    }
                    Button("Close profile") { dismiss() }.frame(minHeight: 44)
                }.padding()
            }
        }
        .task(id: retry) {
            guard profile == nil else { return }
            error = nil
            guard let token = api.authToken, api.baseURL?.host == HandleDestination.origin.host else {
                error = "Sign in to continue."
                return
            }
            do {
                let value = try await HandleService(token: token).profile(target)
                guard !Task.isCancelled, token == api.authToken else { return }
                guard target.matches(handle: value.handle, creatorID: value.creatorId, isOwner: value.isOwner)
                else { throw HandleFailure(error: "This profile has changed. Search again.") }
                profile = value
                if !value.isOwner { api.rememberAskCreator(value.creatorId) }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onReceive(NotificationCenter.default.publisher(for: APIClient.mediaUploadSessionDidChange)) { _ in dismiss() }
    }
}

// Each presentation gets its own transient cookie jar. Never send a bearer
// token through a URL, navigation header, JavaScript or persistent web storage.
enum HandleDestination {
    static let origin = URL(string: "https://www.ubeye.ai")!

    static func url(asking target: AskTarget?) -> URL {
        var items = [URLQueryItem(name: "app", value: "1")]
        if let target {
            items.append(URLQueryItem(name: "ask", value: target.handle))
            items.append(URLQueryItem(name: "creator", value: target.creatorID))
        }
        return origin.appendingPathComponent("handle").appending(queryItems: items)
    }

    static func permits(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == origin.host && url.port == nil &&
        url.user == nil && url.password == nil && url.path == "/handle"
    }

    static func cookie(token: String) -> HTTPCookie? {
        guard !token.isEmpty, token.range(of: "^[a-zA-Z0-9._-]+$", options: .regularExpression) != nil
        else { return nil }
        let value = "ubeye_handle_mobile=\(token); Secure; HttpOnly; SameSite=Strict; Path=/api/handle"
        return HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: origin)
            .first(where: { $0.isHTTPOnly && $0.isSecure && $0.path == "/api/handle" })
    }
}

struct HandleWorkspace: View {
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let token = api.authToken, api.baseURL?.host == HandleDestination.origin.host {
                HandleLibraryView(service: HandleService(token: token), close: { dismiss() })
            } else {
                HandleWebWorkspace(asking: nil)
            }
        }.onReceive(NotificationCenter.default.publisher(for: APIClient.mediaUploadSessionDidChange)) { _ in dismiss() }
    }
}

struct HandleWebWorkspace: View {
    let asking: AskTarget?
    var suggestionRef: String? = nil
    @State private var consumedSuggestion = false
    @State private var profile: AskTarget?
    @EnvironmentObject private var api: APIClient
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    @State private var loading = true
    @State private var attempt = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel("Close")
                Spacer()
                if let asking {
                    Button { profile = asking } label: {
                        HStack(spacing: 5) {
                            Text("Ask @\(asking.handle)").lineLimit(1)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .frame(minHeight: 44)
                    }
                    .font(UBEYETypography.button)
                    .accessibilityHint("View profile")
                } else {
                    Text("My Handle").font(UBEYETypography.button)
                }
                Spacer()
                Color.clear.frame(width: 44, height: 44)
            }.padding(.horizontal, 12)
            if failed {
                Spacer()
                Text("Couldn’t load this handle.")
                Button("Try again") { attempt = UUID(); loading = true; failed = false }
                    .padding().foregroundStyle(Color.ubeyeRed)
                Spacer()
            } else if let token = api.authToken, api.baseURL?.host == HandleDestination.origin.host {
                HandleBrowser(asking: asking, token: token, failed: $failed, loading: $loading) { event in
                    guard let asking, token == api.authToken else { return nil }
                    if event == "profile" {
                        profile = asking
                    } else if event == "ready", !consumedSuggestion {
                        consumedSuggestion = true
                        if asking.creatorID != "self" { api.rememberAskCreator(asking.creatorID) }
                        return suggestionRef
                    }
                    return nil
                }
                    .id(attempt)
                    .overlay { if loading { ProgressView() } }
            } else {
                Spacer()
                Text("Sign in to UBEYE to continue.")
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, UBEYEMetrics.screenInset)
                Spacer()
            }
        }
        .font(UBEYETypography.body)
        .foregroundStyle(Color.ubeyeInk)
        .background(Color.white)
        .fullScreenCover(item: $profile) { AskPublicProfile(target: $0, returningToAsk: true) }
        .onReceive(NotificationCenter.default.publisher(for: APIClient.mediaUploadSessionDidChange)) { _ in dismiss() }
    }
}

private struct HandleBrowser: UIViewRepresentable {
    let asking: AskTarget?
    let token: String
    @Binding var failed: Bool
    @Binding var loading: Bool

    let onEvent: (String) -> String?

    func makeCoordinator() -> Coordinator {
        Coordinator(failed: $failed, loading: $loading, asking: asking, onEvent: onEvent)
    }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        if asking != nil {
            configuration.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "ubeyeAsk")
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        Task { @MainActor [weak view] in
            guard let cookie = HandleDestination.cookie(token: token) else { failed = true; return }
            await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            view?.load(URLRequest(url: HandleDestination.url(asking: asking)))
        }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "ubeyeAsk", contentWorld: .page)
        view.navigationDelegate = nil
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
        @Binding var failed: Bool
        @Binding var loading: Bool
        let asking: AskTarget?
        let onEvent: (String) -> String?
        init(failed: Binding<Bool>, loading: Binding<Bool>, asking: AskTarget?, onEvent: @escaping (String) -> String?) {
            _failed = failed
            _loading = loading
            self.asking = asking
            self.onEvent = onEvent
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard let asking, message.frameInfo.isMainFrame,
                  let url = message.frameInfo.request.url, HandleDestination.permits(url),
                  let data = message.body as? [String: Any],
                  let handle = data["handle"] as? String, let id = data["creatorId"] as? String,
                  let owner = data["isOwner"] as? Bool,
                  asking.matches(handle: handle, creatorID: id, isOwner: owner),
                  let event = data["event"] as? String, event == "ready" || event == "profile"
            else { replyHandler(nil, "Invalid Ask target"); return }
            replyHandler(onEvent(event) ?? "", nil)
        }
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, HandleDestination.permits(url),
                  action.targetFrame?.isMainFrame == true else { return .cancel }
            return .allow
        }
        func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard let http = response.response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
            else { failed = true; return .cancel }
            return .allow
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { loading = false }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed = true }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed = true }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { failed = true }
    }
}
