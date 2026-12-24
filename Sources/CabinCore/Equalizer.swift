import Foundation

/// A named 10-band graphic-EQ curve (gains in dB at ISO octave centres).
public struct EQPreset: Equatable, Identifiable, Sendable {
    public let name: String
    public let gains: [Float]
    /// One plain line under the name on the Equalizer page: where it comes from, what it does.
    public var note: String
    public var id: String { name }
    public var isFlat: Bool { gains.allSatisfy { abs($0) < 0.01 } }

    public init(name: String, gains: [Float], note: String = "") {
        self.name = name
        self.gains = gains
        self.note = note
    }
}

/// One album's remembered EQ ("Keep for this album"): a preset name, or "Album" for its own curve.
public struct AlbumEQ: Codable, Equatable, Sendable {
    public var preset: String
    public var gains: [Float]
    public init(preset: String, gains: [Float]) {
        self.preset = preset
        self.gains = gains
    }
}

/// The equalizer's bands and preset library, the same on the Mac and the iPhone (mirrors
/// Sources/Yoin/AudioEQ.swift on the iOS branches until the iPhone app adopts CabinCore).
public enum EQ {
    public static let bands: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    /// The bands in plain words, for the info row under the curve.
    public static let bandNames = ["Sub", "Bass", "Punch", "Warmth", "Body", "Voices", "Presence", "Clarity", "Sparkle", "Air"]
    public static let bandHints = ["rumble you feel", "thump & kick", "bass guitar body", "fullness", "boxy, wooden",
                                   "vocals & snare", "bite & attack", "edge", "cymbals & s-sounds", "shimmer & space"]

    public static let flat = EQPreset(name: "Flat", gains: Array(repeating: 0, count: 10))
    /// Simple sound shapes (kept for Settings and saved choices; listed last under Classic sounds).
    public static let presets: [EQPreset] = [
        flat,
        EQPreset(name: "Bass Boost", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0],       note: "Simple shape · more low end"),
        EQPreset(name: "Treble",     gains: [0, 0, 0, 0, 0, 0, 1, 2, 3, 4],       note: "Simple shape · more top end"),
        EQPreset(name: "Vocal",      gains: [-2, -1, 0, 1, 3, 3, 2, 1, 0, -1],    note: "Simple shape · voices forward"),
        EQPreset(name: "Loudness",   gains: [5, 4, 2, 0, -1, -1, 0, 2, 4, 5],     note: "Simple shape · fuller at low volume"),
    ]
    /// Styles of music (also what "Auto" picks from an album's Bandcamp tags).
    /// Bands: 32 · 64 · 125 · 250 · 500 · 1k · 2k · 4k · 8k · 16k Hz.
    public static let styles: [EQPreset] = [
        EQPreset(name: "Rock", gains: [4, 3, 1, -1, -1, 0, 1, 2, 3, 3], note: "Kick and guitar bite"),
        EQPreset(name: "Pop", gains: [2, 1, 0, 1, 2, 2, 1, 0, 1, 2], note: "Voices forward, a little sheen"),
        EQPreset(name: "Hip-Hop", gains: [6, 5, 3, 1, -1, -1, 1, 1, 2, 2], note: "Sub and kick, clear voice"),
        EQPreset(name: "Electronic", gains: [5, 4, 2, 0, -2, 0, 1, 2, 4, 4], note: "Deep low end, crisp top"),
        EQPreset(name: "Jazz", gains: [3, 2, 1, 1, -1, -1, 0, 1, 2, 2], note: "Warm bass, airy cymbals"),
        EQPreset(name: "Classical", gains: [2, 1, 0, 0, -1, -1, 0, 1, 2, 3], note: "Gentle lift at both ends"),
        EQPreset(name: "Folk", gains: [1, 2, 2, 1, 0, 0, 2, 3, 2, 1], note: "Body and string detail"),
        EQPreset(name: "Metal", gains: [5, 4, 2, -1, -3, -1, 2, 4, 4, 3], note: "Scooped mids, chug and edge"),
        EQPreset(name: "R&B", gains: [3, 5, 3, 1, -1, 0, 1, 1, 2, 1], note: "Round bass, smooth voice"),
        EQPreset(name: "Lo-fi", gains: [2, 3, 3, 2, 1, 0, -2, -4, -6, -8], note: "Warm and dusty, soft highs"),
        EQPreset(name: "Spoken", gains: [-6, -4, -2, 0, 2, 3, 3, 2, 0, -2], note: "Podcasts and talk: voice, no rumble"),
    ]
    /// Classic sounds: well-known curves people already know, from players and headphones.
    public static let classics: [EQPreset] = [
        // Winamp 2's built-in presets, exact (as carried over in Audacious:
        // https://gist.github.com/kra3/9781800). Same 10 centres as ours; Winamp's "0" is +0.375.
        EQPreset(name: "Large Hall",  gains: [6.375, 6.375, 3.75, 3.75, 0.375, -3, -3, -3, 0.375, 0.375],
                 note: "Winamp classic · big and roomy"),
        EQPreset(name: "Club",        gains: [0.375, 0.375, 2.25, 3.75, 3.75, 3.75, 2.25, 0.375, 0.375, 0.375],
                 note: "Winamp classic · mids up front"),
        EQPreset(name: "Live",        gains: [-3, 0.375, 2.625, 3.375, 3.75, 3.75, 2.625, 1.875, 1.875, 1.5],
                 note: "Winamp classic · like being in the room"),
        EQPreset(name: "Party",       gains: [4.5, 4.5, 0.375, 0.375, 0.375, 0.375, 0.375, 0.375, 4.5, 4.5],
                 note: "Winamp classic · loud lows and highs"),
        EQPreset(name: "Dance",       gains: [6, 4.5, 1.5, 0, 0, -3.75, -4.5, -4.5, 0, 0],
                 note: "Winamp classic · big low end"),
        EQPreset(name: "Soft Rock",   gains: [2.625, 2.625, 1.5, -0.375, -2.625, -3.375, -2.25, -0.375, 1.875, 5.625],
                 note: "Winamp classic · gentle, open top"),
        EQPreset(name: "Full Bass & Treble", gains: [4.5, 3.75, 0.375, -4.5, -3, 1.125, 5.25, 6.75, 7.5, 7.5],
                 note: "Winamp classic · both ends up"),
        EQPreset(name: "Headphones",  gains: [3, 6.75, 3.375, -2.25, -1.5, 1.125, 3, 6, 7.875, 9],
                 note: "Winamp classic · for laptops and earbuds"),
        // Nothing Headphone (1) Pro's genre EQs, made with Metropolis Studios
        // (https://nothing.community/d/63307). Nothing doesn't publish the values: these curves are
        // our APPROXIMATIONS of each profile's described character, not Nothing's exact settings.
        EQPreset(name: "Neo-Jazz",       gains: [3, 2, 1, 0, -1, 0, 1, 2, 2, 1.5],
                 note: "After Nothing × Metropolis · warm, airy"),
        EQPreset(name: "British Rock",   gains: [4, 3, 1, -1, -1.5, 0, 2, 3, 2.5, 2],
                 note: "After Nothing × Metropolis · punchy guitars"),
        EQPreset(name: "Bass Music",     gains: [7, 6, 3, 0, -1, -1, 0, 1, 1, 1],
                 note: "After Nothing × Metropolis · deep sub"),
        EQPreset(name: "Grime & UK Rap", gains: [6, 5, 2, -1, -1, 1, 3, 2, 1, 0],
                 note: "After Nothing × Metropolis · sub and clear bars"),
        // The Harman over-ear target (Olive & Welti's listener research): a ~+6 dB bass shelf below
        // ~100 Hz, flat mids, a gentle treble roll-off. An approximation of its shape on our bands.
        EQPreset(name: "Harman",      gains: [5, 5, 4, 1.5, 0, 0, 0, 0, -1, -2],
                 note: "Harman research · the curve most listeners prefer"),
    ]
    /// Classic sounds as listed: the well-known curves, then the simple shapes (Flat has its own row).
    public static var classicList: [EQPreset] { classics + presets.dropFirst() }
    public static let all: [EQPreset] = presets + styles + classics

    public static func preset(named name: String) -> EQPreset { all.first { $0.name == name } ?? flat }

    /// Bandcamp tag keywords → style, checked in this order for each tag (the album's first tag
    /// that matches wins), so "jazz piano" is Jazz and "synthpop" is Pop.
    private static let styleKeys: [(style: String, keys: [String])] = [
        ("Lo-fi",      ["lo-fi", "lofi", "lo fi", "chillhop"]),
        ("Spoken",     ["spoken", "podcast", "audiobook", "poetry", "comedy"]),
        ("Metal",      ["metal", "doom", "sludge", "grind", "djent", "deathcore"]),
        ("Hip-Hop",    ["hip hop", "hip-hop", "hiphop", "rap", "trap", "boom bap", "grime", "drill"]),
        ("R&B",        ["r&b", "rnb", "soul", "funk", "gospel", "motown"]),
        ("Jazz",       ["jazz", "bebop", "swing", "big band"]),
        ("Classical",  ["classical", "orchestra", "chamber", "opera", "baroque", "piano", "ambient", "drone", "modern composition"]),
        ("Folk",       ["folk", "acoustic", "singer-songwriter", "country", "americana", "bluegrass"]),
        ("Pop",        ["pop"]),
        ("Rock",       ["rock", "punk", "indie", "grunge", "shoegaze", "emo", "hardcore", "noise"]),
        ("Electronic", ["electronic", "techno", "house", "edm", "dubstep", "drum and bass", "dnb", "jungle", "idm",
                        "trance", "electro", "dance", "garage", "breakbeat", "synth", "bass music", "footwork"]),
    ]

    /// The style matching an album's genre tags (comma-separated, as stored), or nil.
    public static func style(forGenre genre: String) -> EQPreset? {
        for tag in genre.lowercased().split(separator: ",") {
            let t = tag.trimmingCharacters(in: .whitespaces)
            if let hit = styleKeys.first(where: { $0.keys.contains { t.contains($0) } }) {
                return preset(named: hit.style)
            }
        }
        return nil
    }

    /// Pick a preset from an album's genre tags (the "Auto" mode); Flat when nothing matches.
    public static func auto(forGenre genre: String) -> EQPreset { style(forGenre: genre) ?? flat }

    /// What a preset is called on screen: "Auto · Folk" names the style the album's tags matched.
    public static func label(_ preset: String, genre: String?) -> String {
        guard preset == "Auto" else { return preset }
        guard let style = genre.flatMap(style(forGenre:)) else { return "Auto" }
        return "Auto · \(style.name)"
    }
}
