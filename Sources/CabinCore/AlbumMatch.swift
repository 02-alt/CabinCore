import Foundation

/// The rules that decide whether a web search hit really is the album the user imported.
///
/// Auto-matching used to take the first search hit, so an import could pick up another album's
/// name, cover and credits. A hit is now applied only when both its title and its artist agree
/// with the album's own tags, after normalising away case, accents, punctuation, "feat." guests
/// and edition suffixes ("Deluxe", "Remastered", " - EP"…).
public enum AlbumMatch {

    /// True when a search hit (`title`/`artist`) is the album we're looking for. Both must agree;
    /// with no usable artist on our side nothing is accepted, since the title alone can't tell
    /// two albums apart.
    public static func accepts(title: String, artist: String, wantTitle: String, wantArtist: String?) -> Bool {
        guard let wantArtist, isUsableArtist(wantArtist) else { return false }
        let t = normalizedTitle(title)
        guard !t.isEmpty, t == normalizedTitle(wantTitle) else { return false }
        return artistsMatch(artist, wantArtist)
    }

    /// An artist we can match on — not blank or the import placeholder.
    public static func isUsableArtist(_ s: String) -> Bool {
        let n = normalizedArtist(s)
        return !n.isEmpty && n != "unknown artist"
    }

    /// Artists agree when they're equal after normalising, or one side is exactly one member
    /// of the other's collaboration ("A & B" vs "A").
    public static func artistsMatch(_ a: String, _ b: String) -> Bool {
        let x = normalizedArtist(a), y = normalizedArtist(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        return members(a).contains(y) || members(b).contains(x)
    }

    /// Per-track credits may fall back to the track's position only when the matched release has
    /// exactly as many tracks as the album. On another edition (bonus tracks, a different
    /// running order) positions don't line up and the credits land on the wrong songs.
    public static func positionFallbackAllowed(albumTrackCount: Int?, releaseTrackCount: Int) -> Bool {
        guard let albumTrackCount, albumTrackCount > 0 else { return false }
        return albumTrackCount == releaseTrackCount
    }

    /// A fielded MusicBrainz release query (`release:"…" AND artist:"…"`), so the search looks at
    /// the right fields instead of matching the words anywhere.
    public static func musicBrainzQuery(title: String, artist: String?) -> String {
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var q = "release:" + quoted(title)
        if let artist, isUsableArtist(artist) { q += " AND artist:" + quoted(artist) }
        return q
    }

    // MARK: Normalising

    /// Words that mark an edition of the same album rather than a different one. A bracketed
    /// or dash suffix containing one of these is dropped. "Version" is deliberately absent:
    /// "Fearless (Taylor's Version)" is a different recording from "Fearless".
    private static let editionWords: [String] = [
        "deluxe", "remaster", "remastered", "remasters", "expanded", "edition", "anniversary",
        "bonus", "explicit", "clean", "reissue", "feat", "ft", "featuring", "single", "ep"
    ]

    public static func normalizedTitle(_ s: String) -> String {
        var t = fold(s)
        // Bracketed edition suffixes: "(Deluxe Edition)", "[Remastered 2011]", "(feat. X)".
        t = strippingBrackets(t)
        // Dash suffixes: "Title - EP", "Title - Single", "Title - Deluxe Edition".
        if let r = t.range(of: " - ", options: .backwards) {
            let tail = String(t[r.upperBound...])
            if hasEditionWord(tail) { t = String(t[..<r.lowerBound]) }
        }
        let simple = simplify(t)
        // An all-punctuation title (Sigur Rós's "( )") compares as written, spaces collapsed.
        return simple.isEmpty ? fold(s).split(whereSeparator: \.isWhitespace).joined(separator: " ") : simple
    }

    public static func normalizedArtist(_ s: String) -> String {
        var a = fold(s)
        // Drop guests: "Calvin Harris feat. Rihanna" → "calvin harris".
        for sep in [" feat. ", " feat ", " ft. ", " ft ", " featuring "] {
            if let r = a.range(of: sep) { a = String(a[..<r.lowerBound]) }
        }
        a = strippingBrackets(a)
        a = simplify(a)
        if a.hasPrefix("the ") { a.removeFirst(4) }
        return a
    }

    private static func members(_ s: String) -> [String] {
        var parts = [fold(s)]
        for sep in [" & ", ", ", " x ", " × ", " and ", " with ", " / "] {
            parts = parts.flatMap { $0.components(separatedBy: sep) }
        }
        return parts.map(normalizedArtist).filter { !$0.isEmpty }
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Remove (…) / […] groups that hold an edition word.
    private static func strippingBrackets(_ s: String) -> String {
        let ns = s as NSString
        let matches = bracketGroup.matches(in: s, range: NSRange(location: 0, length: ns.length))
        var out = s
        // Back to front so earlier ranges stay valid.
        for m in matches.reversed() where hasEditionWord(ns.substring(with: m.range(at: 1))) {
            out = (out as NSString).replacingCharacters(in: m.range, with: " ")
        }
        return out
    }

    private static let bracketGroup = try! NSRegularExpression(pattern: #"[(\[]([^()\[\]]*)[)\]]"#)

    private static func hasEditionWord(_ s: String) -> Bool {
        let words = simplify(s).split(separator: " ").map(String.init)
        return words.contains { w in editionWords.contains(w) || w.hasPrefix("remaster") }
    }

    /// Letters and digits only, single-spaced; "&" reads as "and". Apple Music's folder names
    /// swap ":" and "/" for "_", which this also absorbs.
    private static func simplify(_ s: String) -> String {
        let spaced = s.replacingOccurrences(of: "&", with: " and ")
        var out = ""
        var lastWasSpace = true
        for ch in spaced {
            if ch.isLetter || ch.isNumber {
                out.append(ch); lastWasSpace = false
            } else if ch == "'" {
                continue   // "Don't" ≡ "Dont"
            } else if !lastWasSpace {
                out.append(" "); lastWasSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

/// Serialises MusicBrainz requests to stay within its ~1 request/second limit. Shared by every
/// MusicBrainz caller (album matching, the collection map, artist bios) so they can't add up.
///
/// Each caller reserves the next free slot before it sleeps, so callers that arrive together
/// (the actor is re-entered while one sleeps) are spaced out instead of all firing at once.
public actor MusicBrainzThrottle {
    public static let shared = MusicBrainzThrottle()
    private var next = Date(timeIntervalSince1970: 0)
    public func wait() async {
        let now = Date()
        let slot = max(now, next)
        next = slot.addingTimeInterval(1.1)
        let delay = slot.timeIntervalSince(now)
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
    }
}
