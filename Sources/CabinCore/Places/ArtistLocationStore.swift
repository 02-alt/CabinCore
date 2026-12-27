import Combine
import Foundation

/// Persistent artist → place-of-origin cache (from MusicBrainz), keyed by lowercased artist name
/// so it's **independent of the album list**: a Bandcamp re-sync rebuilds `Album`s from scratch
/// (with no location), but this cache survives, so the map doesn't reset and nothing is re-fetched.
/// An empty string is a deliberate "known miss" — the artist was looked up and MusicBrainz had no
/// area — so we don't keep re-querying them.
@MainActor
public final class ArtistLocationStore: ObservableObject {
    public static let shared = ArtistLocationStore()

    @Published public private(set) var map: [String: String]   // artist(lowercased) -> location ("" = miss)
    private let fileURL: URL

    /// `fileURL` defaults to the shared cache file; tests pass a scratch file.
    init(fileURL: URL = AppSupport.file("artistLocations.json")) {
        self.fileURL = fileURL
        map = Self.load(fileURL)
    }

    public static func key(_ artist: String) -> String {
        artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The resolved location for an artist, or nil if unknown/miss.
    public func location(forArtist artist: String) -> String? {
        guard let v = map[Self.key(artist)], !v.isEmpty else { return nil }
        return v
    }

    /// Whether we've already looked this artist up (hit or miss) — so we skip re-querying.
    public func resolved(_ artist: String) -> Bool { map[Self.key(artist)] != nil }

    public func store(_ location: String, for artist: String) { map[Self.key(artist)] = location }

    // MARK: Persistence

    private static let ioQueue = DispatchQueue(label: "com.cabin.artistloc.io", qos: .utility)

    public func save() {
        let snapshot = map, url = fileURL
        Self.ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Wait for queued writes (tests).
    static func flush() { ioQueue.sync {} }

    private nonisolated static func load(_ url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let m = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return m
    }
}
