import Foundation

/// One logged listen: a track that was played, and for how long. The append-only
/// stream of these feeds the recap, stats, smart playlists and radio. Same shape on Mac and iPhone —
/// `StatsSync` ships these between devices as JSON.
public struct PlayEvent: Codable, Sendable {
    /// The album this track belonged to, when known — used to join back to live
    /// artwork and Bandcamp links at recap time.
    public var albumID: UUID?
    /// Denormalised so the log stays human-readable even if the album is later removed.
    public var albumTitle: String
    public var artist: String
    public var trackTitle: String
    public var date: Date
    /// Seconds actually elapsed on this track before moving on / stopping.
    public var seconds: Double
    /// Track length when known (0 if the stream never reported one).
    public var duration: Double
    /// The device that played it (`StatsSync.deviceID`). nil = this device (plays logged before
    /// sync existed, and new local plays). Optional, so older logs decode unchanged.
    public var device: String? = nil

    public init(albumID: UUID? = nil, albumTitle: String, artist: String, trackTitle: String, date: Date,
                seconds: Double, duration: Double, device: String? = nil) {
        self.albumID = albumID; self.albumTitle = albumTitle; self.artist = artist
        self.trackTitle = trackTitle; self.date = date; self.seconds = seconds
        self.duration = duration; self.device = device
    }

    /// A play counts as a real listen (not a skip) once it ran ≥30s or ≥half the track.
    public var isRealListen: Bool {
        seconds >= 30 || (duration > 0 && seconds / duration >= 0.5)
    }
}

/// The user's display identity for recaps/shares: a name and a (cropped) avatar. Synced
/// last-writer-wins by `StatsSync`; each app adds its own decoded `avatarImage`.
public struct Profile: Codable, Equatable, Sendable {
    public var name: String = ""
    /// Free-text "about" blurb shown on the profile screen.
    public var about: String = ""
    /// Square PNG data for the avatar, already cropped. Nil = no photo set.
    public var avatar: Data? = nil
    /// Last local edit — the profile syncs last-writer-wins across devices (StatsSync).
    public var updatedAt: Date? = nil

    public var hasName: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty }
    /// Nothing set yet (no name, no photo).
    public var isBlank: Bool { !hasName && avatar == nil }

    public init(name: String = "", about: String = "", avatar: Data? = nil, updatedAt: Date? = nil) {
        self.name = name; self.about = about; self.avatar = avatar; self.updatedAt = updatedAt
    }

    // Tolerant decode so profiles saved before `about`/`updatedAt` existed still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        about = try c.decodeIfPresent(String.self, forKey: .about) ?? ""
        avatar = try c.decodeIfPresent(Data.self, forKey: .avatar)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}
