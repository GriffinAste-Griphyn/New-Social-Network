import Foundation

enum MediaImageRequestPurpose: Int, Comparable {
    case deferred, speculative, next, visible

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    var networkPriority: Float {
        switch self {
        case .visible: URLSessionTask.highPriority
        case .next: URLSessionTask.defaultPriority
        case .deferred, .speculative: URLSessionTask.lowPriority
        }
    }
}

/// A presentation owns this lease, independently of a URL or decoded pixel size.
/// Promoting a neighbor changes its existing transfer instead of restarting it.
@MainActor
final class MediaImageRequest {
    private(set) var purpose: MediaImageRequestPurpose
    private var observers: [UUID: () -> Void] = [:]

    init(purpose: MediaImageRequestPurpose = .visible) { self.purpose = purpose }

    func updatePurpose(_ purpose: MediaImageRequestPurpose) {
        guard self.purpose != purpose else { return }
        self.purpose = purpose
        for observer in Array(observers.values) { observer() }
    }

    func observe(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    func removeObserver(_ id: UUID) { observers[id] = nil }
}

struct MediaImageRequestEnvironment {
    var connected: Bool
    var speculativeLimit: Int
}

enum MediaImageLoadFailure: Error, Equatable {
    case cancelled
    case transport(Int)
    case http(Int, retryAfter: TimeInterval?)
    case invalidResponse

    var canResultFromDeferral: Bool {
        guard case .transport(let code) = self else { return false }
        return [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet].contains(code)
    }

    static func classify(_ error: Error) -> Self {
        let error = error as NSError
        if error.domain == NSURLErrorDomain {
            return error.code == NSURLErrorCancelled ? .cancelled : .transport(error.code)
        }
        return .invalidResponse
    }

    static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    /// At most four attempts, shared by every consumer. Authorization, missing
    /// objects, bad bytes, cancellation and long Retry-After responses stop here.
    func retryDelay(afterAttempt attempt: Int) -> TimeInterval? {
        guard (1...3).contains(attempt) else { return nil }
        let serverDelay: TimeInterval?
        switch self {
        case .transport(let code):
            guard [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                   NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                   NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet].contains(code) else { return nil }
            serverDelay = nil
        case .http(let status, let retryAfter):
            guard status == 408 || status == 429 || (500...599).contains(status) else { return nil }
            guard retryAfter.map({ $0.isFinite && $0 <= 30 }) ?? true else { return nil }
            serverDelay = retryAfter
        case .cancelled, .invalidResponse: return nil
        }
        return max([0.45, 1, 2][attempt - 1], serverDelay ?? 0)
    }
}
