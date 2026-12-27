import Foundation

/// The identity every Cabin request to a public API sends. MusicBrainz asks for
/// "app/version ( contact )"; the contact is the project's public page, never a person.
public enum CabinHTTP {
    public static let userAgent = "Cabin/1.0 (+https://github.com/02-alt/bandcamp-player)"

    /// Whether a response is worth retrying later rather than treated as a definite answer:
    /// no response at all (offline, timeout), rate limiting or a server error.
    public static func isTransient(_ response: URLResponse?) -> Bool {
        guard let http = response as? HTTPURLResponse else { return true }
        return http.statusCode == 429 || http.statusCode >= 500
    }
}

/// Records whether any request inside one lookup failed transiently, so a lookup that came back
/// empty only because the network was down isn't cached as a permanent "nothing found".
///
/// Bind one with `LookupHealth.$current.withValue(health) { … }`; request helpers call
/// `LookupHealth.current?.markFailed()`. It's task-local, so concurrent lookups stay separate.
public final class LookupHealth: @unchecked Sendable {
    @TaskLocal public static var current: LookupHealth?

    private let lock = NSLock()
    private var _failed = false

    public init() {}

    public var failed: Bool { lock.withLock { _failed } }
    public func markFailed() { lock.withLock { _failed = true } }
}
