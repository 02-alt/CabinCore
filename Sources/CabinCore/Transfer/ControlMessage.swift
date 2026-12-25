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
