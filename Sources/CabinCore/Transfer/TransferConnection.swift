import CryptoKit
import Foundation
import Network
import Security

/// One pre-shared key the TLS layer can use: the identity the client names and the secret.
public struct TransferKey: Sendable {
    public var identity: String
    public var secret: SymmetricKey
    public init(identity: String, secret: SymmetricKey) { self.identity = identity; self.secret = secret }
}

/// TLS with pre-shared keys over TCP, with the transfer framer on top.
///
/// Network.framework does not complete TLS 1.3 handshakes with external PSKs (tested on
/// macOS 27: `-9858 handshake failed`), so this pins TLS 1.2 with
/// `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`. ECDHE gives forward secrecy, which plain
/// `TLS_PSK_*` suites (Apple's TicTacToe sample) don't. The server still accepts a plain-PSK
/// suite if a client offers only that, so both ends check the negotiated suite after the
/// handshake (`TransferConnection.start`).
public enum TransferTLS {
    /// Bonjour type of the Mac's library listener (TXT: device id + name only).
    public static let serviceType = "_cabin-sync._tcp"
    /// Bonjour type of the pairing listener, up only while the Mac shows a pairing code.
    public static let pairingServiceType = "_cabin-pair._tcp"

    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 (RFC 7905), not named in the Swift overlay.
    public static let cipherSuite = tls_ciphersuite_t(rawValue: 0xCCAC)!

    /// Parameters for a listener (every trusted key) or a connection (the one key it uses).
    public static func parameters(keys: [TransferKey], peerToPeer: Bool = true) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        for key in keys {
            sec_protocol_options_add_pre_shared_key(sec, dispatchData(key.secret.withUnsafeBytes { Data($0) }),
                                                    dispatchData(Data(key.identity.utf8)))
        }
        sec_protocol_options_append_tls_ciphersuite(sec, cipherSuite)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10

        let params = NWParameters(tls: tls, tcp: tcp)
        params.includePeerToPeer = peerToPeer
        params.defaultProtocolStack.applicationProtocols.insert(
            NWProtocolFramer.Options(definition: TransferFramer.definition), at: 0)
        return params
    }

    /// Whether an established connection negotiated the forward-secret suite.
    public static func isSecure(_ connection: NWConnection) -> Bool {
        guard let md = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return false }
        let sec = md.securityProtocolMetadata
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(sec) == cipherSuite
    }

    private static func dispatchData(_ d: Data) -> __DispatchData {
        d.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    }
}

public enum TransferConnectionError: Error, Equatable {
    /// TLS failed: wrong key, unknown identity, or not a Cabin peer.
    case handshakeFailed(String)
    /// The handshake worked but not with the forward-secret suite.
    case insecureCipherSuite
    case closed
    case malformedFrame
    /// A control message encoded past `TransferFrameHeader.maxControlLength`. The peer's framer
    /// would drop the connection, so it is refused before anything is sent.
    case frameTooLarge(bytes: Int)
}

/// A framed, encrypted connection to a peer. Send control messages and chunks; receive them
/// one at a time in order. Safe to use from any task.
public final class TransferConnection: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue

    /// The underlying connection (from a listener, or `NWConnection(to:using:)` with
    /// `TransferTLS.parameters`).
    public init(_ connection: NWConnection) {
        self.connection = connection
        self.queue = DispatchQueue(label: "cabin.transfer.connection")
    }

    /// Connect to an endpoint (a Bonjour result or host/port) with one key.
    public convenience init(to endpoint: NWEndpoint, key: TransferKey) {
        self.init(NWConnection(to: endpoint, using: TransferTLS.parameters(keys: [key])))
    }

    /// Start and wait until the TLS handshake is done and the suite checked.
    public func start(timeout: TimeInterval = 15) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    if TransferTLS.isSecure(connection) {
                        once.run { cont.resume() }
                    } else {
                        connection.cancel()
                        once.run { cont.resume(throwing: TransferConnectionError.insecureCipherSuite) }
                    }
                case .waiting(let e), .failed(let e):
                    // A TLS failure parks the connection in .waiting; it won't fix itself.
                    connection.cancel()
                    once.run { cont.resume(throwing: TransferConnectionError.handshakeFailed("\(e)")) }
                case .cancelled:
                    once.run { cont.resume(throwing: TransferConnectionError.closed) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in
                once.run {
                    connection.cancel()
                    cont.resume(throwing: TransferConnectionError.handshakeFailed("timed out"))
                }
            }
        }
    }

    public func cancel() { connection.cancel() }

    // MARK: Send

    public func send(_ message: ControlMessage) async throws {
        try await send(TransferFrameHeader(kind: .control, length: 0), Self.encodeControl(message))
    }

    /// The control frame body for `message`; throws `frameTooLarge` past the cap.
    public static func encodeControl(_ message: ControlMessage) throws -> Data {
        let data = try JSONEncoder().encode(message)
        guard data.count <= Int(TransferFrameHeader.maxControlLength) else {
            throw TransferConnectionError.frameTooLarge(bytes: data.count)
        }
        return data
    }

    public func sendChunk(requestID: UInt32, offset: Int64, data: Data) async throws {
        guard data.count <= Int(TransferFrameHeader.maxChunkLength) else {
            throw TransferConnectionError.frameTooLarge(bytes: data.count)
        }
        try await send(TransferFrameHeader(kind: .chunk, requestID: requestID, offset: UInt64(offset), length: 0), data)
    }

    /// Send `fileBegin`, a byte range of a file as chunks, then `fileEnd`. Each chunk waits for
    /// the previous one to be handed to the network, so memory stays at one chunk.
    public func sendFile(requestID: UInt32, url: URL, name: String, size: Int64, sha256: String,
                         offset: Int64, length: Int64?, chunkSize: Int = 1 << 20) async throws {
        guard offset >= 0, offset <= size else {
            try await send(.failure(TransferFailure(requestID: requestID, code: .rangeNotSatisfiable)))
            return
        }
        let count = min(length ?? (size - offset), size - offset)
        try await send(.fileBegin(FileBegin(requestID: requestID, name: name, size: size, sha256: sha256,
                                            offset: offset, length: count)))
        try await FileRange.read(url, offset: offset, length: count, chunkSize: chunkSize) { at, data in
            try await self.sendChunk(requestID: requestID, offset: at, data: data)
        }
        try await send(.fileEnd(requestID: requestID))
    }

    private func send(_ header: TransferFrameHeader, _ data: Data) async throws {
        let message = NWProtocolFramer.Message(definition: TransferFramer.definition)
        message[TransferFramer.headerKey] = header
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [message])
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true,
                            completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    // MARK: Receive

    /// The next frame. Throws `.closed` when the peer goes away.
    public func receive() async throws -> TransferMessage {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TransferMessage, Error>) in
            connection.receiveMessage { content, context, _, error in
                if let error { cont.resume(throwing: error); return }
                guard let message = context?.protocolMetadata(definition: TransferFramer.definition) as? NWProtocolFramer.Message,
                      let header = message[TransferFramer.headerKey] as? TransferFrameHeader else {
                    cont.resume(throwing: TransferConnectionError.closed); return
                }
                let data = content ?? Data()
                switch header.kind {
                case .control:
                    guard let control = try? JSONDecoder().decode(ControlMessage.self, from: data) else {
                        cont.resume(throwing: TransferConnectionError.malformedFrame); return
                    }
                    cont.resume(returning: .control(control))
                case .chunk:
                    cont.resume(returning: .chunk(requestID: header.requestID, offset: Int64(header.offset), data: data))
                }
            }
        }
    }
}

/// Listens for transfer connections with a fixed set of keys. Changing the keys (a device
/// paired or removed) means a new listener: Network.framework fixes TLS options per listener.
public final class TransferListener: @unchecked Sendable {
    public let listener: NWListener
    private let queue = DispatchQueue(label: "cabin.transfer.listener")

    /// - Parameters:
    ///   - service: Bonjour advertisement, e.g. `NWListener.Service(name: nil, type: TransferTLS.serviceType, txtRecord: …)`.
    ///   - port: `.any` in normal use.
    public init(keys: [TransferKey], port: NWEndpoint.Port = .any, service: NWListener.Service? = nil,
                loopbackOnly: Bool = false) throws {
        let params = TransferTLS.parameters(keys: keys, peerToPeer: !loopbackOnly)
        if loopbackOnly { params.requiredInterfaceType = .loopback }
        listener = try NWListener(using: params, on: port)
        listener.service = service
    }

    /// Start; returns the bound port. Each accepted connection is handed over un-started:
    /// call `start()` on it (which runs the handshake) before using it.
    public func start(onConnection: @escaping @Sendable (TransferConnection) -> Void) async throws -> NWEndpoint.Port {
        listener.newConnectionHandler = { onConnection(TransferConnection($0)) }
        let once = Once()
        return try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.run { cont.resume(returning: listener.port ?? .any) }
                case .failed(let e), .waiting(let e): once.run { cont.resume(throwing: e) }
                case .cancelled: once.run { cont.resume(throwing: TransferConnectionError.closed) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func cancel() { listener.cancel() }
}

/// Runs a block at most once, from any thread (continuation resumes).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        let first = lock.withLock { () -> Bool in defer { done = true }; return !done }
        if first { body() }
    }
}
