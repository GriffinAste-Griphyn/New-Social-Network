import Foundation
import XCTest
@testable import UBEYE

final class StoryMediaURLPolicyTests: XCTestCase {
    private let poster = URL(string: "https://ubeye.com/api/story-media/cloudflare-stream/video123/thumbnails/thumbnail.jpg?token=signed%2Bvalue&v=7")!

    func testThumbnailSelectionPreservesAuthorizationAndVersion() throws {
        let selected = try XCTUnwrap(StoryMediaURLPolicy.thumbnail(poster))
        let parts = try XCTUnwrap(URLComponents(url: selected, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.path, poster.path)
        XCTAssertEqual(parts.queryItems?.first { $0.name == "token" }?.value, "signed+value")
        XCTAssertEqual(parts.percentEncodedQueryItems?.first { $0.name == "token" }?.value, "signed%2Bvalue")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "v" }?.value, "7")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "posterSize" }?.value, "thumbnail")
        XCTAssertEqual(StoryMediaURLPolicy.thumbnail(selected), selected)
        let card = try XCTUnwrap(StoryMediaURLPolicy.card(poster))
        XCTAssertEqual(URLComponents(url: card, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "posterSize" }?.value, "card")
        XCTAssertEqual(StoryMediaURLPolicy.card(selected), card)
        XCTAssertEqual(URLComponents(url: card, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems?.first { $0.name == "token" }?.value, "signed%2Bvalue")
        XCTAssertEqual(StoryMediaURLPolicy.posterIdentityURL(selected), poster)
    }

    func testOnlyKnownProxyPosterRoutesAreRewritten() {
        let unchanged = [
            "https://customer.cloudflarestream.com/video123/thumbnails/thumbnail.jpg?token=a",
            "https://ubeye.com/api/story-media/cloudflare-stream/video123/manifest/video.m3u8?token=a",
            "https://ubeye.com/api/story-media/story123/thumbnail.webp?token=a",
            "https://ubeye.com/api/story-media/cloudflare-stream/video123/thumbnails/thumbnail.jpg/extra?token=a",
            "file:///tmp/thumbnail.jpg"
        ]
        XCTAssertNil(StoryMediaURLPolicy.thumbnail(nil))
        for value in unchanged {
            let url = URL(string: value)!
            XCTAssertEqual(StoryMediaURLPolicy.thumbnail(url), url)
        }
    }

    func testDecodeBudgetMatchesServerSizeInsteadOfTreatingEveryPosterAsSmall() throws {
        XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: poster), 1920)
        XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: try XCTUnwrap(StoryMediaURLPolicy.card(poster))), 1280)
        XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: try XCTUnwrap(StoryMediaURLPolicy.thumbnail(poster))), 640)
        XCTAssertNil(StoryMediaURLPolicy.maximumPixelDimension(for: URL(string: "https://ubeye.com/avatar.jpg")!))
    }

    func testMediumPhotoWarmersShareTheViewerDecodeBudget() {
        for prefix in ["https://media.ubeye.ai/", "https://www.ubeye.ai/api/story-media/"] {
            let base = prefix + "stories/web-direct/owner/image-fast-v1-delivery-v2-"
            XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: URL(string: base + "medium.webp?token=medium")!), 1280)
            XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: URL(string: base + "fit-thumb.webp?token=thumbnail")!), 640)
        }
        XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: URL(string: "https://media.ubeye.ai/stories/web-direct/owner/photo-fast-v1-display.webp")!), 1920)
        XCTAssertEqual(StoryMediaURLPolicy.maximumPixelDimension(for: URL(string: "https://media.ubeye.ai/stories/web-direct/owner/photo-fit-thumb.webp")!), 640)
        XCTAssertNil(StoryMediaURLPolicy.maximumPixelDimension(for: URL(string: "https://media.ubeye.ai/avatars/medium.webp")!))
    }

    func testThumbnailAndViewerNeverShareCachedBytes() throws {
        let thumbnail = try XCTUnwrap(StoryMediaURLPolicy.thumbnail(poster))
        let fullIdentity = MediaAssetIdentity(url: poster, namespace: "owner")
        let smallIdentity = MediaAssetIdentity(url: thumbnail, namespace: "owner")
        XCTAssertNotEqual(fullIdentity, smallIdentity)
        XCTAssertNotEqual(fullIdentity.cacheKey, smallIdentity.cacheKey)
        let cardIdentity = MediaAssetIdentity(url: try XCTUnwrap(StoryMediaURLPolicy.card(poster)), namespace: "owner")
        XCTAssertNotEqual(cardIdentity, smallIdentity)
        XCTAssertNotEqual(cardIdentity, fullIdentity)
        let rotated = URL(string: thumbnail.absoluteString.replacingOccurrences(of: "signed%2Bvalue", with: "new-token"))!
        XCTAssertEqual(smallIdentity, MediaAssetIdentity(url: rotated, namespace: "owner"))
        XCTAssertNotEqual(smallIdentity, MediaAssetIdentity(url: thumbnail, namespace: "other-owner"))
    }

    func testCardAndDiscoveryUseThumbnailWhileViewerKeepsFullPoster() throws {
        let cardJSON: [String: Any] = [
            "id": "story", "creator": "Person", "handle": "person", "assetKind": "video", "title": "Story",
            "mediaUrl": "https://ubeye.com/api/story-media/cloudflare-stream/video123/manifest/video.m3u8?token=a",
            "thumbnailUrl": poster.absoluteString
        ]
        let card = try JSONDecoder().decode(StoryCard.self, from: JSONSerialization.data(withJSONObject: cardJSON))
        XCTAssertEqual(card.cardThumbnailUrl, StoryMediaURLPolicy.thumbnail(poster))
        XCTAssertEqual(card.playbackThumbnailUrl, poster)
        XCTAssertEqual(card.playbackPlaceholderUrl, poster)

        let tileJSON: [String: Any] = ["id": "tile", "title": "Story", "thumbnailUrl": poster.absoluteString]
        let tile = try JSONDecoder().decode(DiscoverTile.self, from: JSONSerialization.data(withJSONObject: tileJSON))
        XCTAssertEqual(tile.cardThumbnailUrl, StoryMediaURLPolicy.card(poster))
        XCTAssertNotEqual(tile.cardThumbnailUrl, card.cardThumbnailUrl)
        XCTAssertEqual(tile.thumbnailUrl, poster)
    }
    func testDirectPosterRequiresMatchingFrameSizeAndProviderRoute() throws {
        func delivery(display: String = "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=1080&height=1920") -> StoryPosterDelivery {
            StoryPosterDelivery(
                thumbnailUrl: URL(string: "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=360&height=640"),
                cardUrl: URL(string: "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=720&height=1280"),
                displayUrl: URL(string: display), expiresAt: "2027-01-01T00:00:00Z")
        }
        let valid = delivery()
        XCTAssertEqual(StoryMediaURLPolicy.directPosterURL(for: poster, delivery: valid), valid.displayUrl)
        XCTAssertEqual(StoryMediaURLPolicy.directPosterURL(for: try XCTUnwrap(StoryMediaURLPolicy.thumbnail(poster)), delivery: valid), valid.thumbnailUrl)
        XCTAssertEqual(StoryMediaURLPolicy.directPosterURL(for: try XCTUnwrap(StoryMediaURLPolicy.card(poster)), delivery: valid), valid.cardUrl)
        for invalid in [
            "https://other.invalid/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=1080&height=1920",
            "http://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=1080&height=1920",
            "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=1s&fit=clip&width=1080&height=1920",
            "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=crop&width=1080&height=1920",
            "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=360&height=640",
            "https://customer.cloudflarestream.com/signed/thumbnails/thumbnail.jpg?time=0s&fit=clip&width=1080&width=360&height=1920"
        ] {
            XCTAssertNil(StoryMediaURLPolicy.directPosterURL(for: poster, delivery: delivery(display: invalid)))
        }
        XCTAssertNil(StoryMediaURLPolicy.directPosterURL(for: URL(string: "https://app.invalid/photo.jpg")!, delivery: valid))
        let card = try XCTUnwrap(StoryMediaURLPolicy.card(poster))
        XCTAssertEqual(StoryMediaURLPolicy.posterIdentityURL(card), poster)
    }

    func testMalformedOptionalPosterSidecarNeverBreaksCanonicalCardDecoding() throws {
        for sidecar: Any in [[:], ["thumbnailUrl": 5, "cardUrl": false, "expiresAt": []], "invalid"] {
            let json: [String: Any] = ["id": "story", "creator": "Person", "handle": "person", "assetKind": "video",
                "title": "Story", "mediaUrl": "https://app.invalid/video.m3u8", "thumbnailUrl": poster.absoluteString,
                "posterDelivery": sidecar]
            let card = try JSONDecoder().decode(StoryCard.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(card.playbackThumbnailUrl, poster)
            if let metadata = card.posterDelivery {
                XCTAssertNil(StoryMediaURLPolicy.directPosterURL(for: poster, delivery: metadata))
            }
            let restored = try JSONDecoder().decode(StoryCard.self, from: JSONEncoder().encode(card))
            XCTAssertEqual(restored.playbackThumbnailUrl, poster)
        }
    }

}
