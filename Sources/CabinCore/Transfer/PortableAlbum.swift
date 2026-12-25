import Foundation

/// Where an album came from, in the terms both apps share. The app's own `Album.Source`
/// maps onto this (`.local` → `.imported`).
public enum PortableAlbumSource: String, Codable, Sendable {
    case imported, bandcamp
}

/// What an app's `Album` model must expose so it can travel between devices (CloudKit's
/// "Songs from your Mac" and the Wi-Fi transfer).
///
/// Each app keeps its own `Album` struct (they carry SwiftUI/AppKit/UIKit bits) and conforms
/// it in an app-side extension. The wire shape is the app's own `Codable` JSON with the
/// device-specific fields stripped: both apps use the same keys, and the decoder ignores
/// keys it doesn't know, so a Mac album decodes on the iPhone.
public protocol PortableAlbum: Codable, Identifiable where ID == UUID {
    var id: UUID { get }
    var title: String { get }
    var artist: String { get }
    /// A plain single-file import.
    var url: URL? { get set }
    /// The files of a multi-track import or a Bandcamp download, in play order.
    var localTracks: [URL]? { get set }
    /// The cover inline in the library index. It travels separately (it can be megabytes).
    var artworkData: Data? { get set }
    /// The app's duplicate key: `bc:<itemURL>`, `file:<path>` or `ta:<title>|<artist>`.
    var dedupeKey: String { get }
    var portableSource: PortableAlbumSource { get }
}

/// Encodes an album without its file URLs and cover, and rebuilds one around files written on
/// the receiving device. Shared by CloudSync (one CKRecord per album) and the Wi-Fi transfer
/// (`AlbumEntry.metadata`).
public enum PortableAlbumCodec {
    /// The album's JSON with `url`, `localTracks` and `artworkData` cleared, plus the cover
    /// bytes it had, if any.
    public struct Encoded: Sendable {
        public var metadata: Data
        public var artwork: Data?
    }

    /// The audio files backing an album, in play order.
    public static func audioURLs<A: PortableAlbum>(of album: A) -> [URL] {
        if let tracks = album.localTracks, !tracks.isEmpty { return tracks }
        if let u = album.url { return [u] }
        return []
    }

    /// Whether this is a plain single-file import (`url`) rather than a list of tracks.
    public static func isSingleFile<A: PortableAlbum>(_ album: A) -> Bool {
        album.url != nil && (album.localTracks?.isEmpty ?? true)
    }

    /// Strip the device-specific fields and encode. Same encoder settings CloudSync has always
    /// used (default `JSONEncoder`), so existing records keep decoding.
    public static func encode<A: PortableAlbum>(_ album: A) throws -> Encoded {
        var portable = album
        portable.url = nil
        portable.localTracks = nil
        let art = portable.artworkData
        portable.artworkData = nil
        return Encoded(metadata: try JSONEncoder().encode(portable), artwork: art)
    }

    /// Decode portable metadata and point it at files already on this device. The album keeps
    /// its id, so playlist and now-playing references stay valid.
    /// - Parameter singleFile: what the sender said; `nil` means "one file → single file".
    public static func decode<A: PortableAlbum>(_ type: A.Type, metadata: Data, artwork: Data?,
                                                files: [URL], singleFile: Bool?) throws -> A {
        var album = try JSONDecoder().decode(A.self, from: metadata)
        if let artwork { album.artworkData = artwork }
        attach(files, singleFile: singleFile, to: &album)
        return album
    }

    /// Point an album at its files: `url` for a single-file import, `localTracks` otherwise.
    public static func attach<A: PortableAlbum>(_ files: [URL], singleFile: Bool?, to album: inout A) {
        let single = singleFile ?? (files.count == 1)
        if single, let only = files.first {
            album.url = only
            album.localTracks = nil
        } else {
            album.url = nil
            album.localTracks = files.isEmpty ? nil : files
        }
    }
}

// MARK: - Playlists

/// What kind of collection a playlist record is. Mirrors the apps' `PlaylistKind`.
public enum PortablePlaylistKind: String, Codable, Sendable {
    case playlist, set
}

/// What an app's `Playlist` model must expose to be sent to another device. Album references
/// (`albumID` on tracks, `id` on set members) are remapped on arrival, because the same
/// Bandcamp album can have a different UUID on each device.
public protocol PortablePlaylist: Codable, Identifiable where ID == UUID {
    var id: UUID { get }
    var name: String { get }
    var portableKind: PortablePlaylistKind { get }
    /// Tracks for a playlist, albums for a set.
    var itemCount: Int { get }
    /// True for auto-generated playlists the receiver recomputes from its own history.
    var isSmart: Bool { get }
    /// Every album the record points at, in order, possibly with repeats.
    var referencedAlbumIDs: [UUID] { get }
    /// Replace each album reference with `map(old)`, leaving it alone when that's `nil`.
    mutating func remapAlbumIDs(_ map: (UUID) -> UUID?)
}
