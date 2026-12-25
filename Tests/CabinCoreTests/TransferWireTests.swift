import CryptoKit
import Network
import XCTest
@testable import CabinCore

final class TransferWireTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testHeaderRoundTripsAndRejectsOversizedFrames() {
        let h = TransferFrameHeader(kind: .chunk, requestID: 7, offset: 1 << 33, length: 1234)
        let parsed = h.encoded.withUnsafeBytes { TransferFrameHeader($0) }
        XCTAssertEqual(parsed, h)
        let huge = TransferFrameHeader(kind: .chunk, length: TransferFrameHeader.maxChunkLength + 1)
        XCTAssertNil(huge.encoded.withUnsafeBytes { TransferFrameHeader($0) })
        var bad = h.encoded; bad[0] = 99
        XCTAssertNil(bad.withUnsafeBytes { TransferFrameHeader($0) })
    }

    func testPartialFileResumesAndVerifies() throws {
        let bytes = Data((0..<10_000).map { UInt8($0 % 251) })
        let dest = dir.appendingPathComponent("song.flac")
        let sha = FileDigest.sha256(of: bytes)
        let first = try PartialFile(destination: dest, expectedSize: Int64(bytes.count), expectedSHA256: sha)
        try first.append(bytes.prefix(4000), at: 0)
        first.suspend()

        let resumed = try PartialFile(destination: dest, expectedSize: Int64(bytes.count), expectedSHA256: sha)
        XCTAssertEqual(resumed.resumeOffset, 4000)
        XCTAssertThrowsError(try resumed.append(bytes.suffix(10), at: 9990))
        try resumed.append(bytes.suffix(from: 4000), at: 4000)
        XCTAssertEqual(try Data(contentsOf: resumed.finish()), bytes)

        let wrong = try PartialFile(destination: dir.appendingPathComponent("x"), expectedSize: 3, expectedSHA256: "00")
        try wrong.append(Data([1, 2, 3]), at: 0)
        XCTAssertThrowsError(try wrong.finish()) { XCTAssertEqual($0 as? PartialFile.PartialError, .hashMismatch) }
    }

    /// Mac and iPhone over loopback: handshake, manifest, then a file in two goes (a dropped
    /// connection, then a ranged resume on a new connection).
    func testLoopbackManifestAndResumedFile() async throws {
        let audio = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let src = dir.appendingPathComponent("01.flac")
        try audio.write(to: src)
        let sha = FileDigest.sha256(of: audio)
        let albumID = UUID()
        let mac = TransferDevice(id: UUID(), name: "Mac")
        let manifest = LibraryManifest(device: mac, albums: [
            AlbumEntry(id: albumID, source: .imported, title: "LP", artist: "A", dedupeKey: "ta:lp|a",
                       metadata: Data("{}".utf8), cover: nil,
                       files: [FileEntry(index: 0, name: "01.flac", size: Int64(audio.count), sha256: sha, format: .flac)],
                       singleFile: false, contentHash: "h")
        ], playlists: [])

        let key = TransferKey(identity: "dev.v1:test", secret: SymmetricKey(size: .bits256))
        let listener = try TransferListener(keys: [key], loopbackOnly: true)
        let port = try await listener.start { conn in
            Task { try? await Self.serve(conn, manifest: manifest, file: src) }
        }
        defer { listener.cancel() }

        let dest = dir.appendingPathComponent("phone/01.flac")
        // First connection: fetch the manifest and only the first 1 MB + a bit, then drop.
        do {
            let c = try await Self.connect(port: port, key: key)
            try await c.send(.hello(Hello(device: TransferDevice(id: UUID(), name: "iPhone"))))
            guard case .control(.hello(let h)) = try await c.receive() else { return XCTFail("no hello") }
            XCTAssertEqual(h.device, mac)
            try await c.send(.requestManifest)
            guard case .control(.manifest(let got)) = try await c.receive() else { return XCTFail("no manifest") }
            XCTAssertEqual(got, manifest)

            let partial = try PartialFile(destination: dest, expectedSize: Int64(audio.count), expectedSHA256: sha)
            try await c.send(.requestFile(FileRequest(requestID: 1, albumID: albumID, fileIndex: 0, length: 1_200_000)))
            try await Self.download(c, requestID: 1, into: partial)
            XCTAssertEqual(partial.resumeOffset, 1_200_000)
            partial.suspend()
            c.cancel()
        }
        // Second connection: resume from the partial's size.
        let c = try await Self.connect(port: port, key: key)
        let partial = try PartialFile(destination: dest, expectedSize: Int64(audio.count), expectedSHA256: sha)
        XCTAssertEqual(partial.resumeOffset, 1_200_000)
        try await c.send(.requestFile(FileRequest(requestID: 2, albumID: albumID, fileIndex: 0, offset: partial.resumeOffset)))
        try await Self.download(c, requestID: 2, into: partial)
        XCTAssertEqual(try Data(contentsOf: partial.finish()), audio)
        c.cancel()
    }

    func testWrongKeyFailsHandshake() async throws {
        let listener = try TransferListener(keys: [TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256))],
                                            loopbackOnly: true)
        let port = try await listener.start { conn in Task { try? await conn.start() } }
        defer { listener.cancel() }
        do {
            _ = try await Self.connect(port: port, key: TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256)))
            XCTFail("handshake should fail with the wrong key")
        } catch let e as TransferConnectionError {
            guard case .handshakeFailed = e else { return XCTFail("\(e)") }
        }
    }

    /// A peer that offers only a plain-PSK suite (no ECDHE, no forward secrecy) is refused even
    /// though Network.framework's server would accept it.
    func testPlainPSKSuiteIsRefused() async throws {
        let key = TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256))
        let listener = try TransferListener(keys: [key], loopbackOnly: true)
        let port = try await listener.start { conn in Task { try? await conn.start() } }
        defer { listener.cancel() }

        let tls = NWProtocolTLS.Options()
        let secret = key.secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(key.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x00A8)!)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let params = NWParameters(tls: tls, tcp: .init())
        params.defaultProtocolStack.applicationProtocols.insert(NWProtocolFramer.Options(definition: TransferFramer.definition), at: 0)
        let c = TransferConnection(NWConnection(to: .hostPort(host: "127.0.0.1", port: port), using: params))
        do {
            try await c.start(timeout: 5)
            XCTFail("plain PSK must be refused")
        } catch let e as TransferConnectionError {
            XCTAssertEqual(e, .insecureCipherSuite)
        }
    }

    /// A Mac with nothing paired and no iCloud secret still advertises (so the iPhone can offer
    /// the code), but refuses every connection.
    func testListenerWithNoKeysStartsAndRefuses() async throws {
        let listener = try TransferListener(keys: [], loopbackOnly: true)
        let port = try await listener.start { conn in Task { try? await conn.start() } }
        defer { listener.cancel() }
        do {
            _ = try await Self.connect(port: port, key: TransferKey(identity: "acct.v1", secret: SymmetricKey(size: .bits256)))
            XCTFail("no keys → no handshake")
        } catch {}
    }

    // MARK: Helpers

    static func connect(port: NWEndpoint.Port, key: TransferKey) async throws -> TransferConnection {
        let c = TransferConnection(to: .hostPort(host: "127.0.0.1", port: port), key: key)
        try await c.start(timeout: 5)
        return c
    }

    /// A minimal server loop: what the Mac side (M2) will do.
    static func serve(_ c: TransferConnection, manifest: LibraryManifest, file: URL) async throws {
        try await c.start()
        while true {
            guard case .control(let msg) = try await c.receive() else { continue }
            switch msg {
            case .hello: try await c.send(.hello(Hello(device: manifest.device)))
            case .requestManifest: try await c.send(.manifest(manifest))
            case .requestFile(let r):
                guard let f = manifest.album(r.albumID)?.files[safe: r.fileIndex] else {
                    try await c.send(.failure(TransferFailure(requestID: r.requestID, code: .notFound))); continue
                }
                try await c.sendFile(requestID: r.requestID, url: file, name: f.name, size: f.size, sha256: f.sha256,
                                     offset: r.offset, length: r.length, chunkSize: 256 * 1024)
            default: break
            }
        }
    }

    static func download(_ c: TransferConnection, requestID: UInt32, into partial: PartialFile) async throws {
        while true {
            switch try await c.receive() {
            case .control(.fileBegin(let b)):
                XCTAssertEqual(b.offset, partial.resumeOffset)
                XCTAssertEqual(b.sha256, partial.expectedSHA256)
            case .chunk(let id, let offset, let data) where id == requestID:
                try partial.append(data, at: offset)
            case .control(.fileEnd(let id)) where id == requestID:
                return
            case .control(.failure(let f)):
                throw f
            default: break
            }
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
