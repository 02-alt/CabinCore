import Foundation

/// What a sender serves: the manifest, and the files and covers it lists. The Mac app adapts
/// its library to this; tests use a folder.
public protocol TransferLibrary: Sendable {
    func manifest() async throws -> LibraryManifest
    /// The file behind (album, index). Only files the manifest lists — never a path from the peer.
    func fileURL(album: UUID, index: Int) async -> URL?
    func cover(album: UUID) async -> Data?
    /// Hashes for `FileBegin` (computed on demand, cached).
    var hashes: FileHashCache { get }
    /// The file delivered as `encoding`: the original, or a converted copy (ALAC/AAC 256) the
    /// library makes and caches. Throw `TransferFailure(.unsupportedEncoding)` when it can't.
    /// The default serves originals only.
    func file(album: UUID, index: Int, encoding: TransferEncoding) async throws -> URL?
}

extension TransferLibrary {
    public func file(album: UUID, index: Int, encoding: TransferEncoding) async throws -> URL? {
        guard encoding == .original else {
            throw TransferFailure(code: .unsupportedEncoding, message: "Conversion isn't available on this Mac.")
        }
        return await fileURL(album: album, index: index)
    }
}

/// What happens on a server, for the app's UI and its sleep assertion.
public enum TransferServerEvent: Sendable, Equatable {
    case connected(TransferDevice)
    case disconnected(TransferDevice?)
    case fileStarted(device: TransferDevice?, albumID: UUID, fileIndex: Int, bytes: Int64)
    case fileFinished(device: TransferDevice?, albumID: UUID, fileIndex: Int, completed: Bool)
    /// A device opened its push connection (`subscribe`) / it went away.
    case pushSubscribed(TransferDevice)
    case pushUnsubscribed(TransferDevice)
    case pushReply(device: TransferDevice, PushReply)
    case pushProgress(device: TransferDevice, PushProgress)
    /// The iPhone stopped an offer.
    case pushCancelled(device: TransferDevice, offerID: UUID)
}

/// Serves one library to trusted peers: hello, manifest, ranged files and covers, cancel.
/// Several requests per connection run at once (up to `maxConcurrentRequests`).
public final class TransferServer: Sendable {
    public let device: TransferDevice
    public let library: any TransferLibrary
    public static let maxConcurrentRequests = 4
    private let events: @Sendable (TransferServerEvent) -> Void
    private let push = PushHub()

    public init(device: TransferDevice, library: any TransferLibrary,
                events: @escaping @Sendable (TransferServerEvent) -> Void = { _ in }) {
        self.device = device
        self.library = library
        self.events = events
    }

    /// Run the handshake and serve until the peer goes away. A failed handshake (wrong key)
    /// throws; a session that ends normally returns.
    public func serve(_ c: TransferConnection) async throws {
        try await c.start()
        let session = Session()
        defer { c.cancel() }
        do {
            while true {
                guard case .control(let control) = try await c.receive() else { continue }
                switch control {
                case .hello(let h):
                    guard h.protocolVersion == transferProtocolVersion else {
                        try await c.send(.failure(TransferFailure(code: .unsupportedVersion,
                                                                  message: "Update Cabin on both devices.")))
                        return await end(session, c)
                    }
                    await session.setPeer(h.device)
                    events(.connected(h.device))
                    try await c.send(.hello(Hello(device: device)))
                case .requestManifest:
                    guard await session.peer != nil else { try await c.send(.failure(TransferFailure(code: .notTrusted, message: "hello first"))); continue }
                    do { try await c.send(.manifest(library.manifest())) }
                    catch TransferConnectionError.frameTooLarge(let bytes) {
                        // Tell the peer why instead of a frame its framer would drop.
                        try await c.send(.failure(TransferFailure(code: .internalError,
                            message: "The library list is \(bytes >> 20) MB, over the \(TransferFrameHeader.maxControlLength >> 20) MB limit.")))
                    }
                    catch let e as TransferConnectionError { throw e }
                    catch { try await c.send(.failure(TransferFailure(code: .internalError, message: "\(error)"))) }
                case .requestFile(let r):
                    try await spawn(r.requestID, on: c, session) { try await self.sendFile(r, on: c, peer: await session.peer) }
                case .requestCover(let r):
                    try await spawn(r.requestID, on: c, session) { try await self.sendCover(r, on: c) }
                case .cancel(let id):
                    await session.cancel(id)
                case .subscribe:
                    guard let peer = await session.peer else {
                        try await c.send(.failure(TransferFailure(code: .notTrusted, message: "hello first"))); continue
                    }
                    await session.setSubscribed()
                    await push.add(peer, c)
                    try await c.send(.subscribed)
                    events(.pushSubscribed(peer))
                case .pushReply(let r):
                    if let peer = await session.peer { events(.pushReply(device: peer, r)) }
                case .pushProgress(let p):
                    if let peer = await session.peer { events(.pushProgress(device: peer, p)) }
                case .pushCancel(let id):
                    if let peer = await session.peer { events(.pushCancelled(device: peer, offerID: id)) }
                default:
                    break
                }
            }
        } catch {}
        await end(session, c)
    }

    private func end(_ session: Session, _ c: TransferConnection) async {
        await session.cancelAll()
        let peer = await session.peer
        if let peer, await session.subscribed, await push.remove(peer, c) { events(.pushUnsubscribed(peer)) }
        events(.disconnected(peer))
    }

    // MARK: Push

    /// Devices with a push connection open right now.
    public func pushTargets() async -> [TransferDevice] { await push.devices }

    /// Send `offer` to `device`'s push connection. Its answer comes as `.pushReply`, then
    /// `.pushProgress` per album. Throws `PushError.notSubscribed` when the device isn't there.
    public func send(_ offer: PushOffer, to device: UUID) async throws {
        guard let c = await push.connection(for: device) else { throw PushError.notSubscribed }
        try await c.send(.pushOffer(offer))
    }

    /// Stop an offer on the device (it keeps what already arrived).
    public func cancel(offer: UUID, on device: UUID) async {
        try? await push.connection(for: device)?.send(.pushCancel(offerID: offer))
    }

    public enum PushError: Error, Equatable { case notSubscribed }

    /// The open push connection per device (the newest wins: a phone that reconnects replaces
    /// its old one).
    private actor PushHub {
        private var targets: [UUID: (device: TransferDevice, connection: TransferConnection)] = [:]
        var devices: [TransferDevice] { targets.values.map(\.device).sorted { $0.name < $1.name } }
        func add(_ d: TransferDevice, _ c: TransferConnection) { targets[d.id] = (d, c) }
        func connection(for id: UUID) -> TransferConnection? { targets[id]?.connection }
        /// True when this removed the device (an older connection ending after a newer one
        /// subscribed doesn't take the newer one away).
        func remove(_ d: TransferDevice, _ c: TransferConnection) -> Bool {
            guard targets[d.id]?.connection === c else { return false }
            targets[d.id] = nil
            return true
        }
    }

    private func spawn(_ id: UInt32, on c: TransferConnection, _ session: Session,
                       _ work: @escaping @Sendable () async throws -> Void) async throws {
        guard await session.peer != nil else {
            try await c.send(.failure(TransferFailure(requestID: id, code: .notTrusted, message: "hello first"))); return
        }
        guard await session.activeCount < Self.maxConcurrentRequests else {
            try await c.send(.failure(TransferFailure(requestID: id, code: .busy))); return
        }
        let task = Task {
            do { try await work() }
            catch is CancellationError {}
            catch let f as TransferFailure { try? await c.send(.failure(f)) }
            catch { try? await c.send(.failure(TransferFailure(requestID: id, code: .internalError, message: "\(error)"))) }
            await session.finish(id)
        }
        await session.add(id, task)
    }

    private func sendFile(_ r: FileRequest, on c: TransferConnection, peer: TransferDevice?) async throws {
        guard let original = await library.fileURL(album: r.albumID, index: r.fileIndex) else {
            throw TransferFailure(requestID: r.requestID, code: .notFound)
        }
        let url: URL
        do {
            guard let u = try await library.file(album: r.albumID, index: r.fileIndex, encoding: r.encoding) else {
                throw TransferFailure(requestID: r.requestID, code: .notFound)
            }
            url = u
        } catch var f as TransferFailure {
            f.requestID = r.requestID
            throw f
        }
        // A converted file goes under the original's name with the new extension.
        let name = r.encoding == .original ? original.lastPathComponent
            : FileEntry(index: r.fileIndex, name: original.lastPathComponent, size: 0, sha256: "", format: .other)
                .deliveredName(for: r.encoding)
        let hashes = library.hashes
        let d = try await Task.detached(priority: .userInitiated) { try hashes.digest(of: url) }.value
        events(.fileStarted(device: peer, albumID: r.albumID, fileIndex: r.fileIndex, bytes: d.size - r.offset))
        var completed = false
        defer { events(.fileFinished(device: peer, albumID: r.albumID, fileIndex: r.fileIndex, completed: completed)) }
        try await c.sendFile(requestID: r.requestID, url: url, name: name, size: d.size,
                             sha256: d.sha256, offset: r.offset, length: r.length)
        completed = true
    }

    private func sendCover(_ r: CoverRequest, on c: TransferConnection) async throws {
        guard let data = await library.cover(album: r.albumID) else {
            throw TransferFailure(requestID: r.requestID, code: .notFound)
        }
        try await c.send(.fileBegin(FileBegin(requestID: r.requestID, name: "cover", size: Int64(data.count),
                                              sha256: FileDigest.sha256(of: data), offset: 0, length: Int64(data.count))))
        var at = 0
        while at < data.count {
            let end = min(at + (1 << 20), data.count)
            try await c.sendChunk(requestID: r.requestID, offset: Int64(at), data: data.subdata(in: at..<end))
            at = end
        }
        try await c.send(.fileEnd(requestID: r.requestID))
    }

    /// Per-connection state.
    private actor Session {
        var peer: TransferDevice?
        var subscribed = false
        func setSubscribed() { subscribed = true }
        var tasks: [UInt32: Task<Void, Never>] = [:]
        var activeCount: Int { tasks.count }
        func setPeer(_ d: TransferDevice) { peer = d }
        func add(_ id: UInt32, _ t: Task<Void, Never>) { tasks[id]?.cancel(); tasks[id] = t }
        func finish(_ id: UInt32) { tasks[id] = nil }
        func cancel(_ id: UInt32) { tasks.removeValue(forKey: id)?.cancel() }
        func cancelAll() { for t in tasks.values { t.cancel() }; tasks = [:] }
    }
}
