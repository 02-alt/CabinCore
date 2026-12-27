import XCTest
@testable import CabinCore

/// The caches and sync models both apps share. File formats are the ones already on disk and in
/// iCloud, so these pin them: a change here would lose users' caches or break sync.
@MainActor
final class SharedStoresTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: GeoStore

    func testGeoStoreReadsTheExistingCacheFormat() throws {
        let url = dir.appendingPathComponent("geo.json")
        try Data(#"{"berlin, germany":{"lat":52.52,"lon":13.405,"country":"Germany"},"nowhere":{"lat":0,"lon":0}}"#.utf8)
            .write(to: url)
        let store = GeoStore(fileURL: url)
        let berlin = try XCTUnwrap(store.point(for: "  Berlin, GERMANY \n"))
        XCTAssertEqual(berlin, GeoPoint(lat: 52.52, lon: 13.405, country: "Germany"))
        XCTAssertEqual(berlin.coordinate.latitude, 52.52)
        XCTAssertNil(store.point(for: "nowhere")?.country)
        XCTAssertNil(store.point(for: "Paris"))
    }

    func testGeoStoreKeyNormalises() {
        XCTAssertEqual(GeoStore.key("  Leeds, UK\n"), "leeds, uk")
    }

    func testGeoStoreStartsEmptyWithoutAFile() {
        XCTAssertTrue(GeoStore(fileURL: dir.appendingPathComponent("missing.json")).map.isEmpty)
    }

    func testGeoStoreSkipsBlankAndKnownPlaces() async throws {
        let url = dir.appendingPathComponent("geo.json")
        try JSONEncoder().encode(["oslo": GeoPoint(lat: 59.9, lon: 10.7, country: "Norway")]).write(to: url)
        let store = GeoStore(fileURL: url)
        await store.resolve(["", "   ", "Oslo"])   // nothing to look up: no geocoder call
        XCTAssertEqual(store.map.count, 1)
    }

    // MARK: ArtistLocationStore

    func testArtistLocationsRoundTripAndMisses() throws {
        let url = dir.appendingPathComponent("artistLocations.json")
        let store = ArtistLocationStore(fileURL: url)
        store.store("Reykjavík, Iceland", for: " Björk ")
        store.store("", for: "Unknown Artist")   // a known miss
        XCTAssertEqual(store.location(forArtist: "björk"), "Reykjavík, Iceland")
        XCTAssertNil(store.location(forArtist: "Unknown Artist"))
        XCTAssertTrue(store.resolved("unknown artist"))
        XCTAssertFalse(store.resolved("Someone Else"))

        store.save()
        ArtistLocationStore.flush()
        let reloaded = ArtistLocationStore(fileURL: url)
        XCTAssertEqual(reloaded.map, ["björk": "Reykjavík, Iceland", "unknown artist": ""])
    }

    // MARK: Listening models + StatsSync

    func testRealListen() {
        func event(_ seconds: Double, _ duration: Double) -> PlayEvent {
            PlayEvent(albumID: nil, albumTitle: "A", artist: "B", trackTitle: "C", date: Date(),
                      seconds: seconds, duration: duration)
        }
        XCTAssertTrue(event(20, 30).isRealListen)    // half the track
        XCTAssertTrue(event(30, 600).isRealListen)   // 30 s
        XCTAssertFalse(event(10, 300).isRealListen)
        XCTAssertFalse(event(10, 0).isRealListen)
    }

    func testPlayEventDecodesLogsFromBeforeDevices() throws {
        let json = #"[{"albumTitle":"A","artist":"B","trackTitle":"C","date":0,"seconds":40,"duration":200}]"#
        let events = try JSONDecoder().decode([PlayEvent].self, from: Data(json.utf8))
        XCTAssertNil(events[0].device)
        XCTAssertNil(events[0].albumID)
    }

    func testProfileDecodesOlderFilesAndStaysBlank() throws {
        let old = try JSONDecoder().decode(Profile.self, from: Data(#"{"name":"Sam"}"#.utf8))
        XCTAssertEqual(old, Profile(name: "Sam"))
        XCTAssertTrue(old.hasName)
        XCTAssertFalse(old.isBlank)
        XCTAssertTrue(Profile(name: "   ").isBlank)
    }

    func testStatsSyncDaysAreUTC() {
        // 23:30 on 1 Jan in UTC-5 is already 2 Jan in UTC.
        var c = DateComponents(year: 2026, month: 1, day: 1, hour: 23, minute: 30)
        c.timeZone = TimeZone(identifier: "America/New_York")
        let date = Calendar(identifier: .gregorian).date(from: c)!
        XCTAssertEqual(StatsSync.day(date), "2026-01-02")
    }

    func testStatsSyncNamesAreTheSharedContract() {
        XCTAssertEqual(StatsSync.zoneName, "CabinSync")
        XCTAssertEqual(StatsSync.profileType, "CabinProfile")
        XCTAssertEqual(StatsSync.chunkType, "HistoryChunk")
    }

    func testStatsSyncIsOffWhenICloudIsUnavailable() {
        struct NoHistory: StatsSyncHistory {
            func load() -> [PlayEvent] { [] }
            func replaceRemote(device: String, day: String, with events: [PlayEvent]) {}
        }
        let sync = StatsSync(containerID: "iCloud.test", history: NoHistory(), isAvailable: { false })
        XCTAssertFalse(sync.isEnabled)
    }
}
