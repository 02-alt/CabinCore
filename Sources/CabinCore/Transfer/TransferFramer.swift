import Foundation
import Network

/// The 20-byte header in front of every frame, big-endian:
/// `type u8 · reserved u8×3 · requestID u32 · offset u64 · length u32`.
public struct TransferFrameHeader: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        /// A JSON `ControlMessage`.
        case control = 1
        /// Raw bytes of a file or cover, at `offset` within it, for request `requestID`.
        case chunk = 2
    }

    public static let size = 20
    /// JSON frames carry the manifest, which can be a few MB for a big library.
    public static let maxControlLength: UInt32 = 32 << 20
    public static let maxChunkLength: UInt32 = 4 << 20

    public var kind: Kind
    public var requestID: UInt32
    public var offset: UInt64
    public var length: UInt32

    public init(kind: Kind, requestID: UInt32 = 0, offset: UInt64 = 0, length: UInt32) {
        self.kind = kind; self.requestID = requestID; self.offset = offset; self.length = length
    }

    public var encoded: Data {
        var d = Data(capacity: Self.size)
        d.append(kind.rawValue)
        d.append(contentsOf: [0, 0, 0])
        withUnsafeBytes(of: requestID.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: offset.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: length.bigEndian) { d.append(contentsOf: $0) }
        return d
    }

    /// Parse a header; `nil` for an unknown kind or an oversized frame (the framer then fails
    /// the connection rather than buffering an attacker-chosen length).
    public init?(_ raw: UnsafeRawBufferPointer) {
        guard raw.count >= Self.size, let kind = Kind(rawValue: raw[0]) else { return nil }
        func read<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
            var v: T = 0
            withUnsafeMutableBytes(of: &v) { $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[at..<at + MemoryLayout<T>.size])) }
            return T(bigEndian: v)
        }
        self.kind = kind
        requestID = read(4, UInt32.self)
        offset = read(8, UInt64.self)
        length = read(16, UInt32.self)
        let max = kind == .control ? Self.maxControlLength : Self.maxChunkLength
        guard length <= max else { return nil }
    }
}

/// Network.framework framer for Cabin's transfer protocol: splits the TLS byte stream into
/// control (JSON) and chunk frames. Stacked above TLS by `TransferTLS.parameters`.
public final class TransferFramer: NWProtocolFramerImplementation {
    public static let label = "CabinTransfer"
    nonisolated(unsafe) public static let definition = NWProtocolFramer.Definition(implementation: TransferFramer.self)
    static let headerKey = "header"

    public required init(framer: NWProtocolFramer.Instance) {}
    public func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .ready }
    public func wakeup(framer: NWProtocolFramer.Instance) {}
    public func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    public func cleanup(framer: NWProtocolFramer.Instance) {}

    public func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                             messageLength: Int, isComplete: Bool) {
        guard var header = message[Self.headerKey] as? TransferFrameHeader else {
            framer.markFailed(error: .posix(.EINVAL)); return
        }
        header.length = UInt32(messageLength)
        framer.writeOutput(data: header.encoded)
        do { try framer.writeOutputNoCopy(length: messageLength) } catch { framer.markFailed(error: .posix(.EIO)) }
    }

    public func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            var header: TransferFrameHeader?
            var malformed = false
            let parsed = framer.parseInput(minimumIncompleteLength: TransferFrameHeader.size,
                                           maximumLength: TransferFrameHeader.size) { buffer, _ in
                guard let buffer, buffer.count >= TransferFrameHeader.size else { return 0 }
                header = TransferFrameHeader(UnsafeRawBufferPointer(buffer))
                malformed = header == nil
                return TransferFrameHeader.size
            }
            if malformed { framer.markFailed(error: .posix(.EBADMSG)); return 0 }
            guard parsed, let header else { return TransferFrameHeader.size }
            let message = NWProtocolFramer.Message(definition: Self.definition)
            message[Self.headerKey] = header
            if header.length == 0 {
                _ = framer.deliverInput(data: Data(), message: message, isComplete: true)
            } else if !framer.deliverInputNoCopy(length: Int(header.length), message: message, isComplete: true) {
                return 0
            }
        }
    }
}
