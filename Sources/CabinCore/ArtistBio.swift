import Foundation

/// A fetched artist description with its provenance (for attribution).
public struct ArtistBio: Codable, Equatable, Sendable {
    public let text: String
    public let sourceName: String    // e.g. "Wikipedia"
    public let sourceURL: String?
    public init(text: String, sourceName: String, sourceURL: String?) {
        self.text = text; self.sourceName = sourceName; self.sourceURL = sourceURL
    }
}

/// Extra bio sources an app can plug into `ArtistBioService.bio` — ones that need app types
/// (a signed-in Bandcamp client, a user API key) and so can't live in this package.
public struct BioSources: Sendable {
    /// The artist's own page (e.g. their Bandcamp band-page bio): tried after Wikipedia. Also tried on a cached miss, since an earlier lookup may have run without it.
    public var own: (@Sendable () async -> ArtistBio?)?
    /// Tried last (e.g. Last.fm, when the user has a key).
    public var lastResort: (@Sendable () async -> ArtistBio?)?
    public init(own: (@Sendable () async -> ArtistBio?)? = nil,
                lastResort: (@Sendable () async -> ArtistBio?)? = nil) {
        self.own = own; self.lastResort = lastResort
    }
}

/// Disk-cached artist descriptions.
///
/// The hard part is making sure we surface the *right* entity, not a namesake or an unrelated
/// "Chanel Beads" product page. Two tiers:
///   1. Authoritative — resolve via MusicBrainz → Wikidata/Wikipedia ID links (only trusted when
///      the artist name matches exactly). No ambiguity when the link exists.
///   2. Guarded name lookup — fetch Wikipedia by name, and accept only if the page is a real
///      article (not a disambiguation) AND is clearly about a musical act: its description/extract
///      contains music words, or it mentions an album the user actually owns by that artist.
///      That album-title corroboration is what rules out a same-named non-music page.
/// If neither passes we return nil (a caller can fall back to the Bandcamp band-page bio).
public enum ArtistBioService {
    private static let musicWords = ["musician", "band", "singer", "rapper", "producer", "dj",
        "musical", "songwriter", "record producer", "duo", "composer", "instrumentalist",
        "recording artist", "girl group", "boy band", "rock group"]

    /// Cached-or-fetched bio for an artist. `ownedAlbumTitles` are album titles the user owns by
    /// this artist — used to corroborate a name-based Wikipedia match.
    @MainActor
    public static func bio(artist: String, ownedAlbumTitles: [String],
                           sources: BioSources = BioSources()) async -> ArtistBio? {
        let key = artist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        if let hit = BioStore.shared.cached(key) {
            if !hit.text.isEmpty { return hit }
            // Cached miss — but the artist's own page may not have been available back then.
            if let own = sources.own, let b = await own() {
                BioStore.shared.store(b, for: key)
                return b
            }
            return nil
        }
        let health = LookupHealth()
        let bio = await LookupHealth.$current.withValue(health) {
            await fetch(artist: artist, owned: ownedAlbumTitles, sources: sources)
        }
        // Remember a miss only when every source answered; offline, it's asked again next time.
        if bio != nil || !health.failed {
            BioStore.shared.store(bio ?? ArtistBio(text: "", sourceName: "", sourceURL: nil), for: key)
        }
        return bio
    }

    /// Cached-or-fetched description for an *album*: MusicBrainz release-group → Wikipedia, then a
    /// guarded Wikipedia name lookup. Used by the "About this album" panel when the
    /// source (e.g. Bandcamp) has no about text — so mainstream albums like Yeezus still get a blurb.
    @MainActor
    public static func albumDescription(artist: String, album: String) async -> ArtistBio? {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !t.isEmpty else { return nil }
        let key = "album::\(a.lowercased())::\(t.lowercased())"
        if let hit = BioStore.shared.cached(key) { return hit.text.isEmpty ? nil : hit }
        let health = LookupHealth()
        let bio = await LookupHealth.$current.withValue(health) { await fetchAlbum(artist: a, album: t) }
        if bio != nil || !health.failed {
            BioStore.shared.store(bio ?? ArtistBio(text: "", sourceName: "", sourceURL: nil), for: key)
        }
        return bio
    }

    private static func fetchAlbum(artist: String, album: String) async -> ArtistBio? {
        // Tier 1: authoritative ID chain (MusicBrainz release-group → Wikipedia).
        if let title = await wikipediaTitleViaMusicBrainz(album: album, artist: artist),
           let s = await summary(title: title), s.type != "disambiguation", !s.extract.isEmpty {
            return ArtistBio(text: s.extract, sourceName: "Wikipedia", sourceURL: s.page)
        }
        // Tier 2: guarded name lookup, using Wikipedia's "(… album)" disambiguation convention.
        for cand in ["\(album) (\(artist) album)", "\(album) (album)", album] {
            if let s = await summary(title: cand), s.type == "standard", !s.extract.isEmpty {
                let hay = (s.description + " " + s.extract).lowercased()
                if hay.contains("album") || hay.contains(" ep") || s.extract.localizedCaseInsensitiveContains(artist) {
                    return ArtistBio(text: s.extract, sourceName: "Wikipedia", sourceURL: s.page)
                }
            }
        }
        return nil
    }

    /// The enwiki article title for an album, resolved through MusicBrainz release-group ID links.
    private static func wikipediaTitleViaMusicBrainz(album: String, artist: String) async -> String? {
        guard let qa = artist.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let qr = album.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let j = await getJSON("https://musicbrainz.org/ws/2/release-group/?query=releasegroup:%22\(qr)%22%20AND%20artist:%22\(qa)%22&fmt=json") as? [String: Any],
              let groups = j["release-groups"] as? [[String: Any]] else { return nil }
        func creditMatches(_ g: [String: Any]) -> Bool {
            (g["artist-credit"] as? [[String: Any]] ?? []).contains {
                let n = ($0["name"] as? String) ?? (($0["artist"] as? [String: Any])?["name"] as? String)
                return n?.caseInsensitiveCompare(artist) == .orderedSame
            }
        }
        guard let match = groups.first(where: { ($0["title"] as? String)?.caseInsensitiveCompare(album) == .orderedSame && creditMatches($0) })
                ?? groups.first(where: creditMatches),
              let id = match["id"] as? String,
              let g = await getJSON("https://musicbrainz.org/ws/2/release-group/\(id)?inc=url-rels&fmt=json") as? [String: Any],
              let rels = g["relations"] as? [[String: Any]] else { return nil }
        for r in rels where (r["type"] as? String) == "wikipedia" {
            if let res = (r["url"] as? [String: Any])?["resource"] as? String, let t = wikiTitle(from: res) { return t }
        }
        for r in rels where (r["type"] as? String) == "wikidata" {
            if let res = (r["url"] as? [String: Any])?["resource"] as? String,
               let qid = res.split(separator: "/").last.map(String.init),
               let t = await enwikiTitle(fromWikidata: qid) { return t }
        }
        return nil
    }

    // MARK: Fetch pipeline

    private static func fetch(artist: String, owned: [String], sources: BioSources) async -> ArtistBio? {
        if let b = await resolveOne(artist, owned: owned) { return b }
        // Collaboration string ("A & B", "A, B x C") → try each member; return the first notable one.
        let parts = splitArtists(artist)
        if parts.count > 1 {
            for name in parts { if let b = await resolveOne(name, owned: owned) { return b } }
        }
        // The artist's own page, when the app supplies one (best for self-released artists).
        if let own = sources.own, let b = await own() { return b }
        if let last = sources.lastResort, let b = await last() { return b }
        return nil
    }

    /// Resolve a single artist name via the two Wikipedia tiers.
    private static func resolveOne(_ artist: String, owned: [String]) async -> ArtistBio? {
        // Tier 1: authoritative ID chain.
        if let title = await wikipediaTitleViaMusicBrainz(artist),
           let s = await summary(title: title), s.type != "disambiguation", !s.extract.isEmpty {
            return ArtistBio(text: s.extract, sourceName: "Wikipedia", sourceURL: s.page)
        }
        // Tier 2: guarded name lookup.
        if let s = await summary(title: artist), s.type == "standard", !s.extract.isEmpty {
            let hay = (s.description + " " + s.extract).lowercased()
            let isMusic = musicWords.contains { hay.contains($0) }
            let mentionsOwned = owned.contains { !$0.isEmpty && s.extract.localizedCaseInsensitiveContains($0) }
            if isMusic || mentionsOwned {
                return ArtistBio(text: s.extract, sourceName: "Wikipedia", sourceURL: s.page)
            }
        }
        return nil
    }

    /// Break a collaboration credit into individual artist names.
    private static func splitArtists(_ s: String) -> [String] {
        let seps = [" & ", ", ", " x ", " × ", " vs. ", " vs ", " feat. ", " feat ", " featuring ", " with "]
        var parts = [s]
        for sep in seps { parts = parts.flatMap { $0.components(separatedBy: sep) } }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 }
    }

    // MARK: Wikipedia

    private struct Summary { let type: String; let description: String; let extract: String; let page: String? }

    private static func summary(title: String) async -> Summary? {
        guard let enc = title.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let j = await getJSON("https://en.wikipedia.org/api/rest_v1/page/summary/\(enc)") as? [String: Any]
        else { return nil }
        let page = ((j["content_urls"] as? [String: Any])?["desktop"] as? [String: Any])?["page"] as? String
        return Summary(type: j["type"] as? String ?? "",
                       description: j["description"] as? String ?? "",
                       extract: j["extract"] as? String ?? "",
                       page: page)
    }

    /// The exact enwiki article title for an artist, resolved through MusicBrainz's ID links.
    private static func wikipediaTitleViaMusicBrainz(_ artist: String) async -> String? {
        guard let q = artist.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let j = await getJSON("https://musicbrainz.org/ws/2/artist/?query=artist:%22\(q)%22&fmt=json") as? [String: Any],
              let artists = j["artists"] as? [[String: Any]] else { return nil }
        // Only trust the ID link when the name matches exactly (avoids linking a namesake).
        guard let match = artists.first(where: { ($0["name"] as? String)?.caseInsensitiveCompare(artist) == .orderedSame }),
              let id = match["id"] as? String,
              let a = await getJSON("https://musicbrainz.org/ws/2/artist/\(id)?inc=url-rels&fmt=json") as? [String: Any],
              let rels = a["relations"] as? [[String: Any]] else { return nil }

        for r in rels where (r["type"] as? String) == "wikipedia" {
            if let res = (r["url"] as? [String: Any])?["resource"] as? String, let t = wikiTitle(from: res) { return t }
        }
        for r in rels where (r["type"] as? String) == "wikidata" {
            if let res = (r["url"] as? [String: Any])?["resource"] as? String,
               let qid = res.split(separator: "/").last.map(String.init),
               let t = await enwikiTitle(fromWikidata: qid) { return t }
        }
        return nil
    }

    private static func enwikiTitle(fromWikidata qid: String) async -> String? {
        guard let j = await getJSON("https://www.wikidata.org/wiki/Special:EntityData/\(qid).json") as? [String: Any],
              let entities = j["entities"] as? [String: Any],
              let entity = entities[qid] as? [String: Any],
              let sitelinks = entity["sitelinks"] as? [String: Any],
              let enwiki = sitelinks["enwiki"] as? [String: Any] else { return nil }
        return enwiki["title"] as? String
    }

    private static func wikiTitle(from resource: String) -> String? {
        guard let range = resource.range(of: "/wiki/") else { return nil }
        let slug = String(resource[range.upperBound...])
        return slug.removingPercentEncoding?.replacingOccurrences(of: "_", with: " ")
    }

    /// GET JSON. A 404 (no such page) is a definite miss; no response, 429 or 5xx is transient
    /// and marks the current lookup as failed so its empty result isn't cached.
    private static func getJSON(_ urlStr: String) async -> Any? {
        guard let url = URL(string: urlStr) else { return nil }
        // MusicBrainz allows ~1 request/second across the whole app — share the album matcher's
        // and the collection map's throttle rather than adding a burst on top of theirs.
        if url.host == "musicbrainz.org" { await MusicBrainzThrottle.shared.wait() }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(CabinHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let result = try? await URLSession.shared.data(for: req)
        if CabinHTTP.isTransient(result?.1) { LookupHealth.current?.markFailed(); return nil }
        guard let (data, resp) = result, let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}

/// UserDefaults-backed cache of artist bios. Stores misses (empty text) too, so a fruitless
/// lookup isn't repeated every time.
@MainActor
public final class BioStore {
    public static let shared = BioStore()
    private var map: [String: ArtistBio]
    private let key = "cabin.artistBios.v1"

    public init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let m = try? JSONDecoder().decode([String: ArtistBio].self, from: d) {
            map = m
        } else if let d = UserDefaults.standard.data(forKey: "yoin.artistBios.v2"),
                  let m = try? JSONDecoder().decode([String: ArtistBio].self, from: d) {
            // The iPhone app's older cache. Its Genius bios were already whole-name matched.
            map = m
            if let d = try? JSONEncoder().encode(map) { UserDefaults.standard.set(d, forKey: key) }
            UserDefaults.standard.removeObject(forKey: "yoin.artistBios.v2")
            UserDefaults.standard.set(true, forKey: "cabin.artistBios.geniusRecheck.v1")
        } else { map = [:] }
        // One-time: Genius bios are retired (Wikipedia covers them). Drop cached ones so the
        // artist is looked up again through Wikipedia and the app's own sources.
        let retired = "cabin.artistBios.geniusRetired.v1"
        if !UserDefaults.standard.bool(forKey: retired) {
            map = map.filter { $0.value.sourceName != "Genius" }
            if let d = try? JSONEncoder().encode(map) { UserDefaults.standard.set(d, forKey: key) }
            UserDefaults.standard.set(true, forKey: retired)
        }
    }

    public func cached(_ k: String) -> ArtistBio? { map[k] }

    public func store(_ bio: ArtistBio, for k: String) {
        map[k] = bio
        if let d = try? JSONEncoder().encode(map) { UserDefaults.standard.set(d, forKey: key) }
    }
}
