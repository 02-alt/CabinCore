import CryptoKit
import Network
import XCTest
@testable import CabinCore

/// A library whose "conversion" is a sibling file, to check the encoding hook end to end.
struct ConvertingLibrary: TransferLibrary {
    let base: FolderLibrary
    let converted: URL
    var hashes: FileHashCache { base.hashes }
    func manifest() async throws -> LibraryManifest { try await base.manifest() }
    func fileURL(album: UUID, index: Int) async -> URL? { await base.fileURL(album: album, index: index) }
    func cover(album: UUID) async -> Data? { await base.cover(album: album) }
    func file(album: UUID, index: Int, encoding: TransferEncoding) async throws -> URL? {
        encoding == .alac ? converted : await fileURL(album: album, index: index)
    }
}

final class TransferPushTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("push-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func serve(_ library: any TransferLibrary, events: EventLog) async throws
        -> (TransferServer, TransferListener, NWEndpoint, TransferKey) {
        let mac = TransferDevice(id: UUID(), name: "Mac")
        let server = TransferServer(device: mac, library: library) { events.append($0) }
        let key = TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256))
        let listener = try TransferListener(keys: [key], loopbackOnly: true)
        let port = try await listener.start { conn in Task { try? await server.serve(conn) } }
        return (server, listener, .hostPort(host: "127.0.0.1", port: port), key)
    }

    private func waitFor(_ events: EventLog, _ what: @escaping (TransferServerEvent) -> Bool) async throws {
        for _ in 0..<100 where !events.all.contains(where: what) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(events.all.contains(where: what))
    }

    func testOfferReplyProgressAndCancel() async throws {
        let f = dir.appendingPathComponent("01 One.flac")
        try Data(repeating: 1, count: 5000).write(to: f)
        let album = FakeAlbum(title: "LP", artist: "A", localTracks: [f])
        let events = EventLog()
        let (server, listener, endpoint, key) = try await serve(
            FolderLibrary(albums: [album], device: TransferDevice(id: UUID(), name: "Mac")), events: events)
        defer { listener.cancel() }

        let phone = TransferDevice(id: UUID(), name: "iPhone")
        let push = try await TransferClient.connect(to: endpoint, keys: [key], me: phone)
        var targets = await server.pushTargets()
        XCTAssertEqual(targets, [], "connected isn't subscribed")
        try await push.subscribe()
        try await waitFor(events) { $0 == .pushSubscribed(phone) }
        targets = await server.pushTargets()
        XCTAssertEqual(targets, [phone])

        // The Mac offers; the entry is self-contained.
        let entry = try LibraryManifestBuilder().entry(for: album)
        let offer = PushOffer(from: server.device, albums: [entry], options: TransferOptions(saveSpace: true))
        try await server.send(offer, to: phone.id)
        guard case .offer(let got) = try await push.nextPush() else { return XCTFail("expected an offer") }
        XCTAssertEqual(got, offer)
        XCTAssertEqual(got.albums[0].files[0].encoding(for: got.options), .aac256)

        // The phone accepts, pulls on a download connection, reports.
        try await push.reply(PushReply(offerID: offer.id, accepted: true))
        let download = try await TransferClient.connect(to: endpoint, keys: [key], me: phone)
        try await download.download(album: album.id, fileIndex: 0, to: dir.appendingPathComponent("phone/01 One.flac"))
        download.close()
        try await push.report(PushProgress(offerID: offer.id, albumID: album.id, state: .received, received: 5000, total: 5000))
        try await waitFor(events) { $0 == .pushReply(device: phone, PushReply(offerID: offer.id, accepted: true)) }
        try await waitFor(events) {
            if case .pushProgress(_, let p) = $0 { return p.albumID == album.id && p.isFinal } else { return false }
        }

        // Cancel both ways.
        await server.cancel(offer: offer.id, on: phone.id)
        let cancelled = try await push.nextPush()
        XCTAssertEqual(cancelled, .cancelled(offerID: offer.id))
        try await push.cancelPush(offer.id)
        try await waitFor(events) { $0 == .pushCancelled(device: phone, offerID: offer.id) }

        // Going away unsubscribes; offering then fails.
        push.close()
        try await waitFor(events) { $0 == .pushUnsubscribed(phone) }
        do { try await server.send(offer, to: phone.id); XCTFail() }
        catch { XCTAssertEqual(error as? TransferServer.PushError, .notSubscribed) }
    }

    func testReconnectKeepsTheNewestPushConnection() async throws {
        let events = EventLog()
        let (server, listener, endpoint, key) = try await serve(
            FolderLibrary(albums: [], device: TransferDevice(id: UUID(), name: "Mac")), events: events)
        defer { listener.cancel() }
        let phone = TransferDevice(id: UUID(), name: "iPhone")
        let old = try await TransferClient.connect(to: endpoint, keys: [key], me: phone)
        try await old.subscribe()
        let new = try await TransferClient.connect(to: endpoint, keys: [key], me: phone)
        try await new.subscribe()
        old.close()
        try await Task.sleep(for: .milliseconds(200))
        let targets = await server.pushTargets()
        XCTAssertEqual(targets, [phone], "the old connection ending doesn't drop the new one")
        let offer = PushOffer(from: server.device, albums: [])
        try await server.send(offer, to: phone.id)
        let next = try await new.nextPush()
        XCTAssertEqual(next, .offer(offer))
        new.close()
    }

    func testSubscribeBeforeHelloIsRefused() async throws {
        let events = EventLog()
        let (_, listener, endpoint, key) = try await serve(
            FolderLibrary(albums: [], device: TransferDevice(id: UUID(), name: "Mac")), events: events)
        defer { listener.cancel() }
        let c = TransferConnection(to: endpoint, key: key)
        try await c.start()
        try await c.send(.subscribe)
        guard case .control(.failure(let f)) = try await c.receive() else { return XCTFail() }
        XCTAssertEqual(f.code, .notTrusted)
        c.cancel()
    }

    func testConvertedFileGoesUnderTheM4AName() async throws {
        let wav = dir.appendingPathComponent("01 Song.wav")
        try Data(repeating: 2, count: 9000).write(to: wav)
        let m4a = dir.appendingPathComponent("converted.m4a")
        try Data(repeating: 3, count: 4000).write(to: m4a)
        let album = FakeAlbum(title: "LP", artist: "A", localTracks: [wav])
        let mac = TransferDevice(id: UUID(), name: "Mac")
        let library = ConvertingLibrary(base: FolderLibrary(albums: [album], device: mac), converted: m4a)
        let (_, listener, endpoint, key) = try await serve(library, events: EventLog())
        defer { listener.cancel() }
        let client = try await TransferClient.connect(to: endpoint, keys: [key], me: TransferDevice(id: UUID(), name: "iPhone"))
        defer { client.close() }

        try await client.connection.send(.requestFile(FileRequest(requestID: 7, albumID: album.id, fileIndex: 0, encoding: .alac)))
        guard case .control(.fileBegin(let b)) = try await client.connection.receive() else { return XCTFail() }
        XCTAssertEqual(b.name, "01 Song.m4a")
        XCTAssertEqual(b.size, 4000)
        XCTAssertEqual(b.sha256, FileDigest.sha256(of: Data(repeating: 3, count: 4000)))

        let dest = dir.appendingPathComponent("phone/01 Song.m4a")
        try await client.download(album: album.id, fileIndex: 0, encoding: .alac, to: dest)
        XCTAssertEqual(try Data(contentsOf: dest), Data(repeating: 3, count: 4000))
    }

    func testManifestOptionsRoundTripAndOldManifestsDecode() throws {
        let m = LibraryManifest(device: TransferDevice(id: UUID(), name: "Mac"), albums: [], playlists: [],
                                options: TransferOptions(saveSpace: true))
        XCTAssertEqual(try JSONDecoder().decode(LibraryManifest.self, from: JSONEncoder().encode(m)).options?.saveSpace, true)
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m)) as! [String: Any]
        old["options"] = nil
        let decoded = try JSONDecoder().decode(LibraryManifest.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.options)
    }
}

final class CabinAlbumArchiveTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("b"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testWritesTheFormatTheIPhoneReads() throws {
        let one = dir.appendingPathComponent("a/01 One.flac"), two = dir.appendingPathComponent("b/01 One.flac")
        let audio1 = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try audio1.write(to: one)
        try Data(repeating: 4, count: 1234).write(to: two)
        let cover = Data([0xFF, 0xD8, 0xFF]) + Data(repeating: 1, count: 500)
        let album = FakeAlbum(title: "Night/Day", artist: "A", localTracks: [one, two], artworkData: cover)
        let url = dir.appendingPathComponent(CabinAlbumArchive.suggestedName(for: album))
        XCTAssertEqual(url.lastPathComponent, "A - Night-Day.cabinalbum")

        var last: (Int64, Int64) = (0, 0)
        try CabinAlbumArchive.write(album, to: url) { last = ($0, $1) }
        XCTAssertEqual(last.0, Int64(audio1.count + 1234))

        // The system unzip agrees it's a valid zip with stored entries.
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-tq", url.path]
        unzip.standardOutput = FileHandle.nullDevice
        try unzip.run(); unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)

        let names = try CabinAlbumArchive.members(of: url).map(\.name)
        XCTAssertEqual(names, ["manifest.json", "cover.jpg", "01 One.flac", "02 01 One.flac"])
        let manifestData = try CabinAlbumArchive.data(of: "manifest.json", in: url)
        let manifest = try JSONDecoder().decode(CabinAlbumArchive.Manifest.self, from: manifestData)
        XCTAssertEqual(manifest, .init(version: 1, files: ["01 One.flac", "02 01 One.flac"], cover: "cover.jpg"))

        // "album" is the portable album: the same id, no file URLs, no inline artwork.
        let object = try JSONSerialization.jsonObject(with: manifestData) as! [String: Any]
        let albumJSON = try JSONSerialization.data(withJSONObject: object["album"]!)
        let back = try JSONDecoder().decode(FakeAlbum.self, from: albumJSON)
        XCTAssertEqual(back.id, album.id)
        XCTAssertEqual(back.title, "Night/Day")
        XCTAssertNil(back.localTracks)
        XCTAssertNil(back.artworkData)

        XCTAssertEqual(try CabinAlbumArchive.data(of: "cover.jpg", in: url), cover)
        XCTAssertEqual(try CabinAlbumArchive.data(of: "01 One.flac", in: url), audio1)
    }

    func testRefusesAnAlbumWithoutFiles() {
        let album = FakeAlbum(title: "Stream", artist: "B")
        XCTAssertThrowsError(try CabinAlbumArchive.write(album, to: dir.appendingPathComponent("x.cabinalbum"))) {
            XCTAssertEqual($0 as? CabinAlbumArchive.ArchiveError, .noAudio)
        }
    }
}
