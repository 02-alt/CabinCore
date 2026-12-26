import Foundation

/// The protocol version both sides send in `hello`. A peer with a different major version is
/// told to update instead of being half-understood.
public let transferProtocolVersion = 1

/// The JSON messages of the transfer protocol. File and cover bytes travel in chunk frames
/// between `fileBegin` and `fileEnd`, tagged with the request id.
///
/// Flow (iPhone pulls): hello ⇄ hello → requestManifest → manifest → requestCover/requestFile
/// → fileBegin, chunks…, fileEnd (or failure). Several requests can be in flight; cancel stops
/// one. A resumed file asks again from the size of its `.partial`.
///
/// Push (Mac sends): the iPhone keeps a connection open with hello → subscribe ⇄ subscribed;
/// the Mac sends pushOffer, the iPhone answers pushReply, pulls the files as above and reports
/// pushProgress per album. Only a subscribed peer ever gets a push message, so peers from
/// before push still work (same protocol version).
public enum ControlMessage: Codable, Sendable, Equatable {
    case hello(Hello)
    case requestManifest
    case manifest(LibraryManifest)
    case requestFile(FileRequest)
    case requestCover(CoverRequest)
    case fileBegin(FileBegin)
    case fileEnd(requestID: UInt32)
    case cancel(requestID: UInt32)
    case failure(TransferFailure)
    /// Pairing listener only: each side's device and X25519 public key (`PairingHandshake`).
    case pairKey(PairKeyExchange)

    // Push (the Mac sends albums to the iPhone). See TRANSFER.md › Push.
    /// iPhone → Mac, after hello, on a connection it keeps open while Cabin is in front:
    /// "send me albums here". The Mac answers `subscribed`.
    case subscribe
    case subscribed
    /// Mac → iPhone: albums (and playlists) to fetch. The iPhone answers `pushReply`, then pulls
    /// the files with the usual requests on download connections.
    case pushOffer(PushOffer)
    case pushReply(PushReply)
    /// iPhone → Mac: how an offered album is going.
    case pushProgress(PushProgress)
    /// Either side: stop an offer. The iPhone keeps what already arrived.
    case pushCancel(offerID: UUID)
}

/// Albums the Mac sends. Entries are self-contained (the iPhone doesn't need the manifest) and
/// follow the pull rules: only albums with files, imported ones.
public struct PushOffer: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var from: TransferDevice
    public var albums: [AlbumEntry]
    /// Playlists/sets to recreate, already trimmed to the offered albums.
    public var playlists: [PlaylistEntry]
    /// What to ask for per file (`FileEntry.encoding(for:)`), the Mac's Settings › iPhone choice.
    public var options: TransferOptions

    public init(id: UUID = UUID(), from: TransferDevice, albums: [AlbumEntry], playlists: [PlaylistEntry] = [],
                options: TransferOptions = TransferOptions()) {
        self.id = id; self.from = from; self.albums = albums; self.playlists = playlists; self.options = options
    }

    /// Estimated bytes for the whole offer under its options.
    public var estimatedBytes: Int64 {
        albums.reduce(0) { sum, a in sum + a.files.reduce(0) { $0 + $1.estimatedSize(for: $1.encoding(for: options)) } }
    }
}

public struct PushReply: Codable, Sendable, Equatable {
    public var offerID: UUID
    public var accepted: Bool
    /// Why not, in words for the Mac's sheet ("Not enough space on iPhone").
    public var message: String?
    public init(offerID: UUID, accepted: Bool, message: String? = nil) {
        self.offerID = offerID; self.accepted = accepted; self.message = message
    }
}

public struct PushProgress: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// Files are coming in; `received`/`total` are bytes.
        case receiving
        /// All files arrived and the album is in the iPhone's library.
        case received
        /// The iPhone already had it (no files were fetched).
        case alreadyOnDevice
        case failed
    }
    public var offerID: UUID
    public var albumID: UUID
    public var state: State
    public var received: Int64
    public var total: Int64
    public var message: String?

    public init(offerID: UUID, albumID: UUID, state: State, received: Int64 = 0, total: Int64 = 0, message: String? = nil) {
        self.offerID = offerID; self.albumID = albumID; self.state = state
        self.received = received; self.total = total; self.message = message
    }

    /// Received, already there or failed: nothing more will come for this album.
    public var isFinal: Bool { state != .receiving }
}

public struct PairKeyExchange: Codable, Sendable, Equatable {
    public var device: TransferDevice
    public var publicKey: Data
    public init(device: TransferDevice, publicKey: Data) { self.device = device; self.publicKey = publicKey }
}

public struct Hello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var device: TransferDevice
    public init(protocolVersion: Int = transferProtocolVersion, device: TransferDevice) {
        self.protocolVersion = protocolVersion; self.device = device
    }
}

/// Ask for one file of an album, or a byte range of it (resume).
public struct FileRequest: Codable, Sendable, Equatable {
    public var requestID: UInt32
    public var albumID: UUID
    public var fileIndex: Int
    public var encoding: TransferEncoding
    /// First byte wanted, within the delivered representation.
    public var offset: Int64
    /// Bytes wanted from `offset`; `nil` = to the end.
    public var length: Int64?

    public init(requestID: UInt32, albumID: UUID, fileIndex: Int, encoding: TransferEncoding = .original,
                offset: Int64 = 0, length: Int64? = nil) {
        self.requestID = requestID; self.albumID = albumID; self.fileIndex = fileIndex
        self.encoding = encoding; self.offset = offset; self.length = length
    }
}

public struct CoverRequest: Codable, Sendable, Equatable {
    public var requestID: UInt32
    public var albumID: UUID
    public init(requestID: UInt32, albumID: UUID) { self.requestID = requestID; self.albumID = albumID }
}

/// Sent before the chunks of a file. `size` and `sha256` describe the whole delivered file
/// (for a converted file they're only known here, not in the manifest), so a resumed
/// download can tell the file didn't change under it.
public struct FileBegin: Codable, Sendable, Equatable {
    public var requestID: UInt32
    public var name: String
    public var size: Int64
    public var sha256: String
    /// The range that follows.
    public var offset: Int64
    public var length: Int64

    public init(requestID: UInt32, name: String, size: Int64, sha256: String, offset: Int64, length: Int64) {
        self.requestID = requestID; self.name = name; self.size = size; self.sha256 = sha256
        self.offset = offset; self.length = length
    }
}

public struct TransferFailure: Codable, Sendable, Equatable, Error {
    public enum Code: String, Codable, Sendable {
        case notFound, rangeNotSatisfiable, unsupportedVersion, unsupportedEncoding, busy, cancelled, notTrusted, internalError
    }
    public var requestID: UInt32?
    public var code: Code
    public var message: String?
    public init(requestID: UInt32? = nil, code: Code, message: String? = nil) {
        self.requestID = requestID; self.code = code; self.message = message
    }
}

/// What a `TransferConnection` receives.
public enum TransferMessage: Sendable, Equatable {
    case control(ControlMessage)
    case chunk(requestID: UInt32, offset: Int64, data: Data)
}
