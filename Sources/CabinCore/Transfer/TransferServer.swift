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
}

/// What happens on a server, for the app's UI and its sleep assertion.
public enum TransferServerEvent: Sendable, Equatable {
    case connected(TransferDevice)
    case disconnected(TransferDevice?)
    case fileStarted(device: TransferDevice?, albumID: UUID, fileIndex: Int, bytes: Int64)
    case fileFinished(device: TransferDevice?, albumID: UUID, fileIndex: Int, completed: Bool)
}

/// Serves one library to trusted peers: hello, manifest, ranged files and covers, cancel.
/// Several requests per connection run at once (up to `maxConcurrentRequests`).
public final class TransferServer: Sendable {
    public let device: TransferDevice
    public let library: any TransferLibrary
    public static let maxConcurrentRequests = 4
    private let events: @Sendable (TransferServerEvent) -> Void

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
                        return await end(session)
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
                default:
                    break
                }
            }
        } catch {}
        await end(session)
    }

    private func end(_ session: Session) async {
        await session.cancelAll()
        events(.disconnected(await session.peer))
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
        guard r.encoding == .original else {
            throw TransferFailure(requestID: r.requestID, code: .unsupportedEncoding, message: "Conversion isn't available yet.")
        }
        guard let url = await library.fileURL(album: r.albumID, index: r.fileIndex) else {
            throw TransferFailure(requestID: r.requestID, code: .notFound)
        }
        let hashes = library.hashes
        let d = try await Task.detached(priority: .userInitiated) { try hashes.digest(of: url) }.value
        events(.fileStarted(device: peer, albumID: r.albumID, fileIndex: r.fileIndex, bytes: d.size - r.offset))
        var completed = false
        defer { events(.fileFinished(device: peer, albumID: r.albumID, fileIndex: r.fileIndex, completed: completed)) }
        try await c.sendFile(requestID: r.requestID, url: url, name: url.lastPathComponent, size: d.size,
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
        var tasks: [UInt32: Task<Void, Never>] = [:]
        var activeCount: Int { tasks.count }
        func setPeer(_ d: TransferDevice) { peer = d }
        func add(_ id: UInt32, _ t: Task<Void, Never>) { tasks[id]?.cancel(); tasks[id] = t }
        func finish(_ id: UInt32) { tasks[id] = nil }
        func cancel(_ id: UInt32) { tasks.removeValue(forKey: id)?.cancel() }
        func cancelAll() { for t in tasks.values { t.cancel() }; tasks = [:] }
    }
}
