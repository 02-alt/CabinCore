import XCTest
@testable import CabinCore

/// The exact-id chain and the search fallback, run offline against canned catalogue responses
/// shaped like the real iTunes and MusicBrainz ones.
final class ReleaseMatcherTests: XCTestCase {

    // MARK: Ids from tags

    func testIdentifiersFromRealTags() {
        // Billie Eilish – Happier Than Ever, bought on the French store.
        let ids = AlbumIdentifiers(appleAlbumID: "1564530526", storefront: "143442",
                                   isrcs: [AlbumIdentifiers.isrc(fromXID: "Universal:isrc:USUM72105922") ?? ""])
        XCTAssertEqual(ids.appleAlbumID, "1564530526")
        XCTAssertEqual(ids.storefront, "fr")
        XCTAssertEqual(ids.isrcs, ["USUM72105922"])
        XCTAssertEqual(AlbumIdentifiers.isrc(fromXID: "FRESHPRODUCELP:isrc:QZ5C81600001"), "QZ5C81600001")
        XCTAssertNil(AlbumIdentifiers.isrc(fromXID: "Universal:upc:00602435"))
        XCTAssertEqual(AlbumIdentifiers.normalizedISRC("us-um7-21-05922"), "USUM72105922")
        // EAN-13 with a leading zero and the 12-digit UPC are the same barcode.
        XCTAssertEqual(AlbumIdentifiers.normalizedUPC("0602435931586"), "602435931586")
        XCTAssertEqual(AlbumIdentifiers.normalizedUPC("602435931586"), "602435931586")
        XCTAssertNil(AlbumIdentifiers.normalizedUPC("000000000000"))
        XCTAssertNil(AlbumIdentifiers.normalizedMBID("not-an-id"))
        XCTAssertTrue(AlbumIdentifiers().isEmpty)
    }

    // MARK: Exact ids

    func testAppleIDResolvesExactlyAndPicksUpMusicBrainz() async {
        let net = FakeNet()
        net.on("itunes.apple.com/lookup", "id=1564530526", "country=fr") { appleLookup(id: 1564530526, "Happier Than Ever", "Billie Eilish", 16, 2021, ms: 3_407_000) }
        net.on("musicbrainz.org/ws/2/url", "1564530526") { mbURL(["0c155a34-f9ed-4ade-a676-3ac0d48ead17"]) }
        net.on("musicbrainz.org/ws/2/release/0c155a34") { mbRelease("0c155a34-f9ed-4ade-a676-3ac0d48ead17", "Happier Than Ever", "Billie Eilish", 16, 2021, ms: 3_407_500, label: "Darkroom") }
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        // The folder name was mangled; the id still finds the album.
        let out = await m.match(local: AlbumFingerprint(title: "Happier Than Ever (3)", artist: "Billie Eilish", trackCount: 16),
                                ids: AlbumIdentifiers(appleAlbumID: "1564530526", storefront: "143442"))
        XCTAssertEqual(out.kind, .exact(.appleID))
        XCTAssertEqual(out.release?.title, "Happier Than Ever")
        XCTAssertEqual(out.release?.musicbrainzID, "0c155a34-f9ed-4ade-a676-3ac0d48ead17")
        XCTAssertEqual(out.release?.label, "Darkroom")
        XCTAssertEqual(out.release?.artworkURL?.absoluteString.contains("1200x1200bb"), true, "keeps the iTunes cover")
        XCTAssertFalse(net.asked("itunes.apple.com/search"), "no text search when an id resolves")
    }

    func testISRCsPickTheAlbumNotTheSingle() async {
        let net = FakeNet()
        net.on("musicbrainz.org/ws/2/isrc/GBAQT9400060") { mbISRC([("single-1", "Sour Times"), ("album-1", "Dummy"), ("comp-1", "Trip Hop Classics")]) }
        net.on("musicbrainz.org/ws/2/isrc/GBAQT9400061") { mbISRC([("album-1", "Dummy"), ("comp-1", "Trip Hop Classics")]) }
        net.on("musicbrainz.org/ws/2/release/album-1") { mbRelease("album-1", "Dummy", "Portishead", 11, 1994, ms: 2_930_000) }
        net.on("musicbrainz.org/ws/2/release/comp-1") { mbRelease("comp-1", "Trip Hop Classics", "Various Artists", 20, 2003, ms: 5_000_000) }
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        let out = await m.match(local: AlbumFingerprint(title: "Dummy", artist: "Portishead", trackCount: 11, duration: 2931),
                                ids: AlbumIdentifiers(isrcs: ["GBAQT9400060", "GBAQT9400061"]))
        XCTAssertEqual(out.kind, .exact(.isrc))
        XCTAssertEqual(out.release?.musicbrainzID, "album-1")
        XCTAssertFalse(net.asked("release/single-1"), "two ISRCs rule out the single")
    }

    func testBarcode() async {
        let net = FakeNet()
        net.on("musicbrainz.org/ws/2/release", "barcode") { mbSearch([("mb-am", "AM", "Arctic Monkeys", 12, 2013)]) }
        net.on("musicbrainz.org/ws/2/release/mb-am") { mbRelease("mb-am", "AM", "Arctic Monkeys", 12, 2013, ms: 2_503_000) }
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        let out = await m.match(local: AlbumFingerprint(title: "AM", artist: "Arctic Monkeys", trackCount: 12),
                                ids: AlbumIdentifiers(upc: "887828031795"))
        XCTAssertEqual(out.kind, .exact(.barcode))
        XCTAssertEqual(out.release?.musicbrainzID, "mb-am")
    }

    // MARK: Search fallback

    func testSearchPrefersOKComputerOverOKNOTOK() async {
        let net = FakeNet()
        // MusicBrainz ranks the reissue first, as it does for this query.
        net.on("musicbrainz.org/ws/2/release", "query") { mbSearch([("oknotok", "OK Computer OKNOTOK 1997 2017", "Radiohead", 23, 2017),
                                                                     ("okc", "OK Computer", "Radiohead", 12, 1997)]) }
        net.on("musicbrainz.org/ws/2/release/okc") { mbRelease("okc", "OK Computer", "Radiohead", 12, 1997, ms: 3_201_000) }
        net.on("itunes.apple.com/search") { appleSearch([]) }
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        let out = await m.match(local: AlbumFingerprint(title: "OK Computer", artist: "Radiohead", trackCount: 12, duration: 3202),
                                ids: AlbumIdentifiers())
        XCTAssertEqual(out.kind, .confident)
        XCTAssertEqual(out.release?.musicbrainzID, "okc")
    }

    func testOnlyAMByWilcoMeansNeedsMatch() async {
        let net = FakeNet()
        net.on("musicbrainz.org/ws/2/release", "query") { mbSearch([("wilco", "A.M.", "Wilco", 13, 1995)]) }
        net.on("itunes.apple.com/search") { appleSearch([(1, "AM", "Wilco", 13, 1995)]) }
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        let out = await m.match(local: AlbumFingerprint(title: "AM", artist: "Arctic Monkeys", trackCount: 12, duration: 2503),
                                ids: AlbumIdentifiers())
        XCTAssertEqual(out.kind, .needsMatch)
        XCTAssertNil(out.release, "nothing to suggest either")
        XCTAssertFalse(out.shouldApply)
    }

    func testDeluxeOnlyCatalogueIsSuggestedNotApplied() async {
        let net = FakeNet()
        net.on("musicbrainz.org/ws/2/release", "query") { mbSearch([("ram10", "Random Access Memories (10th Anniversary Edition)", "Daft Punk", 22, 2023)]) }
        net.on("musicbrainz.org/ws/2/release/ram10") { mbRelease("ram10", "Random Access Memories (10th Anniversary Edition)", "Daft Punk", 22, 2023, ms: 6_677_000) }
        net.on("itunes.apple.com/search") { appleSearch([]) }
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        let out = await m.match(local: AlbumFingerprint(title: "Random Access Memories", artist: "Daft Punk", trackCount: 13, duration: 4464),
                                ids: AlbumIdentifiers())
        XCTAssertEqual(out.kind, .needsMatch)
        XCTAssertEqual(out.release?.musicbrainzID, "ram10", "offered first in Fix Match")
    }

    /// Regression: Blonde is an Apple Music exclusive, so the iTunes Search API returns only
    /// Frank Ocean's singles, and free text in MusicBrainz matches singles titled "Frank Ocean".
    func testBlondeIsFoundThroughTheArtistsAlbums() async {
        let net = FakeNet()
        net.on("itunes.apple.com/search", "musicArtist") {
            json(["results": [["wrapperType": "artist", "artistId": 442122051, "artistName": "Frank Ocean"]]])
        }
        net.on("itunes.apple.com/search") { appleSearch([(1444860879, "Swim Good - Single", "Frank Ocean", 1, 2011),
                                                         (1276055312, "Provider - Single", "Frank Ocean", 1, 2017)]) }
        net.on("itunes.apple.com/lookup", "id=442122051", "entity=album") {
            json(["results": [["wrapperType": "artist", "artistId": 442122051, "artistName": "Frank Ocean"],
                              ["wrapperType": "collection", "collectionId": 1146195596, "collectionName": "Blonde",
                               "artistName": "Frank Ocean", "trackCount": 17, "releaseDate": "2016-08-20T07:00:00Z"],
                              ["wrapperType": "collection", "collectionId": 1440765580, "collectionName": "channel ORANGE",
                               "artistName": "Frank Ocean", "trackCount": 17, "releaseDate": "2012-07-10T07:00:00Z"]]])
        }
        net.on("itunes.apple.com/lookup", "id=1146195596") { appleLookup(id: 1146195596, "Blonde", "Frank Ocean", 17, 2016, ms: 3_608_000) }
        // MusicBrainz busy: no results from it at all.
        let m = ReleaseMatcher(client: CatalogClient(fetch: net.fetch))
        let local = AlbumFingerprint(title: "Blonde", artist: "Frank Ocean", trackCount: 17, duration: 3607)
        let found = await m.candidates(query: "Frank Ocean Blonde", local: local)
        XCTAssertEqual(found.first?.release.title, "Blonde")
        XCTAssertEqual(found.first?.score.verdict, .apply)
        XCTAssertTrue(net.asked("query=release:%22Blonde%22%20AND%20artist:%22Frank%20Ocean%22")
                      || net.asked("query=release:%22Blonde%22"), "the sheet's text is fielded")
        // The automatic path finds it the same way.
        let out = await m.match(local: local, ids: AlbumIdentifiers())
        XCTAssertEqual(out.kind, .confident)
        XCTAssertEqual(out.release?.appleAlbumID, "1146195596")
    }

    func testSplitQuery() {
        XCTAssertEqual(ReleaseMatcher.splitQuery("Frank Ocean Blonde", artist: "Frank Ocean")?.title, "Blonde")
        XCTAssertEqual(ReleaseMatcher.splitQuery("Sigur Rós – ( )", artist: "Sigur Ros")?.title, "( )")
        XCTAssertNil(ReleaseMatcher.splitQuery("Blonde", artist: "Frank Ocean"))
        XCTAssertNil(ReleaseMatcher.splitQuery("Frank Ocean", artist: "Frank Ocean"))
        XCTAssertNil(ReleaseMatcher.splitQuery("xtal", artist: "Unknown Artist"))
    }

    func testParsersReadRealShapes() {
        let r = CatalogClient.parseAppleLookup(appleLookup(id: 1146195596, "Blonde", "Frank Ocean", 17, 2016, ms: 3_608_000))
        XCTAssertEqual(r?.trackCount, 17)
        XCTAssertEqual(r?.duration ?? 0, 3608, accuracy: 1)
        XCTAssertEqual(r?.year, "2016")
        let mb = CatalogClient.parseMBRelease(mbRelease("x", "Watch the Throne", "Jay-Z & Kanye West", 12, 2011, ms: 2_760_000, joined: true))
        XCTAssertEqual(mb?.artist, "Jay-Z & Kanye West")
        XCTAssertEqual(mb?.trackCount, 12)
    }
}

// MARK: - Fake network

private final class FakeNet: @unchecked Sendable {
    private var routes: [([String], @Sendable () -> Data)] = []
    private var log: [String] = []
    private let lock = NSLock()

    func on(_ parts: String..., reply: @escaping @Sendable () -> Data) { routes.append((parts, reply)) }
    func asked(_ s: String) -> Bool { lock.withLock { log.contains { $0.contains(s) } } }

    var fetch: CatalogClient.Fetch {
        { [self] url in
            let u = url.absoluteString
            lock.withLock { log.append(u) }
            return routes.first { $0.0.allSatisfy(u.contains) }?.1()
        }
    }
}

private func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }

private func appleLookup(id: Int, _ title: String, _ artist: String, _ n: Int, _ year: Int, ms total: Int) -> Data {
    let each = total / n
    var results: [[String: Any]] = [[
        "wrapperType": "collection", "collectionType": "Album", "collectionId": id, "collectionName": title,
        "artistName": artist, "trackCount": n, "releaseDate": "\(year)-07-30T07:00:00Z",
        "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/x/100x100bb.jpg", "primaryGenreName": "Alternative"
    ]]
    for i in 1...n {
        results.append(["wrapperType": "track", "kind": "song", "collectionId": id, "trackNumber": i,
                        "trackTimeMillis": i == n ? total - each * (n - 1) : each])
    }
    return json(["resultCount": results.count, "results": results])
}

private func appleSearch(_ hits: [(Int, String, String, Int, Int)]) -> Data {
    json(["resultCount": hits.count, "results": hits.map { h in
        ["wrapperType": "collection", "collectionId": h.0, "collectionName": h.1, "artistName": h.2,
         "trackCount": h.3, "releaseDate": "\(h.4)-01-01T08:00:00Z"] as [String: Any]
    }])
}

private func mbRelease(_ id: String, _ title: String, _ artist: String, _ n: Int, _ year: Int, ms total: Int,
                       label: String? = nil, joined: Bool = false) -> Data {
    let each = total / n
    let tracks = (1...n).map { ["position": $0, "length": $0 == n ? total - each * (n - 1) : each] }
    let credit: [[String: Any]] = joined
        ? [["name": "Jay-Z", "joinphrase": " & "], ["name": "Kanye West", "joinphrase": ""]]
        : [["name": artist]]
    var o: [String: Any] = ["id": id, "title": title, "date": "\(year)-05-21", "artist-credit": credit,
                            "media": [["track-count": n, "tracks": tracks]], "cover-art-archive": ["front": true]]
    if let label { o["label-info"] = [["label": ["name": label]]] }
    return json(o)
}

private func mbSearch(_ hits: [(String, String, String, Int, Int)]) -> Data {
    json(["releases": hits.map { h in
        ["id": h.0, "title": h.1, "date": "\(h.4)", "track-count": h.3, "artist-credit": [["name": h.2]]] as [String: Any]
    }])
}

private func mbURL(_ ids: [String]) -> Data {
    json(["relations": ids.map { ["type": "purchase for download", "release": ["id": $0]] }])
}

private func mbISRC(_ rels: [(String, String)]) -> Data {
    json(["recordings": [["releases": rels.map { ["id": $0.0, "title": $0.1] }]]])
}
