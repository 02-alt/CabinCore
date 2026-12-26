import Foundation

/// A device taking part in a transfer: a random id (never the hardware id) and a display name.
public struct TransferDevice: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public init(id: UUID, name: String) { self.id = id; self.name = name }
}

/// What the Mac offers: every album it can send, and every playlist. The iPhone fetches this
/// first, then asks for covers and files by album id and file index.
public struct LibraryManifest: Codable, Sendable, Equatable {
    /// Bump when the shape changes in a way an older reader can't ignore.
    public static let currentVersion = 1

    public var version: Int
    public var device: TransferDevice
    public var generatedAt: Date
    public var albums: [AlbumEntry]
    public var playlists: [PlaylistEntry]
    /// The sender's format choice (Settings › iPhone on the Mac): ask for
    /// `file.encoding(for: options)`. Absent from senders before 0.2.0, which only serve originals.
    public var options: TransferOptions?

    public init(version: Int = LibraryManifest.currentVersion, device: TransferDevice, generatedAt: Date = Date(),
                albums: [AlbumEntry], playlists: [PlaylistEntry], options: TransferOptions? = nil) {
        self.version = version; self.device = device; self.generatedAt = generatedAt
        self.albums = albums; self.playlists = playlists; self.options = options
    }

    public func album(_ id: UUID) -> AlbumEntry? { albums.first { $0.id == id } }

    /// Bytes of every album that has files, as originals.
    public var totalBytes: Int64 { albums.reduce(0) { $0 + $1.totalBytes } }
}

/// One album on offer.
public struct AlbumEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var source: PortableAlbumSource
    public var title: String
    public var artist: String
    /// The sender's duplicate key (see `PortableAlbum.dedupeKey`). `file:` keys are paths and
    /// mean nothing on another device; `AlbumMatcher` ignores them.
    public var dedupeKey: String
    /// `PortableAlbumCodec` JSON: the app's own album record without URLs or cover.
    public var metadata: Data
    /// The inline cover, fetched separately. `nil` when the album has none (a Bandcamp album's
    /// `artworkURL` is in `metadata`, and the receiver loads it like any other).
    public var cover: CoverEntry?
    /// The audio files in play order. Empty for a Bandcamp album the sender hasn't downloaded:
    /// it's listed so playlists can be remapped, but there's nothing to send.
    public var files: [FileEntry]
    /// One file stored as the album's `url` (a plain single-file import).
    public var singleFile: Bool
    /// SHA-256 over the files' names and sizes (`LibraryManifestBuilder.contentHash`).
    public var contentHash: String

    public init(id: UUID, source: PortableAlbumSource, title: String, artist: String, dedupeKey: String,
                metadata: Data, cover: CoverEntry?, files: [FileEntry], singleFile: Bool, contentHash: String) {
        self.id = id; self.source = source; self.title = title; self.artist = artist
        self.dedupeKey = dedupeKey; self.metadata = metadata; self.cover = cover
        self.files = files; self.singleFile = singleFile; self.contentHash = contentHash
    }

    /// Whether there are files to send.
    public var isTransferable: Bool { !files.isEmpty }

    /// Bytes of the original files.
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Rough bytes on the wire with the receiver's options (conversions are estimates).
    public func estimatedBytes(with options: TransferOptions) -> Int64 {
        files.reduce(0) { $0 + $1.estimatedSize(for: $1.encoding(for: options)) }
    }
}

/// The inline cover image.
public struct CoverEntry: Codable, Sendable, Equatable {
    public var size: Int64
    public var sha256: String
    public init(size: Int64, sha256: String) { self.size = size; self.sha256 = sha256 }
}

/// One audio file of an album.
public struct FileEntry: Codable, Sendable, Equatable {
    /// Position in the album's file list; the key for file requests.
    public var index: Int
    /// The file name on the sender, used as the name on the receiver.
    public var name: String
    public var size: Int64
    /// Lowercase hex SHA-256 of the original bytes, or empty when the sender hadn't hashed it
    /// yet (`FileBegin` always carries it).
    public var sha256: String
    public var format: AudioFormat

    public init(index: Int, name: String, size: Int64, sha256: String, format: AudioFormat) {
        self.index = index; self.name = name; self.size = size; self.sha256 = sha256; self.format = format
    }

    /// What the sender delivers for this file under `options`:
    /// - lossy sources (MP3, AAC, …) always go as they are;
    /// - "Save space" turns lossless into AAC 256;
    /// - otherwise WAV/AIFF become ALAC (lossless, about half the size);
    /// - FLAC and ALAC go as they are (FLAC → ALAC saves nothing).
    public func encoding(for options: TransferOptions) -> TransferEncoding {
        guard format.isLossless else { return .original }
        if options.saveSpace { return .aac256 }
        if format.isUncompressed && options.convertUncompressedToALAC { return .alac }
        return .original
    }

    /// The file name on the receiver for an encoding (`.m4a` for converted files).
    public func deliveredName(for encoding: TransferEncoding) -> String {
        guard encoding != .original else { return name }
        return ((name as NSString).deletingPathExtension as NSString).appendingPathExtension("m4a") ?? name
    }

    /// Estimated size after conversion. The exact size comes with the file (`FileBegin`).
    public func estimatedSize(for encoding: TransferEncoding) -> Int64 {
        switch encoding {
        case .original: return size
        case .alac: return size * 55 / 100
        case .aac256: return size * (format.isUncompressed ? 18 : 20) / 100
        }
    }
}

/// The container/codec of a file, as far as the sender knows.
public enum AudioFormat: String, Codable, Sendable {
    case flac, alac, wav, aiff, mp3, aac, ogg, opus
    /// An `.m4a`/`.mp4` whose codec wasn't probed: could be ALAC or AAC, treated as lossy so
    /// it's never re-encoded.
    case mpeg4
    case other

    /// Guess from the extension. Pass a probed format to `LibraryManifestBuilder` to tell ALAC
    /// from AAC inside `.m4a`.
    public init(fileExtension ext: String) {
        switch ext.lowercased() {
        case "flac": self = .flac
        case "wav", "wave": self = .wav
        case "aif", "aiff", "aifc": self = .aiff
        case "mp3": self = .mp3
        case "aac": self = .aac
        case "ogg", "oga": self = .ogg
        case "opus": self = .opus
        case "m4a", "mp4", "m4b": self = .mpeg4
        case "alac", "caf": self = .alac
        default: self = .other
        }
    }

    public var isLossless: Bool { [.flac, .alac, .wav, .aiff].contains(self) }
    public var isUncompressed: Bool { self == .wav || self == .aiff }
}

/// How a file is sent.
public enum TransferEncoding: String, Codable, Sendable {
    /// The sender's bytes, unchanged.
    case original
    /// Lossless Apple Lossless (from WAV/AIFF).
    case alac
    /// AAC at 256 kbps ("Save space").
    case aac256
}

/// The receiver's per-device choices. Defaults: send originals, WAV/AIFF → ALAC.
public struct TransferOptions: Codable, Sendable, Equatable {
    /// "Save space": lossless → AAC 256 (about a fifth of FLAC).
    public var saveSpace: Bool
    /// WAV/AIFF → ALAC: lossless and about half the size.
    public var convertUncompressedToALAC: Bool

    public init(saveSpace: Bool = false, convertUncompressedToALAC: Bool = true) {
        self.saveSpace = saveSpace; self.convertUncompressedToALAC = convertUncompressedToALAC
    }
}

/// One playlist or set on offer. `record` is the app's own playlist JSON; the receiver decodes
/// it and remaps album ids with `AlbumMatcher.remap(_:)`.
public struct PlaylistEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var kind: PortablePlaylistKind
    public var itemCount: Int
    public var isSmart: Bool
    /// The distinct albums it points at, in first-seen order — to offer "Get All".
    public var albumIDs: [UUID]
    public var record: Data

    public init(id: UUID, name: String, kind: PortablePlaylistKind, itemCount: Int, isSmart: Bool,
                albumIDs: [UUID], record: Data) {
        self.id = id; self.name = name; self.kind = kind; self.itemCount = itemCount
        self.isSmart = isSmart; self.albumIDs = albumIDs; self.record = record
    }
}
