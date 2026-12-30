import Foundation

/// One release in a catalogue (iTunes or MusicBrainz), as a match candidate.
public struct CatalogRelease: Identifiable, Equatable, Sendable {
    public enum Source: String, Sendable { case apple, musicbrainz }

    public var source: Source
    public var title: String
    public var artist: String
    /// "1997", or "" when unknown.
    public var year: String
    public var trackCount: Int?
    /// Total running time in seconds, when the catalogue gave track lengths.
    public var duration: TimeInterval?
    public var artworkURL: URL?
    public var musicbrainzID: String?
    public var appleAlbumID: String?
    public var label: String?
    public var genre: String?

    public var id: String { "\(source.rawValue):\(appleAlbumID ?? musicbrainzID ?? "\(artist)|\(title)|\(year)")" }

    public init(source: Source, title: String, artist: String, year: String = "", trackCount: Int? = nil,
                duration: TimeInterval? = nil, artworkURL: URL? = nil, musicbrainzID: String? = nil,
                appleAlbumID: String? = nil, label: String? = nil, genre: String? = nil) {
        self.source = source; self.title = title; self.artist = artist; self.year = year
        self.trackCount = trackCount; self.duration = duration; self.artworkURL = artworkURL
        self.musicbrainzID = musicbrainzID; self.appleAlbumID = appleAlbumID
        self.label = label; self.genre = genre
    }

    public var fingerprint: AlbumFingerprint {
        AlbumFingerprint(title: title, artist: artist, trackCount: trackCount, duration: duration,
                         year: AlbumFingerprint.year(from: year))
    }
}

/// A candidate with its confidence against the user's album.
public struct ScoredRelease: Identifiable, Equatable, Sendable {
    public var release: CatalogRelease
    public var score: MatchScore.Result
    public var id: String { release.id }
    public init(release: CatalogRelease, score: MatchScore.Result) {
        self.release = release; self.score = score
    }
}

/// What the matcher decided for one album.
public struct AlbumMatchOutcome: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Found through an id the files carry; applied without scoring.
        case exact(MatchedBy)
        /// No ids, but the text search's best hit scored ≥ `MatchScore.autoApply`.
        case confident
        /// Nothing safe to apply. `release` is the best suggestion (≥ `MatchScore.suggest`), if any.
        case needsMatch
    }
    public enum MatchedBy: String, Sendable { case musicbrainzID, appleID, barcode, isrc }

    public var kind: Kind
    public var release: CatalogRelease?
    public var score: MatchScore.Result?

    public var shouldApply: Bool { kind != .needsMatch && release != nil }
}

// MARK: - Client

/// Keyless catalogue lookups: iTunes Lookup/Search, MusicBrainz WS/2 (through
/// `MusicBrainzThrottle`), Cover Art Archive. The network is injected so tests run offline.
public struct CatalogClient: Sendable {
    public typealias Fetch = @Sendable (URL) async -> Data?
    public static let userAgent = "Cabin/1.0 (+https://github.com/02-alt/bandcamp-player)"

    private let fetch: Fetch

    public init(fetch: Fetch? = nil) {
        self.fetch = fetch ?? CatalogClient.liveFetch
    }

    /// URLSession with Cabin's User-Agent (MusicBrainz requires one). Every musicbrainz.org call
    /// waits its turn on the shared throttle.
    /// MusicBrainz answers 503 when it's busy or we went too fast: wait and retry twice.
    public static let liveFetch: Fetch = { url in
        let isMB = url.host == "musicbrainz.org"
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for attempt in 0..<3 {
            if isMB { await MusicBrainzThrottle.shared.wait() }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse else { return nil }
            if (200..<300).contains(http.statusCode) { return data }
            guard http.statusCode == 503, attempt < 2 else { return nil }
            try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
        }
        return nil
    }

    // MARK: iTunes

    /// The exact album for an Apple catalogue id, with its tracks' lengths. Tries the file's
    /// storefront first (some albums exist only there), then the default one.
    public func appleAlbum(id: String, country: String? = nil) async -> CatalogRelease? {
        // The default (US) store first, for English names ("Various Artists", not the French
        // store's "Multi-interprètes"); then the storefront the file came from.
        for c in [nil, country].uniqued() {
            var q: [URLQueryItem] = [.init(name: "id", value: id), .init(name: "entity", value: "song")]
            if let c { q.append(.init(name: "country", value: c)) }
            if let d = await get("https://itunes.apple.com/lookup", q), let r = Self.parseAppleLookup(d) { return r }
        }
        return nil
    }

    /// The album with this UPC/EAN in Apple's catalogue.
    public func appleAlbum(upc: String, country: String? = nil) async -> CatalogRelease? {
        var q: [URLQueryItem] = [.init(name: "upc", value: upc), .init(name: "entity", value: "song")]
        if let country { q.append(.init(name: "country", value: country)) }
        guard let d = await get("https://itunes.apple.com/lookup", q) else { return nil }
        return Self.parseAppleLookup(d)
    }

    /// Free-text album search (track counts, no lengths).
    public func appleSearch(_ term: String, limit: Int = 8) async -> [CatalogRelease] {
        guard let d = await get("https://itunes.apple.com/search", [
            .init(name: "term", value: term), .init(name: "entity", value: "album"),
            .init(name: "limit", value: String(limit))
        ]) else { return [] }
        return Self.parseAppleSearch(d)
    }

    /// Every album of an artist in Apple's catalogue (Lookup by artist id). The Search API leaves
    /// out Apple Music exclusives (Frank Ocean's Blonde), but the artist's album list has them.
    public func appleArtistAlbums(artist: String, country: String? = nil) async -> [CatalogRelease] {
        var q: [URLQueryItem] = [.init(name: "term", value: artist), .init(name: "entity", value: "musicArtist"),
                                 .init(name: "limit", value: "5")]
        if let country { q.append(.init(name: "country", value: country)) }
        guard let d = await get("https://itunes.apple.com/search", q),
              let id = Self.parseAppleArtists(d).first(where: { AlbumMatch.artistsMatch($0.name, artist) })?.id else { return [] }
        var l: [URLQueryItem] = [.init(name: "id", value: String(id)), .init(name: "entity", value: "album"),
                                 .init(name: "limit", value: "200")]
        if let country { l.append(.init(name: "country", value: country)) }
        guard let albums = await get("https://itunes.apple.com/lookup", l) else { return [] }
        return Self.parseAppleSearch(albums)
    }

    // MARK: MusicBrainz

    /// One release with its tracklist (lengths), labels and genres.
    public func musicBrainzRelease(id: String) async -> CatalogRelease? {
        guard let d = await get("https://musicbrainz.org/ws/2/release/\(id)", [
            .init(name: "inc", value: "artist-credits+labels+recordings+genres"), .init(name: "fmt", value: "json")
        ]) else { return nil }
        return Self.parseMBRelease(d)
    }

    /// Releases MusicBrainz links to an Apple Music album (its "purchase for download" /
    /// "streaming" URL relationships). MusicBrainz stores these as music.apple.com/us/album/<id>.
    public func musicBrainzReleaseIDs(appleAlbumID: String) async -> [String] {
        guard let d = await get("https://musicbrainz.org/ws/2/url", [
            .init(name: "resource", value: "https://music.apple.com/us/album/\(appleAlbumID)"),
            .init(name: "inc", value: "release-rels"), .init(name: "fmt", value: "json")
        ]) else { return [] }
        return Self.parseMBURLReleaseIDs(d)
    }

    /// Releases with this barcode.
    public func musicBrainzReleases(barcode: String) async -> [CatalogRelease] {
        guard let d = await get("https://musicbrainz.org/ws/2/release", [
            .init(name: "query", value: "barcode:\(barcode)"), .init(name: "limit", value: "5"),
            .init(name: "fmt", value: "json")
        ]) else { return [] }
        return Self.parseMBSearch(d)
    }

    /// Releases holding a recording with this ISRC (album, compilations, singles…), as id + title.
    public func musicBrainzReleases(isrc: String) async -> [(id: String, title: String)] {
        guard let d = await get("https://musicbrainz.org/ws/2/isrc/\(isrc)", [
            .init(name: "inc", value: "releases"), .init(name: "fmt", value: "json")
        ]) else { return [] }
        return Self.parseMBISRC(d)
    }

    /// Release search. With an artist it's fielded (`release:"…" AND artist:"…"`); a raw
    /// `query` (the Fix Match sheet's text) searches everywhere.
    public func musicBrainzSearch(title: String, artist: String?) async -> [CatalogRelease] {
        await musicBrainzSearch(query: AlbumMatch.musicBrainzQuery(title: title, artist: artist))
    }

    public func musicBrainzSearch(query: String, limit: Int = 8) async -> [CatalogRelease] {
        guard let d = await get("https://musicbrainz.org/ws/2/release", [
            .init(name: "query", value: query), .init(name: "limit", value: String(limit)),
            .init(name: "fmt", value: "json")
        ]) else { return [] }
        return Self.parseMBSearch(d)
    }

    /// Cover Art Archive's front image for a release (500 px; `_1200` for hi-res).
    public static func coverArtURL(musicbrainzID: String, size: Int = 500) -> URL? {
        URL(string: "https://coverartarchive.org/release/\(musicbrainzID)/front-\(size)")
    }

    private func get(_ base: String, _ query: [URLQueryItem]) async -> Data? {
        guard var c = URLComponents(string: base) else { return nil }
        c.queryItems = query
        guard let url = c.url else { return nil }
        return await fetch(url)
    }
}

// MARK: - Parsing (static, tested offline against recorded responses)

extension CatalogClient {

    static func parseAppleLookup(_ data: Data) -> CatalogRelease? {
        guard let r = try? JSONDecoder().decode(AppleResponse.self, from: data),
              let c = r.results.first(where: { $0.wrapperType == "collection" }) else { return nil }
        let songs = r.results.filter { $0.wrapperType == "track" && ($0.kind ?? "song") == "song" }
        let ms = songs.compactMap(\.trackTimeMillis).reduce(0, +)
        // Only trust the summed length when every track reported one.
        let complete = !songs.isEmpty && songs.allSatisfy { $0.trackTimeMillis != nil }
        return c.release(duration: complete ? Double(ms) / 1000 : nil)
    }

    static func parseAppleSearch(_ data: Data) -> [CatalogRelease] {
        guard let r = try? JSONDecoder().decode(AppleResponse.self, from: data) else { return [] }
        return r.results.filter { $0.wrapperType == "collection" }.compactMap { $0.release(duration: nil) }
    }

    static func parseAppleArtists(_ data: Data) -> [(id: Int, name: String)] {
        guard let r = try? JSONDecoder().decode(AppleResponse.self, from: data) else { return [] }
        return r.results.compactMap { a in
            guard a.wrapperType == "artist", let id = a.artistId, let n = a.artistName else { return nil }
            return (id, n)
        }
    }

    static func parseMBRelease(_ data: Data) -> CatalogRelease? {
        guard let r = try? JSONDecoder().decode(MBRelease.self, from: data) else { return nil }
        let tracks = (r.media ?? []).flatMap { $0.tracks ?? [] }
        let count = (r.media ?? []).compactMap(\.trackCount).reduce(0, +)
        let lengths = tracks.compactMap(\.length)
        let complete = !tracks.isEmpty && lengths.count == tracks.count
        let genres = (r.genres ?? []).compactMap(\.name).prefix(2).joined(separator: ", ")
        return CatalogRelease(
            source: .musicbrainz, title: r.title ?? "", artist: MBCredit.joined(r.artistCredit),
            year: String((r.date ?? "").prefix(4)),
            trackCount: count > 0 ? count : (tracks.isEmpty ? nil : tracks.count),
            duration: complete ? Double(lengths.reduce(0, +)) / 1000 : nil,
            artworkURL: (r.coverArtArchive?.front ?? true) ? coverArtURL(musicbrainzID: r.id) : nil,
            musicbrainzID: r.id, label: r.labelInfo?.first?.label?.name,
            genre: genres.isEmpty ? nil : genres)
    }

    static func parseMBSearch(_ data: Data) -> [CatalogRelease] {
        guard let r = try? JSONDecoder().decode(MBSearch.self, from: data) else { return [] }
        return r.releases.compactMap { x in
            guard let title = x.title, !title.isEmpty else { return nil }
            let count = x.trackCount ?? (x.media ?? []).compactMap(\.trackCount).reduce(0, +)
            return CatalogRelease(
                source: .musicbrainz, title: title, artist: MBCredit.joined(x.artistCredit),
                year: String((x.date ?? "").prefix(4)), trackCount: count > 0 ? count : nil,
                artworkURL: coverArtURL(musicbrainzID: x.id), musicbrainzID: x.id,
                label: x.labelInfo?.first?.label?.name)
        }
    }

    static func parseMBURLReleaseIDs(_ data: Data) -> [String] {
        guard let r = try? JSONDecoder().decode(MBURL.self, from: data) else { return [] }
        return (r.relations ?? []).compactMap { $0.release?.id }.uniqued()
    }

    static func parseMBISRC(_ data: Data) -> [(id: String, title: String)] {
        guard let r = try? JSONDecoder().decode(MBISRC.self, from: data) else { return [] }
        var seen = Set<String>()
        return (r.recordings ?? []).flatMap { $0.releases ?? [] }.compactMap { rel in
            guard seen.insert(rel.id).inserted else { return nil }
            return (rel.id, rel.title ?? "")
        }
    }
}

// MARK: - Matcher

/// Finds the release an imported album really is.
///
/// 1. Exact ids from the files, in order: MusicBrainz album id → Apple catalogue id (`plID`,
///    iTunes Lookup, then MusicBrainz through its Apple Music URL link) → barcode/UPC →
///    ISRC → MusicBrainz release. Covers from iTunes, else Cover Art Archive.
/// 2. Only when the files carry no id: a fielded MusicBrainz search plus an iTunes search, each
///    hit scored by `MatchScore`. The best is applied only at ≥ `MatchScore.autoApply`.
public struct ReleaseMatcher: Sendable {
    public var client: CatalogClient

    public init(client: CatalogClient = CatalogClient()) { self.client = client }

    public func match(local: AlbumFingerprint, ids: AlbumIdentifiers) async -> AlbumMatchOutcome {
        if let (release, by) = await resolveExact(local: local, ids: ids) {
            return AlbumMatchOutcome(kind: .exact(by), release: release,
                                     score: MatchScore.score(local, release.fingerprint))
        }
        let ranked = await searchScored(local: local)
        guard let best = ranked.first else { return AlbumMatchOutcome(kind: .needsMatch, release: nil, score: nil) }
        switch best.score.verdict {
        case .apply:
            var r = best.release
            await complete(&r, local: local, alongside: ranked)
            return AlbumMatchOutcome(kind: .confident, release: r, score: best.score)
        case .suggest:
            return AlbumMatchOutcome(kind: .needsMatch, release: best.release, score: best.score)
        case .reject:
            return AlbumMatchOutcome(kind: .needsMatch, release: nil, score: best.score)
        }
    }

    // MARK: Exact ids

    public func resolveExact(local: AlbumFingerprint, ids: AlbumIdentifiers) async -> (CatalogRelease, AlbumMatchOutcome.MatchedBy)? {
        if let mbid = ids.musicbrainzAlbumID, let r = await client.musicBrainzRelease(id: mbid) {
            return (r, .musicbrainzID)
        }
        if let appleID = ids.appleAlbumID, var r = await client.appleAlbum(id: appleID, country: ids.storefront) {
            // The Apple album is exact; MusicBrainz adds the credits, label and genre.
            if let mb = await musicBrainzFor(apple: r, ids: ids) { r.attach(mb) }
            return (r, .appleID)
        }
        if let upc = ids.upc {
            let hits = await client.musicBrainzReleases(barcode: upc)
            if let best = bestExact(hits, local: local) {
                var r = best
                if let id = best.musicbrainzID, let full = await client.musicBrainzRelease(id: id) { r = full }
                if let apple = await client.appleAlbum(upc: upc, country: ids.storefront) { r.borrowArtwork(apple) }
                return (r, .barcode)
            }
            if let apple = await client.appleAlbum(upc: upc, country: ids.storefront) { return (apple, .barcode) }
        }
        if let r = await releaseForISRCs(ids.isrcs, target: local) { return (r, .isrc) }
        return nil
    }

    /// The MusicBrainz release for an exact Apple album: its URL link first, then the ISRCs.
    func musicBrainzFor(apple: CatalogRelease, ids: AlbumIdentifiers) async -> CatalogRelease? {
        guard let appleID = apple.appleAlbumID else { return nil }
        let linked = await client.musicBrainzReleaseIDs(appleAlbumID: appleID)
        var best: (CatalogRelease, Double)?
        for id in linked.prefix(3) {
            guard let r = await client.musicBrainzRelease(id: id) else { continue }
            let s = MatchScore.score(apple.fingerprint, r.fingerprint)
            if s.verdict == .apply, s.score > (best?.1 ?? 0) { best = (r, s.score) }
        }
        if let best { return best.0 }
        return await releaseForISRCs(ids.isrcs, target: apple.fingerprint)
    }

    /// A release holding these recordings whose shape matches `target`. With two ISRCs only the
    /// releases holding both are considered, which drops singles and most compilations.
    func releaseForISRCs(_ isrcs: [String], target: AlbumFingerprint) async -> CatalogRelease? {
        guard let first = isrcs.first else { return nil }
        var pool = await client.musicBrainzReleases(isrc: first)
        if isrcs.count > 1 {
            let second = Set(await client.musicBrainzReleases(isrc: isrcs[1]).map(\.id))
            let both = pool.filter { second.contains($0.id) }
            if !both.isEmpty { pool = both }
        }
        guard !pool.isEmpty else { return nil }
        let wanted = AlbumMatch.normalizedTitle(target.title)
        let ranked = pool.sorted {
            MatchScore.dice(AlbumMatch.normalizedTitle($0.title), wanted) >
            MatchScore.dice(AlbumMatch.normalizedTitle($1.title), wanted)
        }
        var best: (CatalogRelease, Double)?
        for cand in ranked.prefix(3) {
            guard let r = await client.musicBrainzRelease(id: cand.id) else { continue }
            let s = MatchScore.score(target, r.fingerprint)
            if s.verdict == .apply, s.score > (best?.1 ?? 0) { best = (r, s.score) }
        }
        return best?.0
    }

    /// Of several releases sharing an exact id (a barcode), the one closest to the files.
    func bestExact(_ hits: [CatalogRelease], local: AlbumFingerprint) -> CatalogRelease? {
        hits.filter { !MatchScore.artistPart(local.artist, $0.artist).veto }
            .max { MatchScore.score(local, $0.fingerprint).score < MatchScore.score(local, $1.fingerprint).score }
    }

    // MARK: Confidence search

    /// Text-search candidates scored against the files, best first. The top hits are looked up
    /// in full so their total running time counts too.
    public func searchScored(local: AlbumFingerprint) async -> [ScoredRelease] {
        let title = local.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return [] }
        let artist = local.artist.flatMap { AlbumMatch.isUsableArtist($0) ? $0 : nil }
        async let apple = appleHits(title: title, artist: artist)
        let mb = await client.musicBrainzSearch(title: title, artist: artist)
        let hits = mb + (await apple)
        return await rescoreTop(hits, local: local)
    }

    /// iTunes Search, plus the artist's album list when the search has no album with this title
    /// (Search omits Apple Music exclusives; Lookup doesn't).
    func appleHits(title: String, artist: String?, term: String? = nil) async -> [CatalogRelease] {
        let hits = await client.appleSearch(term ?? [artist, title].compactMap { $0 }.joined(separator: " "))
        guard let artist else { return hits }
        func agrees(_ r: CatalogRelease) -> Bool {
            MatchScore.titlePart(title, r.title) >= 0.5 && AlbumMatch.artistsMatch(r.artist, artist)
        }
        if hits.contains(where: agrees) { return hits }
        let extra = await client.appleArtistAlbums(artist: artist).filter { $0.trackCount ?? 0 > 1 && agrees($0) }
        return Array(extra.prefix(5)) + hits
    }

    /// The Fix Match text split into title and artist when it contains the album's artist
    /// ("Frank Ocean Blonde" → "Blonde" by "Frank Ocean"), so the search can be fielded.
    /// Free text in MusicBrainz matches words anywhere: singles titled "Frank Ocean" outrank Blonde.
    public static func splitQuery(_ query: String, artist: String?) -> (title: String, artist: String)? {
        guard let artist, AlbumMatch.isUsableArtist(artist),
              let r = query.range(of: artist, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let rest = (String(query[..<r.lowerBound]) + " " + String(query[r.upperBound...]))
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—:·/").union(.whitespaces))
        return rest.isEmpty ? nil : (rest, artist)
    }

    /// The Fix Match sheet's search, scored against the album when we know it. When the text
    /// contains the album's artist the MusicBrainz query is fielded; the release the files' ids
    /// point to (if any) is always offered.
    public func candidates(query: String, local: AlbumFingerprint?,
                           ids: AlbumIdentifiers = AlbumIdentifiers()) async -> [ScoredRelease] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let split = Self.splitQuery(q, artist: local?.artist)
        async let apple = appleHits(title: split?.title ?? q, artist: split?.artist, term: q)
        var hits: [CatalogRelease]
        if let split {
            hits = await client.musicBrainzSearch(title: split.title, artist: split.artist)
        } else {
            hits = await client.musicBrainzSearch(query: q)
        }
        hits += await apple
        if !ids.isEmpty, let (exact, _) = await resolveExact(local: local ?? AlbumFingerprint(title: q), ids: ids) {
            hits.removeAll { $0.id == exact.id }
            hits.insert(exact, at: 0)
        }
        guard let local else {
            let neutral = MatchScore.score(AlbumFingerprint(title: ""), AlbumFingerprint(title: ""))
            return hits.map { ScoredRelease(release: $0, score: neutral) }
        }
        return await rescoreTop(hits, local: local)
    }

    private func rescoreTop(_ hits: [CatalogRelease], local: AlbumFingerprint) async -> [ScoredRelease] {
        var scored = hits.map { ScoredRelease(release: $0, score: MatchScore.score(local, $0.fingerprint)) }
        scored.sort { $0.score.score > $1.score.score }
        // Full lookups for the two best plausible hits per source (MusicBrainz is ~1 req/s).
        var looked = [CatalogRelease.Source: Int]()
        for i in scored.indices where scored[i].score.verdict != .reject && scored[i].release.duration == nil {
            let src = scored[i].release.source
            guard looked[src, default: 0] < 2 else { continue }
            looked[src, default: 0] += 1
            let r = scored[i].release
            var full: CatalogRelease?
            switch src {
            case .musicbrainz: if let id = r.musicbrainzID { full = await client.musicBrainzRelease(id: id) }
            case .apple:       if let id = r.appleAlbumID { full = await client.appleAlbum(id: id) }
            }
            if var full {
                if full.artworkURL == nil { full.artworkURL = r.artworkURL }
                scored[i] = ScoredRelease(release: full, score: MatchScore.score(local, full.fingerprint))
            }
        }
        return scored.sorted { $0.score.score > $1.score.score }
    }

    /// A confident search hit, completed: an Apple hit gets its MusicBrainz release (credits);
    /// a MusicBrainz hit borrows an agreeing Apple hit's cover.
    private func complete(_ r: inout CatalogRelease, local: AlbumFingerprint, alongside ranked: [ScoredRelease]) async {
        switch r.source {
        case .apple:
            if let mb = await musicBrainzFor(apple: r, ids: AlbumIdentifiers()) { r.attach(mb) }
        case .musicbrainz:
            if let apple = ranked.first(where: {
                $0.release.source == .apple && $0.score.verdict == .apply
                    && MatchScore.score(r.fingerprint, $0.release.fingerprint).verdict == .apply
            }) { r.borrowArtwork(apple.release) }
        }
    }
}

// MARK: - Helpers

extension CatalogRelease {
    /// Keep this (exact) release's names and cover; take MusicBrainz's id, label and genre.
    mutating func attach(_ mb: CatalogRelease) {
        musicbrainzID = mb.musicbrainzID
        label = label ?? mb.label
        genre = genre ?? mb.genre
        if artworkURL == nil { artworkURL = mb.artworkURL }
        if duration == nil { duration = mb.duration }
    }

    /// iTunes covers are hi-res and nearly always there; Cover Art Archive images can 404.
    mutating func borrowArtwork(_ apple: CatalogRelease) {
        if let a = apple.artworkURL { artworkURL = a }
        appleAlbumID = appleAlbumID ?? apple.appleAlbumID
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] { var s = Set<Element>(); return filter { s.insert($0).inserted } }
}

private extension Array where Element == String? {
    func uniqued() -> [String?] {
        var out: [String?] = []
        for e in self where !out.contains(e) { out.append(e) }
        return out
    }
}

// MARK: - Wire formats

private struct AppleResponse: Decodable {
    struct Item: Decodable {
        var wrapperType: String?
        var kind: String?
        var artistId: Int?
        var collectionId: Int?
        var collectionName: String?
        var artistName: String?
        var trackCount: Int?
        var releaseDate: String?
        var primaryGenreName: String?
        var artworkUrl100: String?
        var trackTimeMillis: Int?

        func release(duration: TimeInterval?) -> CatalogRelease? {
            guard let name = collectionName, !name.isEmpty else { return nil }
            let art = artworkUrl100.map { $0.replacingOccurrences(of: "100x100bb", with: "1200x1200bb") }
            return CatalogRelease(
                source: .apple, title: name, artist: artistName ?? "",
                year: String((releaseDate ?? "").prefix(4)), trackCount: trackCount, duration: duration,
                artworkURL: art.flatMap(URL.init(string:)),
                appleAlbumID: collectionId.map(String.init), genre: primaryGenreName)
        }
    }
    var results: [Item]
}

private struct MBNameRef: Decodable { var name: String? }

private struct MBCredit: Decodable {
    var name: String?
    var joinphrase: String?
    var artist: MBNameRef?

    /// "Jay-Z & Kanye West" from the credit list and its join phrases.
    static func joined(_ credits: [MBCredit]?) -> String {
        guard let credits, !credits.isEmpty else { return "" }
        let hasJoins = credits.contains { $0.joinphrase != nil }
        if hasJoins {
            return credits.map { ($0.name ?? $0.artist?.name ?? "") + ($0.joinphrase ?? "") }.joined()
                .trimmingCharacters(in: .whitespaces)
        }
        return credits.compactMap { $0.name ?? $0.artist?.name }.joined(separator: ", ")
    }
}

private struct MBLabelInfo: Decodable { var label: MBNameRef? }

private struct MBRelease: Decodable {
    struct Track: Decodable { var length: Int?; var title: String? }
    struct Media: Decodable {
        var tracks: [Track]?
        var trackCount: Int?
        enum CodingKeys: String, CodingKey { case tracks; case trackCount = "track-count" }
    }
    struct CAA: Decodable { var front: Bool? }
    var id: String
    var title: String?
    var date: String?
    var artistCredit: [MBCredit]?
    var labelInfo: [MBLabelInfo]?
    var media: [Media]?
    var genres: [MBNameRef]?
    var coverArtArchive: CAA?
    enum CodingKeys: String, CodingKey {
        case id, title, date, media, genres
        case artistCredit = "artist-credit"
        case labelInfo = "label-info"
        case coverArtArchive = "cover-art-archive"
    }
}

private struct MBSearch: Decodable {
    struct Media: Decodable {
        var trackCount: Int?
        enum CodingKeys: String, CodingKey { case trackCount = "track-count" }
    }
    struct Release: Decodable {
        var id: String
        var title: String?
        var date: String?
        var trackCount: Int?
        var artistCredit: [MBCredit]?
        var labelInfo: [MBLabelInfo]?
        var media: [Media]?
        enum CodingKeys: String, CodingKey {
            case id, title, date, media
            case trackCount = "track-count"
            case artistCredit = "artist-credit"
            case labelInfo = "label-info"
        }
    }
    var releases: [Release]
}

private struct MBURL: Decodable {
    struct Rel: Decodable { struct R: Decodable { var id: String }; var release: R? }
    var relations: [Rel]?
}

private struct MBISRC: Decodable {
    struct Recording: Decodable {
        struct Rel: Decodable { var id: String; var title: String? }
        var releases: [Rel]?
    }
    var recordings: [Recording]?
}
