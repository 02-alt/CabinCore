import CryptoKit
import Foundation

/// Streaming SHA-256 of files and data, as lowercase hex.
public enum FileDigest {
    public static func sha256(of url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().hex
    }

    public static func sha256(of data: Data) -> String { SHA256.hash(data: data).hex }
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Remembers file hashes by path, size and modification date, so building the manifest again
/// only hashes files that changed. Hashing a 1.5 GB album takes seconds; the cache makes the
/// second manifest instant. Thread-safe; `save(to:)` persists it between launches.
public final class FileHashCache: @unchecked Sendable {
    private struct Key: Hashable, Codable { var path: String; var size: Int64; var modified: Double }
    private struct Item: Codable { var key: Key; var sha256: String }

    private let lock = NSLock()
    private var items: [String: Item] = [:]

    public init() {}

    /// Load a saved cache; a missing or unreadable file gives an empty one.
    public convenience init(contentsOf url: URL) {
        self.init()
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Item].self, from: data) {
            for item in saved { items[item.key.path] = item }
        }
    }

    public func save(to url: URL) throws {
        let snapshot = lock.withLock { Array(items.values) }
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }

    /// Size, and SHA-256 only if it's already cached for this exact file version (no hashing).
    public func cachedDigest(of url: URL) throws -> (size: Int64, sha256: String?) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = Key(path: url.path, size: size, modified: modified)
        let hit = lock.withLock { items[url.path] }
        return (size, hit?.key == key ? hit?.sha256 : nil)
    }

    /// Size and SHA-256 of a file, hashing only when it changed since last time.
    public func digest(of url: URL) throws -> (size: Int64, sha256: String) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = Key(path: url.path, size: size, modified: modified)
        if let hit = lock.withLock({ items[url.path] }), hit.key == key { return (size, hit.sha256) }
        let sha = try FileDigest.sha256(of: url)
        lock.withLock { items[url.path] = Item(key: key, sha256: sha) }
        return (size, sha)
    }
}

/// Builds `AlbumEntry`/`PlaylistEntry`/`LibraryManifest` from the app's own models.
public struct LibraryManifestBuilder: Sendable {
    public var hashes: FileHashCache
    /// The format of a file; defaults to the extension. The Mac can pass an AVFoundation probe
    /// to tell ALAC from AAC inside `.m4a`.
    public var formatProbe: @Sendable (URL) -> AudioFormat
    /// `.ifCached` builds the manifest without hashing anything new: a file whose hash isn't in
    /// the cache yet gets an empty `sha256`, and the real one arrives in `FileBegin` when it's
    /// requested. Hashing a whole library first would keep the iPhone waiting for minutes.
    public var hashing: Hashing

    public enum Hashing: Sendable { case always, ifCached }

    public init(hashes: FileHashCache = FileHashCache(), hashing: Hashing = .always,
                formatProbe: @escaping @Sendable (URL) -> AudioFormat = { AudioFormat(fileExtension: $0.pathExtension) }) {
        self.hashes = hashes
        self.hashing = hashing
        self.formatProbe = formatProbe
    }

    public enum BuildError: Error, Equatable {
        /// An imported album with no files: nothing to send and nothing to point at.
        case nothingToSend
    }

    /// Imported albums with files, and every Bandcamp album (downloaded or not).
    public static func isOffered<A: PortableAlbum>(_ album: A) -> Bool {
        album.portableSource == .bandcamp || !PortableAlbumCodec.audioURLs(of: album).isEmpty
    }

    public func entry<A: PortableAlbum>(for album: A) throws -> AlbumEntry {
        guard Self.isOffered(album) else { throw BuildError.nothingToSend }
        let encoded = try PortableAlbumCodec.encode(album)
        let files = try PortableAlbumCodec.audioURLs(of: album).enumerated().map { i, url in
            let (size, sha): (Int64, String)
            switch hashing {
            case .always: (size, sha) = try hashes.digest(of: url)
            case .ifCached:
                let d = try hashes.cachedDigest(of: url)
                (size, sha) = (d.size, d.sha256 ?? "")
            }
            return FileEntry(index: i, name: url.lastPathComponent, size: size, sha256: sha, format: formatProbe(url))
        }
        let cover = encoded.artwork.map { CoverEntry(size: Int64($0.count), sha256: FileDigest.sha256(of: $0)) }
        return AlbumEntry(id: album.id, source: album.portableSource, title: album.title, artist: album.artist,
                          dedupeKey: album.dedupeKey, metadata: encoded.metadata, cover: cover, files: files,
                          singleFile: PortableAlbumCodec.isSingleFile(album),
                          contentHash: Self.contentHash(of: files))
    }

    public func entry<P: PortablePlaylist>(for playlist: P) throws -> PlaylistEntry {
        var seen = Set<UUID>()
        let albums = playlist.referencedAlbumIDs.filter { seen.insert($0).inserted }
        return PlaylistEntry(id: playlist.id, name: playlist.name, kind: playlist.portableKind,
                             itemCount: playlist.itemCount, isSmart: playlist.isSmart, albumIDs: albums,
                             record: try Self.strippingRefArtwork(JSONEncoder().encode(playlist)))
    }

    /// Drops `artworkData` from every item of the record's top-level arrays (playlist tracks,
    /// set album refs): each is a cover snapshot, often hundreds of KB, and the receiver gets
    /// covers from the album entries. Top-level fields (a user-chosen cover) are kept.
    static func strippingRefArtwork(_ record: Data) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: record) as? [String: Any] else { return record }
        var changed = false
        for (key, value) in root {
            guard let items = value as? [[String: Any]],
                  items.contains(where: { $0["artworkData"] != nil }) else { continue }
            root[key] = items.map { var item = $0; item.removeValue(forKey: "artworkData"); return item }
            changed = true
        }
        return changed ? try JSONSerialization.data(withJSONObject: root) : record
    }

    /// The whole manifest. Albums that can't be read (a file went missing) are left out and
    /// returned in `skipped`, so one bad album doesn't hide the library.
    public func manifest<A: PortableAlbum, P: PortablePlaylist>(device: TransferDevice, albums: [A], playlists: [P])
        -> (manifest: LibraryManifest, skipped: [UUID]) {
        var entries: [AlbumEntry] = []
        var skipped: [UUID] = []
        for album in albums where Self.isOffered(album) {
            do { entries.append(try entry(for: album)) } catch { skipped.append(album.id) }
        }
        let lists = playlists.compactMap { try? entry(for: $0) }
        return (LibraryManifest(device: device, albums: entries, playlists: lists), skipped)
    }

    /// SHA-256 over `name|size` lines. File hashes are left out on purpose: with `.ifCached`
    /// they fill in over time, and the album mustn't look "newer" just because they did.
    public static func contentHash(of files: [FileEntry]) -> String {
        let lines = files.map { "\($0.name)|\($0.size)" }.joined(separator: "\n")
        return FileDigest.sha256(of: Data(lines.utf8))
    }

    /// Rebuild a playlist from its entry with album ids mapped to the receiver's.
    public static func decodePlaylist<P: PortablePlaylist>(_ type: P.Type, from entry: PlaylistEntry,
                                                           remap: [UUID: UUID]) throws -> P {
        var playlist = try JSONDecoder().decode(P.self, from: entry.record)
        playlist.remapAlbumIDs { remap[$0] }
        return playlist
    }
}

// MARK: - Matching against the receiver's library

/// What the receiver knows about one of its own albums.
public struct LocalAlbumRef: Sendable, Hashable {
    public var id: UUID
    public var dedupeKey: String
    /// It has audio files (an import, or a downloaded Bandcamp album).
    public var hasFiles: Bool
    /// `AlbumEntry.contentHash` of the copy it received last, if it came by transfer.
    public var receivedContentHash: String?

    public init(id: UUID, dedupeKey: String, hasFiles: Bool, receivedContentHash: String? = nil) {
        self.id = id; self.dedupeKey = dedupeKey; self.hasFiles = hasFiles; self.receivedContentHash = receivedContentHash
    }
}

/// Where an offered album stands on the receiver.
public enum TransferState: String, Codable, Sendable {
    /// Not on this device: Get.
    case get
    /// Already here with files: ✓.
    case onDevice
    /// Here as a Bandcamp stream only; the sender can attach the files: Download.
    case streamingOnly
    /// Here, but the sender's files changed since it was received: Newer on Mac.
    case newer
    /// Not here, and the sender has no files either (an undownloaded Bandcamp album).
    case unavailable
}

/// Matches offered albums with the receiver's library: Bandcamp key, then UUID, then the hash
/// of a previous transfer, then title + artist. `file:` keys are skipped (they're paths).
public struct AlbumMatcher: Sendable {
    private let byKey: [String: LocalAlbumRef]
    private let byID: [UUID: LocalAlbumRef]
    private let byHash: [String: LocalAlbumRef]

    public init(local: [LocalAlbumRef]) {
        var byKey: [String: LocalAlbumRef] = [:], byID: [UUID: LocalAlbumRef] = [:], byHash: [String: LocalAlbumRef] = [:]
        for ref in local {
            if Self.isPortableKey(ref.dedupeKey) { byKey[ref.dedupeKey] = byKey[ref.dedupeKey] ?? ref }
            byID[ref.id] = ref
            if let h = ref.receivedContentHash { byHash[h] = byHash[h] ?? ref }
        }
        self.byKey = byKey; self.byID = byID; self.byHash = byHash
    }

    static func isPortableKey(_ key: String) -> Bool { !key.hasPrefix("file:") }

    public func match(_ entry: AlbumEntry) -> LocalAlbumRef? {
        if entry.dedupeKey.hasPrefix("bc:"), let hit = byKey[entry.dedupeKey] { return hit }
        if let hit = byID[entry.id] { return hit }
        if entry.isTransferable, let hit = byHash[entry.contentHash] { return hit }
        if entry.dedupeKey.hasPrefix("ta:"), let hit = byKey[entry.dedupeKey] { return hit }
        return nil
    }

    public func state(of entry: AlbumEntry) -> TransferState {
        guard let local = match(entry) else { return entry.isTransferable ? .get : .unavailable }
        guard local.hasFiles else { return entry.isTransferable ? .streamingOnly : .onDevice }
        if entry.isTransferable, let h = local.receivedContentHash, h != entry.contentHash { return .newer }
        return .onDevice
    }

    /// Sender album id → receiver album id, for every matched album whose id differs. Unmatched
    /// albums keep their id (a transferred album keeps the sender's UUID).
    public func remap(_ manifest: LibraryManifest) -> [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        for entry in manifest.albums {
            if let local = match(entry), local.id != entry.id { map[entry.id] = local.id }
        }
        return map
    }
}
