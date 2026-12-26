import Foundation

/// Small cards and full-screen playback share authorization, but never image
/// bytes. The backend recognizes only this named poster size on its Stream proxy.
enum StoryMediaURLPolicy {
    static func thumbnail(_ url: URL?) -> URL? { poster(url, size: "thumbnail") }

    static func card(_ url: URL?) -> URL? { poster(url, size: "card") }

    static func maximumPixelDimension(for url: URL) -> CGFloat? {
        // Preheaters and viewers must address the same decoded-size cache entry.
        if url.path.contains("/stories/web-direct/") {
            if url.path.hasSuffix("-delivery-v2-medium.webp") { return 1280 }
            if url.path.hasSuffix("-fit-thumb.webp") || url.path.hasSuffix("-thumb.webp") { return 640 }
            if url.path.hasSuffix("-display.webp") || url.path.hasSuffix("-display.avif") { return 1920 }
        }
        guard let components = posterComponents(url) else { return nil }
        switch components.queryItems?.first(where: { $0.name == "posterSize" })?.value {
        case "thumbnail": return 640
        case "card": return 1280
        default: return 1920
        }
    }

    /// Transport credentials never participate in the canonical cache identity.
    /// Normalize only a recognized provider-poster route and retain its version.
    static func posterIdentityURL(_ url: URL) -> URL? {
        guard var components = posterComponents(url) else { return nil }
        let query = components.percentEncodedQueryItems?.filter {
            $0.name.removingPercentEncoding != "posterSize"
        }
        components.percentEncodedQueryItems = query?.isEmpty == true ? nil : query
        return components.url
    }

    static func directPosterURL(for canonical: URL, delivery: StoryPosterDelivery) -> URL? {
        guard let components = posterComponents(canonical) else { return nil }
        let candidate: URL?
        let width: String
        let height: String
        switch components.queryItems?.first(where: { $0.name == "posterSize" })?.value {
        case "thumbnail": (candidate, width, height) = (delivery.thumbnailUrl, "360", "640")
        case "card": (candidate, width, height) = (delivery.cardUrl, "720", "1280")
        case nil: (candidate, width, height) = (delivery.displayUrl, "1080", "1920")
        default: return nil
        }
        guard let url = candidate, url.scheme == "https", let host = url.host?.lowercased(),
              host == "videodelivery.net" || host.hasSuffix(".videodelivery.net") || host.hasSuffix(".cloudflarestream.com"),
              url.user == nil, url.password == nil,
              let direct = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = direct.path.split(separator: "/")
        guard path.count == 3, !path[0].isEmpty, path[1] == "thumbnails", path[2] == "thumbnail.jpg" else { return nil }
        let query = direct.queryItems ?? []
        func has(_ name: String, _ value: String) -> Bool {
            query.filter { $0.name == name }.map(\.value) == [value]
        }
        guard has("time", "0s"), has("fit", "clip"), has("width", width), has("height", height) else { return nil }
        return url
    }

    private static func poster(_ url: URL?, size: String) -> URL? {
        guard let url, var components = posterComponents(url) else { return url }
        // Keep authorization bytes opaque. Decoding/re-encoding queryItems can
        // turn an escaped plus into a literal plus interpreted as a space.
        var query = components.percentEncodedQueryItems ?? []
        query.removeAll { $0.name.removingPercentEncoding == "posterSize" }
        query.append(URLQueryItem(name: "posterSize", value: size))
        components.percentEncodedQueryItems = query
        return components.url ?? url
    }

    private static func posterComponents(_ url: URL) -> URLComponents? {
        guard url.scheme == "https" || url.scheme == "http",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.path.split(separator: "/")
        guard path.count == 6,
              path[0] == "api", path[1] == "story-media", path[2] == "cloudflare-stream",
              !path[3].isEmpty, path[4] == "thumbnails", path[5] == "thumbnail.jpg" else { return nil }
        return components
    }
}
