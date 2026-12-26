import Foundation

/// What we know about one album, on either side of a match: the user's files, or a release in
/// a catalogue. Unknown fields stay nil and score as neutral (half credit).
public struct AlbumFingerprint: Equatable, Sendable {
    public var title: String
    public var artist: String?
    public var trackCount: Int?
    /// Total running time in seconds.
    public var duration: TimeInterval?
    public var year: Int?

    public init(title: String, artist: String? = nil, trackCount: Int? = nil,
                duration: TimeInterval? = nil, year: Int? = nil) {
        self.title = title
        self.artist = artist
        self.trackCount = trackCount.flatMap { $0 > 0 ? $0 : nil }
        self.duration = duration.flatMap { $0 > 0 ? $0 : nil }
        self.year = year
    }

    /// The year at the start of a date string ("1997", "1997-05-21", "1997-05-21T07:00:00Z").
    public static func year(from s: String?) -> Int? {
        guard let s, s.count >= 4, let y = Int(s.prefix(4)), (1900...2100).contains(y) else { return nil }
        return y
    }
}

/// How confident we are that a catalogue release is the album the user has. Used only when the
/// files carry no exact id (see `AlbumIdentifiers`); an exact-id hit doesn't need scoring.
///
/// Weights: artist .35 · title .25 · track count .20 · total duration .15 · year .05.
/// - ≥ `autoApply` (.85) the match is applied automatically (filling blanks only).
/// - Anything lower is never applied: the album is marked "Needs match", and a hit at or above
///   `suggest` (.60) is offered first in the Fix Match sheet.
/// - An artist that clearly disagrees vetoes the match outright (AM by Arctic Monkeys is not
///   AM by Wilco, however well the rest lines up).
public enum MatchScore {
    public static let autoApply = 0.85
    public static let suggest = 0.60

    public enum Verdict: String, Sendable { case apply, suggest, reject }

    public struct Result: Equatable, Sendable {
        public var score: Double
        public var verdict: Verdict
        public var artist: Double, title: Double, tracks: Double, duration: Double, year: Double
    }

    static let wArtist = 0.35, wTitle = 0.25, wTracks = 0.20, wDuration = 0.15, wYear = 0.05

    public static func score(_ local: AlbumFingerprint, _ release: AlbumFingerprint) -> Result {
        let (artist, veto) = artistPart(local.artist, release.artist)
        let title = titlePart(local.title, release.title)
        let tracks = trackPart(local.trackCount, release.trackCount)
        let duration = durationPart(local.duration, release.duration)
        let year = yearPart(local.year, release.year)
        let s = wArtist * artist + wTitle * title + wTracks * tracks + wDuration * duration + wYear * year
        let score = (s * 1000).rounded() / 1000
        let verdict: Verdict = veto ? .reject : score >= autoApply ? .apply : score >= suggest ? .suggest : .reject
        return Result(score: score, verdict: verdict, artist: artist, title: title,
                      tracks: tracks, duration: duration, year: year)
    }

    // MARK: Parts (each 0…1)

    /// 1 when the artists agree (`AlbumMatch.artistsMatch`), else their word overlap. Below .5
    /// it's a different artist and vetoes. No usable artist on our side scores 0 without a veto,
    /// so such an album can be suggested but never applied on its own.
    static func artistPart(_ mine: String?, _ theirs: String?) -> (Double, veto: Bool) {
        guard let mine, AlbumMatch.isUsableArtist(mine) else { return (0, false) }
        guard let theirs, AlbumMatch.isUsableArtist(theirs) else { return (0, false) }
        if AlbumMatch.artistsMatch(mine, theirs) { return (1, false) }
        let d = dice(AlbumMatch.normalizedArtist(mine), AlbumMatch.normalizedArtist(theirs))
        return d < 0.5 ? (0, true) : (d, false)
    }

    /// 1 for the same title once edition suffixes are gone ("Abbey Road (Remastered)"), else the
    /// word overlap ("OK Computer" vs "OK Computer OKNOTOK 1997 2017" = .57).
    static func titlePart(_ mine: String, _ theirs: String) -> Double {
        let a = AlbumMatch.normalizedTitle(mine), b = AlbumMatch.normalizedTitle(theirs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return a == b ? 1 : dice(a, b)
    }

    /// Same count = 1; one off (a hidden or bonus track) = .5; else 0. Unknown = .5.
    static func trackPart(_ a: Int?, _ b: Int?) -> Double {
        guard let a, let b else { return 0.5 }
        switch abs(a - b) {
        case 0: return 1
        case 1: return 0.5
        default: return 0
        }
    }

    /// Within 3% = 1, within 6% = .5, else 0. Unknown = .5.
    static func durationPart(_ a: TimeInterval?, _ b: TimeInterval?) -> Double {
        guard let a, let b, a > 0, b > 0 else { return 0.5 }
        let rel = abs(a - b) / max(a, b)
        return rel <= 0.03 ? 1 : rel <= 0.06 ? 0.5 : 0
    }

    /// Same year = 1, a year apart = .5, else 0 (a remaster's year often differs; it's weighted
    /// lightly for that reason). Unknown = .5.
    static func yearPart(_ a: Int?, _ b: Int?) -> Double {
        guard let a, let b else { return 0.5 }
        switch abs(a - b) {
        case 0: return 1
        case 1: return 0.5
        default: return 0
        }
    }

    /// Sørensen–Dice overlap of two already-normalised strings' words.
    static func dice(_ a: String, _ b: String) -> Double {
        let x = Set(a.split(separator: " ")), y = Set(b.split(separator: " "))
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return 2 * Double(x.intersection(y).count) / Double(x.count + y.count)
    }
}
