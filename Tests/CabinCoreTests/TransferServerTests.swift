import CryptoKit
import Network
import XCTest
@testable import CabinCore

/// A library made of FakeAlbums on disk.
struct FolderLibrary: TransferLibrary {
    let albums: [FakeAlbum]
    let device: TransferDevice
    let hashes = FileHashCache()

    func manifest() async throws -> LibraryManifest {
        LibraryManifestBuilder(hashes: hashes, hashing: .ifCached)
            .manifest(device: device, albums: albums, playlists: [FakePlaylist]()).manifest
    }
    func fileURL(album: UUID, index: Int) async -> URL? {
        albums.first { $0.id == album }.flatMap { PortableAlbumCodec.audioURLs(of: $0)[safe: index] }
    }
    func cover(album: UUID) async -> Data? { albums.first { $0.id == album }?.artworkData }
}

final class TransferServerTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testBrowseCoverDownloadAndResume() async throws {
        let audio = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let f1 = dir.appendingPathComponent("01 One.flac"), f2 = dir.appendingPathComponent("02 Two.wav")
        try audio.write(to: f1)
        try Data("wav".utf8).write(to: f2)
        let album = FakeAlbum(title: "LP", artist: "A", localTracks: [f1, f2], artworkData: Data(repeating: 9, count: 3000))
        let mac = TransferDevice(id: UUID(), name: "Mac")
        let library = FolderLibrary(albums: [album], device: mac)

        let events = EventLog()
        let server = TransferServer(device: mac, library: library) { events.append($0) }
        let key = TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256))
        let listener = try TransferListener(keys: [key], loopbackOnly: true)
        let port = try await listener.start { conn in Task { try? await server.serve(conn) } }
        defer { listener.cancel() }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        let phone = TransferDevice(id: UUID(), name: "iPhone")

        // The first key is wrong; the client moves on to the next.
        let client = try await TransferClient.connect(
            to: endpoint, keys: [TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256)), key], me: phone)
        XCTAssertEqual(client.server, mac)

        let m = try await client.manifest()
        XCTAssertEqual(m.albums.count, 1)
        XCTAssertEqual(m.albums[0].files.map(\.sha256), ["", ""], "manifest doesn't hash; FileBegin does")
        XCTAssertEqual(m.albums[0].files.map(\.size), [Int64(audio.count), 3])

        let cover = try await client.cover(album: album.id)
        XCTAssertEqual(cover, album.artworkData)

        // A partial left by an earlier attempt is resumed, not restarted.
        let dest = dir.appendingPathComponent("phone/01 One.flac")
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try audio.prefix(700_000).write(to: dest.appendingPathExtension("partial"))
        let firstSeen = ProgressLog()
        try await client.download(album: album.id, fileIndex: 0, to: dest) { got, _ in firstSeen.record(got) }
        XCTAssertEqual(try Data(contentsOf: dest), audio)
        XCTAssertEqual(firstSeen.first, 700_000)

        // Conversions aren't served yet; unknown files are not found.
        do { try await client.download(album: album.id, fileIndex: 1, encoding: .alac, to: dir.appendingPathComponent("x.m4a")); XCTFail() }
        catch let f as TransferFailure { XCTAssertEqual(f.code, .unsupportedEncoding) }
        do { try await client.download(album: UUID(), fileIndex: 0, to: dir.appendingPathComponent("y")); XCTFail() }
        catch let f as TransferFailure { XCTAssertEqual(f.code, .notFound) }

        client.close()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(events.all.first, .connected(phone))
        XCTAssertTrue(events.all.contains(.fileStarted(device: phone, albumID: album.id, fileIndex: 0, bytes: Int64(audio.count) - 700_000)))
        XCTAssertTrue(events.all.contains(.fileFinished(device: phone, albumID: album.id, fileIndex: 0, completed: true)))
        XCTAssertEqual(events.all.last, .disconnected(phone))
    }

    func testRequestsBeforeHelloAreRefused() async throws {
        let mac = TransferDevice(id: UUID(), name: "Mac")
        let server = TransferServer(device: mac, library: FolderLibrary(albums: [], device: mac))
        let key = TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256))
        let listener = try TransferListener(keys: [key], loopbackOnly: true)
        let port = try await listener.start { conn in Task { try? await server.serve(conn) } }
        defer { listener.cancel() }
        let c = try await TransferWireTests.connect(port: port, key: key)
        try await c.send(.requestManifest)
        guard case .control(.failure(let f)) = try await c.receive() else { return XCTFail() }
        XCTAssertEqual(f.code, .notTrusted)
        c.cancel()
    }

    func testPairingHelpersStoreBothSides() async throws {
        let macStore = PairingStore(store: InMemorySecretStore()), phoneStore = PairingStore(store: InMemorySecretStore())
        let mac = TransferDevice(id: macStore.localDeviceID(), name: "Mac")
        let phone = TransferDevice(id: phoneStore.localDeviceID(), name: "iPhone")
        let code = "424242"
        let codeKey = PairingCode.key(code: code, server: mac.id)
        let listener = try TransferListener(keys: [codeKey], loopbackOnly: true)
        let port = try await listener.start { conn in
            _ = Task { try await conn.start(); _ = try await TransferPairing.accept(conn, code: codeKey, me: mac, store: macStore) }
        }
        defer { listener.cancel() }
        let paired = try await TransferPairing.pair(endpoint: .hostPort(host: "127.0.0.1", port: port), code: code,
                                                    server: mac.id, me: phone, store: phoneStore)
        XCTAssertEqual(paired.id, mac.id)
        for _ in 0..<50 where macStore.key(for: phone.id) == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(macStore.key(for: phone.id), phoneStore.key(for: mac.id))
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TransferServerEvent] = []
    func append(_ e: TransferServerEvent) { lock.withLock { items.append(e) } }
    var all: [TransferServerEvent] { lock.withLock { items } }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []
    func record(_ v: Int64) { lock.withLock { values.append(v) } }
    var first: Int64? { lock.withLock { values.first } }
}
