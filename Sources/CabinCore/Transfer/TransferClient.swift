import Foundation
import Network

/// The receiving side, one request at a time: connect with the first key that works, read the
/// manifest, download files with resume. The iPhone's download engine (I5) can run several of
/// these in parallel; the `cabin-transfer` CLI uses one to check a Mac without the iPhone.
public final class TransferClient: Sendable {
    public let connection: TransferConnection
    /// The sender, from its `hello`.
    public let server: TransferDevice
    private let ids = RequestIDs()

    private init(connection: TransferConnection, server: TransferDevice) {
        self.connection = connection
        self.server = server
    }

    public enum ClientError: Error, Equatable {
        case noKeys
        case unexpectedReply(String)
        /// The Mac's Cabin predates push (it closed the connection on `subscribe`).
        case pushUnsupported
    }

    /// Try each key in order (best first, from `TransferTrust.clientKeys`), then say hello.
    public static func connect(to endpoint: NWEndpoint, keys: [TransferKey], me: TransferDevice,
                               timeout: TimeInterval = 10) async throws -> TransferClient {
        var lastError: Error = ClientError.noKeys
        for key in keys {
            let c = TransferConnection(to: endpoint, key: key)
            do {
                try await c.start(timeout: timeout)
            } catch {
                lastError = error
                continue
            }
            try await c.send(.hello(Hello(device: me)))
            switch try await c.receive() {
            case .control(.hello(let h)): return TransferClient(connection: c, server: h.device)
            case .control(.failure(let f)): c.cancel(); throw f
            case let other: c.cancel(); throw ClientError.unexpectedReply("\(other)")
            }
        }
        throw lastError
    }

    public func close() { connection.cancel() }

    public func manifest() async throws -> LibraryManifest {
        try await connection.send(.requestManifest)
        while true {
            switch try await connection.receive() {
            case .control(.manifest(let m)): return m
            case .control(.failure(let f)): throw f
            default: continue
            }
        }
    }

    /// The album's inline cover bytes (checked against the hash the sender gives).
    public func cover(album: UUID) async throws -> Data {
        let id = ids.next()
        try await connection.send(.requestCover(CoverRequest(requestID: id, albumID: album)))
        var data = Data()
        var expected: FileBegin?
        while true {
            switch try await connection.receive() {
            case .control(.fileBegin(let b)) where b.requestID == id: expected = b
            case .chunk(let rid, _, let chunk) where rid == id: data.append(chunk)
            case .control(.fileEnd(let rid)) where rid == id:
                guard let b = expected, Int64(data.count) == b.size, FileDigest.sha256(of: data) == b.sha256 else {
                    throw PartialFile.PartialError.hashMismatch
                }
                return data
            case .control(.failure(let f)) where f.requestID == id || f.requestID == nil: throw f
            default: continue
            }
        }
    }

    /// Download one file to `destination`, resuming from `<destination>.partial` if an earlier
    /// attempt left one. Verified against the sender's SHA-256 before it's moved into place.
    @discardableResult
    public func download(album: UUID, fileIndex: Int, encoding: TransferEncoding = .original, to destination: URL,
                         progress: (@Sendable (_ received: Int64, _ total: Int64) -> Void)? = nil) async throws -> URL {
        let partialURL = destination.appendingPathExtension("partial")
        let onDisk = ((try? FileManager.default.attributesOfItem(atPath: partialURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let url = try await fetch(album: album, fileIndex: fileIndex, encoding: encoding, from: onDisk,
                                  to: destination, progress: progress)
        return url
    }

    private func fetch(album: UUID, fileIndex: Int, encoding: TransferEncoding, from offset: Int64,
                       to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> URL {
        let id = ids.next()
        try await connection.send(.requestFile(FileRequest(requestID: id, albumID: album, fileIndex: fileIndex,
                                                           encoding: encoding, offset: offset)))
        var partial: PartialFile?
        while true {
            switch try await connection.receive() {
            case .control(.fileBegin(let b)) where b.requestID == id:
                let p = try PartialFile(destination: destination, expectedSize: b.size, expectedSHA256: b.sha256)
                if p.resumeOffset != b.offset {
                    // The partial was stale (bigger than the file now): drop it and start over.
                    p.discard()
                    try await connection.send(.cancel(requestID: id))
                    return try await fetch(album: album, fileIndex: fileIndex, encoding: encoding, from: 0,
                                           to: destination, progress: progress)
                }
                partial = p
                progress?(p.resumeOffset, b.size)
            case .chunk(let rid, let at, let data) where rid == id:
                guard let p = partial else { throw ClientError.unexpectedReply("chunk before fileBegin") }
                try p.append(data, at: at)
                progress?(p.resumeOffset, p.expectedSize)
            case .control(.fileEnd(let rid)) where rid == id:
                guard let p = partial else { throw ClientError.unexpectedReply("fileEnd before fileBegin") }
                return try p.finish()
            case .control(.failure(let f)) where f.requestID == id || f.requestID == nil:
                partial?.suspend()
                throw f
            default:
                continue
            }
        }
    }
}

// MARK: - Push (iPhone side)

/// What arrives on a push connection.
public enum PushEvent: Sendable, Equatable {
    case offer(PushOffer)
    /// The Mac stopped an offer; keep what already arrived.
    case cancelled(offerID: UUID)
}

extension TransferClient {
    /// Turn this connection into the push connection: the Mac may send offers on it from now on.
    /// Keep it open while Cabin is in front, and use other connections for the downloads (this
    /// one only carries push messages). Throws `ClientError.pushUnsupported` for a Mac without push.
    public func subscribe(timeout: TimeInterval = 10) async throws {
        try await connection.send(.subscribe)
        let c = connection
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            c.cancel()
        }
        defer { watchdog.cancel() }
        while true {
            let message: TransferMessage
            do { message = try await connection.receive() } catch { throw ClientError.pushUnsupported }
            switch message {
            case .control(.subscribed): return
            case .control(.failure(let f)): throw f
            default: continue
            }
        }
    }

    /// Wait for the next offer or cancel. Throws when the connection ends (Mac quit, sharing
    /// off, Wi-Fi gone): reconnect and subscribe again when the Mac shows up.
    public func nextPush() async throws -> PushEvent {
        while true {
            switch try await connection.receive() {
            case .control(.pushOffer(let o)): return .offer(o)
            case .control(.pushCancel(let id)): return .cancelled(offerID: id)
            default: continue
            }
        }
    }

    /// Accept (show "Receiving from Mac…") or turn down an offer.
    public func reply(_ reply: PushReply) async throws { try await connection.send(.pushReply(reply)) }

    /// Report an album's progress: `.receiving` now and then (bytes), then one final state.
    public func report(_ progress: PushProgress) async throws { try await connection.send(.pushProgress(progress)) }

    /// The user stopped receiving on the iPhone.
    public func cancelPush(_ offerID: UUID) async throws { try await connection.send(.pushCancel(offerID: offerID)) }
}

/// Request ids for one client.
final class RequestIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var last: UInt32 = 0
    func next() -> UInt32 { lock.withLock { last &+= 1; return last } }
}

// MARK: - Pairing sessions

/// The two halves of a code pairing (see `PairingCode` / `PairingHandshake`). Both end with the
/// peer stored in the `PairingStore`.
public enum TransferPairing {
    /// Mac side, on a connection from the pairing listener (already started).
    public static func accept(_ c: TransferConnection, code: TransferKey, me: TransferDevice,
                              store: PairingStore) async throws -> TrustedDevice {
        guard case .control(.pairKey(let theirs)) = try await c.receive() else {
            throw TransferClient.ClientError.unexpectedReply("expected pairKey")
        }
        let hs = PairingHandshake()
        try await c.send(.pairKey(PairKeyExchange(device: me, publicKey: hs.publicKey)))
        let key = try hs.deviceKey(peerPublicKey: theirs.publicKey, code: code, server: me.id, client: theirs.device.id)
        let device = TrustedDevice(id: theirs.device.id, name: theirs.device.name)
        try store.trust(device, key: key)
        return device
    }

    /// iPhone (or CLI) side: connect to the Mac's pairing listener with the typed code.
    /// - Parameter server: the Mac's transfer id, from its Bonjour TXT record.
    public static func pair(endpoint: NWEndpoint, code: String, server: UUID, me: TransferDevice,
                            store: PairingStore) async throws -> TrustedDevice {
        let key = PairingCode.key(code: code, server: server)
        let c = TransferConnection(to: endpoint, key: key)
        try await c.start(timeout: 10)
        defer { c.cancel() }
        let hs = PairingHandshake()
        try await c.send(.pairKey(PairKeyExchange(device: me, publicKey: hs.publicKey)))
        guard case .control(.pairKey(let mac)) = try await c.receive() else {
            throw TransferClient.ClientError.unexpectedReply("expected pairKey")
        }
        let deviceKey = try hs.deviceKey(peerPublicKey: mac.publicKey, code: key, server: server, client: me.id)
        let device = TrustedDevice(id: mac.device.id, name: mac.device.name)
        try store.trust(device, key: deviceKey)
        return device
    }
}
