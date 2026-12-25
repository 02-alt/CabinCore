import XCTest
@testable import CabinCore

/// A stand-in for the apps' `Album`, with the same field names on the wire.
struct FakeAlbum: PortableAlbum, Equatable {
    var id = UUID()
    var title: String
    var artist: String
    var source: String = "local"
    var url: URL? = nil
    var localTracks: [URL]? = nil
    var artworkData: Data? = nil
    var artworkURL: URL? = nil
    var bandcampItemURL: String? = nil

    var dedupeKey: String {
        if let u = bandcampItemURL { return "bc:\(u)" }
        if let u = url { return "file:\(u.path)" }
        return "ta:\(title.lowercased())|\(artist.lowercased())"
    }
    var portableSource: PortableAlbumSource { source == "bandcamp" ? .bandcamp : .imported }
}

struct FakeTrack: Codable, Equatable { var albumID: UUID; var title: String }
struct FakePlaylist: PortablePlaylist, Equatable {
    var id = UUID()
    var name: String
    var tracks: [FakeTrack]
    var portableKind: PortablePlaylistKind { .playlist }
    var itemCount: Int { tracks.count }
    var isSmart: Bool { false }
    var referencedAlbumIDs: [UUID] { tracks.map(\.albumID) }
    mutating func remapAlbumIDs(_ map: (UUID) -> UUID?) {
        for i in tracks.indices { if let n = map(tracks[i].albumID) { tracks[i].albumID = n } }
    }
}

final class TransferModelTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, _ bytes: String) throws -> URL {
        let u = dir.appendingPathComponent(name)
        try Data(bytes.utf8).write(to: u)
        return u
    }

    // MARK: Codec

    func testCodecStripsDeviceFieldsAndKeepsID() throws {
        let a = FakeAlbum(title: "LP", artist: "A", localTracks: [URL(fileURLWithPath: "/x/1.flac")],
                          artworkData: Data([1, 2, 3]), artworkURL: URL(string: "https://f4.bcbits.com/a.jpg"))
        let enc = try PortableAlbumCodec.encode(a)
        XCTAssertEqual(enc.artwork, Data([1, 2, 3]))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: enc.metadata) as? [String: Any])
        XCTAssertNil(json["localTracks"]); XCTAssertNil(json["url"]); XCTAssertNil(json["artworkData"])
        XCTAssertNotNil(json["artworkURL"])

        let files = [dir.appendingPathComponent("1.flac"), dir.appendingPathComponent("2.flac")]
        let back = try PortableAlbumCodec.decode(FakeAlbum.self, metadata: enc.metadata, artwork: enc.artwork,
                                                 files: files, singleFile: false)
        XCTAssertEqual(back.id, a.id)
        XCTAssertEqual(back.localTracks, files)
        XCTAssertNil(back.url)
        XCTAssertEqual(back.artworkData, Data([1, 2, 3]))
    }

    func testAttachMatchesCloudSyncRules() {
        var a = FakeAlbum(title: "S", artist: "A")
        let one = [URL(fileURLWithPath: "/tmp/one.mp3")]
        PortableAlbumCodec.attach(one, singleFile: nil, to: &a)
        XCTAssertEqual(a.url, one[0]); XCTAssertNil(a.localTracks)
        PortableAlbumCodec.attach(one, singleFile: false, to: &a)
        XCTAssertNil(a.url); XCTAssertEqual(a.localTracks, one)
        PortableAlbumCodec.attach([], singleFile: true, to: &a)
        XCTAssertNil(a.url); XCTAssertNil(a.localTracks)
    }

    // MARK: Manifest

    func testEntryHashesFilesAndCover() throws {
        let f1 = try write("01 Intro.flac", "flac-bytes")
        let f2 = try write("02 Song.wav", "wav-bytes")
        let a = FakeAlbum(title: "LP", artist: "A", localTracks: [f1, f2], artworkData: Data("cover".utf8))
        let e = try LibraryManifestBuilder().entry(for: a)
        XCTAssertEqual(e.id, a.id)
        XCTAssertEqual(e.files.map(\.name), ["01 Intro.flac", "02 Song.wav"])
        XCTAssertEqual(e.files.map(\.format), [.flac, .wav])
        XCTAssertEqual(e.files[0].size, 10)
        XCTAssertEqual(e.files[0].sha256, FileDigest.sha256(of: Data("flac-bytes".utf8)))
        XCTAssertEqual(e.cover, CoverEntry(size: 5, sha256: FileDigest.sha256(of: Data("cover".utf8))))
        XCTAssertFalse(e.singleFile)
        XCTAssertEqual(e.totalBytes, 19)
        XCTAssertEqual(e.contentHash, LibraryManifestBuilder.contentHash(of: e.files))
    }

    func testBandcampWithoutFilesIsListedButNotTransferable() throws {
        let bc = FakeAlbum(title: "B", artist: "A", source: "bandcamp", bandcampItemURL: "https://a.bandcamp.com/album/b")
        let e = try LibraryManifestBuilder().entry(for: bc)
        XCTAssertEqual(e.source, .bandcamp)
        XCTAssertFalse(e.isTransferable)
        XCTAssertThrowsError(try LibraryManifestBuilder().entry(for: FakeAlbum(title: "Empty", artist: "A")))
    }

    func testManifestSkipsMissingFilesAndRoundTrips() throws {
        let ok = FakeAlbum(title: "Ok", artist: "A", url: try write("s.mp3", "mp3"))
        let gone = FakeAlbum(title: "Gone", artist: "A", localTracks: [dir.appendingPathComponent("nope.flac")])
        let p = FakePlaylist(name: "Mix", tracks: [.init(albumID: ok.id, title: "s"), .init(albumID: ok.id, title: "s2")])
        let (m, skipped) = LibraryManifestBuilder().manifest(device: TransferDevice(id: UUID(), name: "Mac"),
                                                             albums: [ok, gone], playlists: [p])
        XCTAssertEqual(skipped, [gone.id])
        XCTAssertEqual(m.albums.map(\.id), [ok.id])
        XCTAssertTrue(m.albums[0].singleFile)
        XCTAssertEqual(m.playlists.first?.albumIDs, [ok.id])
        XCTAssertEqual(m.playlists.first?.itemCount, 2)
        let back = try JSONDecoder().decode(LibraryManifest.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back, m)
    }

    func testHashCacheReusesUnchangedFiles() throws {
        let f = try write("a.flac", "one")
        let cache = FileHashCache()
        let first = try cache.digest(of: f)
        let saved = dir.appendingPathComponent("hashes.json")
        try cache.save(to: saved)
        XCTAssertEqual(try FileHashCache(contentsOf: saved).digest(of: f).sha256, first.sha256)
        try Data("two!".utf8).write(to: f)
        XCTAssertNotEqual(try cache.digest(of: f).sha256, first.sha256)
    }

    // MARK: Formats

    func testEncodingRules() {
        func file(_ f: AudioFormat) -> FileEntry { FileEntry(index: 0, name: "x.\(f.rawValue)", size: 100, sha256: "", format: f) }
        let originals = TransferOptions()
        XCTAssertEqual(file(.flac).encoding(for: originals), .original)
        XCTAssertEqual(file(.wav).encoding(for: originals), .alac)
        XCTAssertEqual(file(.aiff).encoding(for: originals), .alac)
        XCTAssertEqual(file(.mp3).encoding(for: originals), .original)
        XCTAssertEqual(file(.wav).encoding(for: TransferOptions(convertUncompressedToALAC: false)), .original)
        let save = TransferOptions(saveSpace: true)
        XCTAssertEqual(file(.flac).encoding(for: save), .aac256)
        XCTAssertEqual(file(.mp3).encoding(for: save), .original)
        XCTAssertEqual(file(.mpeg4).encoding(for: save), .original, "unprobed m4a may already be AAC")
        XCTAssertEqual(file(.wav).deliveredName(for: .alac), "x.m4a")
        XCTAssertEqual(AudioFormat(fileExtension: "AIF"), .aiff)
    }

    // MARK: Matching + playlists

    func testMatcherStatesAndRemap() throws {
        let bcKey = "bc:https://a.bandcamp.com/album/b"
        func entry(_ id: UUID, key: String, files: Bool, hash: String = "h1") -> AlbumEntry {
            AlbumEntry(id: id, source: key.hasPrefix("bc:") ? .bandcamp : .imported, title: "t", artist: "a",
                       dedupeKey: key, metadata: Data(), cover: nil,
                       files: files ? [FileEntry(index: 0, name: "1.flac", size: 1, sha256: "s", format: .flac)] : [],
                       singleFile: false, contentHash: hash)
        }
        let macBC = UUID(), phoneBC = UUID(), imported = UUID(), fresh = UUID(), path = UUID()
        let m = AlbumMatcher(local: [
            LocalAlbumRef(id: phoneBC, dedupeKey: bcKey, hasFiles: false),
            LocalAlbumRef(id: imported, dedupeKey: "ta:t|a", hasFiles: true, receivedContentHash: "old"),
            LocalAlbumRef(id: UUID(), dedupeKey: "file:/Users/me/Music/x.flac", hasFiles: true),
        ])
        let bc = entry(macBC, key: bcKey, files: true)
        XCTAssertEqual(m.state(of: bc), .streamingOnly)
        XCTAssertEqual(m.state(of: entry(imported, key: "ta:t|a", files: true)), .newer)
        XCTAssertEqual(m.state(of: entry(imported, key: "ta:t|a", files: true, hash: "old")), .onDevice)
        XCTAssertEqual(m.state(of: entry(fresh, key: "ta:new|a", files: true)), .get)
        XCTAssertEqual(m.state(of: entry(fresh, key: "bc:https://x.bandcamp.com/album/y", files: false)), .unavailable)
        XCTAssertEqual(m.state(of: entry(path, key: "file:/Users/me/Music/x.flac", files: true)), .get,
                       "file: keys are paths and must not match across devices")

        let manifest = LibraryManifest(device: TransferDevice(id: UUID(), name: "Mac"), albums: [bc], playlists: [])
        let remap = m.remap(manifest)
        XCTAssertEqual(remap, [macBC: phoneBC])

        let p = FakePlaylist(name: "Mix", tracks: [.init(albumID: macBC, title: "1"), .init(albumID: fresh, title: "2")])
        let pe = try LibraryManifestBuilder().entry(for: p)
        let back = try LibraryManifestBuilder.decodePlaylist(FakePlaylist.self, from: pe, remap: remap)
        XCTAssertEqual(back.tracks.map(\.albumID), [phoneBC, fresh])
        XCTAssertEqual(back.id, p.id)
    }
}

struct ArtTrack: Codable, Equatable { var albumID: UUID; var artworkData: Data? }
struct ArtPlaylist: PortablePlaylist, Equatable {
    var id = UUID()
    var name = "Mix"
    var tracks: [ArtTrack]
    var coverImageData: Data?
    var portableKind: PortablePlaylistKind { .playlist }
    var itemCount: Int { tracks.count }
    var isSmart: Bool { false }
    var referencedAlbumIDs: [UUID] { tracks.map(\.albumID) }
    mutating func remapAlbumIDs(_ map: (UUID) -> UUID?) {}
}

/// Guards for the 32 MB control frame: a real library's manifest hit 47 MB because playlist
/// refs carried cover snapshots, and the iPhone's framer dropped the connection.
final class TransferFrameCapTests: XCTestCase {
    func testPlaylistEntryStripsRefArtworkButKeepsChosenCover() throws {
        let album = UUID(), snapshot = Data(repeating: 7, count: 400_000), cover = Data(repeating: 1, count: 50)
        let p = ArtPlaylist(tracks: [ArtTrack(albumID: album, artworkData: snapshot)], coverImageData: cover)
        let e = try LibraryManifestBuilder().entry(for: p)
        XCTAssertLessThan(e.record.count, 10_000)
        let back = try LibraryManifestBuilder.decodePlaylist(ArtPlaylist.self, from: e, remap: [:])
        XCTAssertNil(back.tracks[0].artworkData)
        XCTAssertEqual(back.tracks[0].albumID, album)
        XCTAssertEqual(back.coverImageData, cover)
        XCTAssertEqual(back.id, p.id)
    }

    func testOversizedControlFrameIsRefusedBeforeSending() throws {
        let big = PlaylistEntry(id: UUID(), name: "Huge", kind: .playlist, itemCount: 1, isSmart: false, albumIDs: [],
                                record: Data(count: 25 << 20))   // ~33 MB once base64'd
        let m = LibraryManifest(device: TransferDevice(id: UUID(), name: "Mac"), albums: [], playlists: [big])
        XCTAssertThrowsError(try TransferConnection.encodeControl(.manifest(m))) { error in
            guard case TransferConnectionError.frameTooLarge(let bytes) = error else { return XCTFail("\(error)") }
            XCTAssertGreaterThan(bytes, Int(TransferFrameHeader.maxControlLength))
        }
        let small = LibraryManifest(device: m.device, albums: [], playlists: [])
        XCTAssertNoThrow(try TransferConnection.encodeControl(.manifest(small)))
    }
}
