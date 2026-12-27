import Foundation

/// One timestamped line of synced lyrics.
public struct LrcLine: Equatable {
    public let time: Double     // seconds from track start
    public let text: String     // may be empty (an instrumental gap between sung lines)
    public init(time: Double, text: String) { self.time = time; self.text = text }
}

/// Lyrics for a track: lines sorted ascending by timestamp. Normally time-synced (LRCLIB's
/// `syncedLyrics`). `isTimed == false` marks plain text the user imported into the lyrics cache
/// by hand — LRCLIB fetches stay synced-only, so plain lyrics never come from the network.
public struct SyncedLyrics: Equatable {
    public let lines: [LrcLine]
    /// False for imported plain text: every line has time 0, nothing highlights, no tap-to-seek.
    public var isTimed: Bool = true

    /// Plain (unsynced) lyrics from raw text, or nil if it has no words.
    public static func plain(_ raw: String) -> SyncedLyrics? {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { LrcLine(time: 0, text: $0.trimmingCharacters(in: .whitespaces)) }
        guard lines.contains(where: { !$0.text.isEmpty }) else { return nil }
        return SyncedLyrics(lines: lines, isTimed: false)
    }

    /// Index of the line that should be highlighted at `t` seconds — the last line whose
    /// timestamp is at or before `t`, or nil before the first line begins (always nil when untimed).
    public func activeIndex(at t: Double) -> Int? {
        guard isTimed, let first = lines.first, t >= first.time else { return nil }
        // Lines are sorted; walk from the end for the last one that has started.
        var idx = 0
        for (i, line) in lines.enumerated() where line.time <= t { idx = i }
        return idx
    }
}

/// Parses LRCLIB `syncedLyrics` (standard `.lrc`) into ordered `LrcLine`s.
/// Handles multiple timestamps on one line (`[00:12.00][00:47.00] chorus`) and ignores
/// `[ar:]`/`[ti:]`/`[length:]` metadata tags. Returns nil if no timestamped lines are found.
public enum LRC {
    public static func parse(_ raw: String) -> SyncedLyrics? {
        var lines: [LrcLine] = []
        // [mm:ss] or [mm:ss.xx] / [mm:ss.xxx]
        let stampPattern = #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        guard let re = try? NSRegularExpression(pattern: stampPattern) else { return nil }

        for rawLine in raw.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let ns = line as NSString
            let stamps = re.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard !stamps.isEmpty else { continue }   // metadata tag or plain text — skip

            // Text is everything after the final timestamp on the line.
            let textStart = stamps.map { $0.range.location + $0.range.length }.max() ?? 0
            let text = ns.substring(from: textStart).trimmingCharacters(in: .whitespaces)

            for m in stamps {
                let mins = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let secs = Double(ns.substring(with: m.range(at: 2))) ?? 0
                var frac = 0.0
                if m.range(at: 3).location != NSNotFound {
                    let f = ns.substring(with: m.range(at: 3))
                    frac = (Double(f) ?? 0) / pow(10, Double(f.count))
                }
                lines.append(LrcLine(time: mins * 60 + secs + frac, text: text))
            }
        }
        guard !lines.isEmpty else { return nil }
        lines.sort { $0.time < $1.time }
        return SyncedLyrics(lines: lines)
    }
}

/// Fetches time-synced lyrics from LRCLIB (https://lrclib.net) and caches results — including
/// misses — on disk so each track hits the network at most once.
public enum LyricsService {
    private static let session = URLSession(configuration: .default)

    /// Synced lyrics for a track, or nil if LRCLIB has none. `durationSec` sharpens the exact-match
    /// endpoint; a fuzzy search is used as a fallback. Results are memoised on disk via `LyricsStore`.
    @MainActor
    public static func synced(artist: String, title: String, album: String, durationSec: Double) async -> SyncedLyrics? {
        let key = LyricsStore.key(artist: artist, title: title)
        if let cached = LyricsStore.shared.cached(key) {          // hit or known-miss
            // Imported plain text (no timestamps) is shown untimed rather than dropped.
            return cached.isEmpty ? nil : (LRC.parse(cached) ?? .plain(cached))
        }
        let health = LookupHealth()
        let raw = await LookupHealth.$current.withValue(health) {
            await fetch(artist: artist, title: title, album: album, durationSec: durationSec)
        }
        // "" marks a miss — but only when LRCLIB actually answered. A miss while offline (or
        // while LRCLIB is down) is asked again next time instead of hiding the lyrics for good.
        if raw != nil || !health.failed {
            LyricsStore.shared.store(raw ?? "", for: key)
            LyricsStore.shared.save()
        }
        return raw.flatMap(LRC.parse)
    }

    /// Returns the raw `syncedLyrics` string from LRCLIB, or nil.
    private static func fetch(artist: String, title: String, album: String, durationSec: Double) async -> String? {
        // 1) Exact-match endpoint (fast, precise) when we have a plausible duration.
        if durationSec > 0,
           var c = URLComponents(string: "https://lrclib.net/api/get") {
            c.queryItems = [.init(name: "artist_name", value: artist),
                            .init(name: "track_name", value: title),
                            .init(name: "album_name", value: album),
                            .init(name: "duration", value: String(Int(durationSec.rounded())))]
            if let u = c.url, let hit: LRCLIBTrack = try? await get(u), let s = hit.syncedLyrics, !s.isEmpty {
                return s
            }
        }
        // 2) Fuzzy search fallback — first result that actually carries synced lyrics.
        guard var c = URLComponents(string: "https://lrclib.net/api/search") else { return nil }
        c.queryItems = [.init(name: "track_name", value: title), .init(name: "artist_name", value: artist)]
        guard let u = c.url, let results: [LRCLIBTrack] = try? await get(u) else { return nil }
        return results.first(where: { !($0.syncedLyrics ?? "").isEmpty })?.syncedLyrics
    }

    /// A 404 from `/api/get` is a definite "not there"; no response, 429 or 5xx marks the
    /// lookup as failed (see `LookupHealth`) so the miss isn't cached.
    private static func get<T: Decodable>(_ url: URL) async throws -> T {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(CabinHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try? await session.data(for: req)
        if CabinHTTP.isTransient(result?.1) { LookupHealth.current?.markFailed() }
        guard let (data, resp) = result else { throw URLError(.notConnectedToInternet) }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct LRCLIBTrack: Decodable {
        let syncedLyrics: String?
    }
}

/// Persistent cache of LRCLIB `syncedLyrics` strings, keyed by "<artist>|<title>" (lowercased).
/// Entries may also be hand-imported: LRC (synced) or plain text (shown untimed).
/// Synchronous load on init, debounced off-main writes. An empty string is a
/// deliberate "known miss" so we don't re-hit the network for tracks LRCLIB doesn't have.
@MainActor
public final class LyricsStore {
    public static let shared = LyricsStore()

    private var map: [String: String]
    private init() { map = Self.load() }

    public static func key(artist: String, title: String) -> String {
        "\(artist)|\(title)".lowercased()
    }

    /// Cached raw LRC ("" = known miss), or nil if never fetched.
    public func cached(_ key: String) -> String? { map[key] }
    public func store(_ raw: String, for key: String) { map[key] = raw }

    // MARK: Persistence

    private static let ioQueue = DispatchQueue(label: "com.cabin.lyrics.io", qos: .utility)

    public func save() {
        let snapshot = map
        Self.ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    private nonisolated static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Vinyl", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lyrics.json")
    }

    private nonisolated static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let m = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return m
    }
}
