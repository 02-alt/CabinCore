import CryptoKit
import Foundation

/// Reads byte ranges of a file in chunks (the sending side of a ranged request).
public enum FileRange {
    public static func read(_ url: URL, offset: Int64, length: Int64, chunkSize: Int = 1 << 20,
                            _ body: (Int64, Data) async throws -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var at = offset
        let end = offset + length
        while at < end {
            try Task.checkCancellation()
            let want = Int(min(Int64(chunkSize), end - at))
            guard let data = try handle.read(upToCount: want), !data.isEmpty else { break }
            try await body(at, data)
            at += Int64(data.count)
        }
    }
}

/// A download in progress: bytes go to `<destination>.partial` and only move into place once
/// the size and SHA-256 match. Reopening picks up where the last attempt stopped, so a dropped
/// connection costs at most the chunk in flight. If the sender's file changed (different size
/// or hash in `FileBegin`), start over with `discard()`.
public final class PartialFile {
    public enum PartialError: Error, Equatable {
        case outOfOrder(expected: Int64, got: Int64)
        case tooLong
        case sizeMismatch(expected: Int64, got: Int64)
        case hashMismatch
    }

    public let destination: URL
    public let partialURL: URL
    public let expectedSize: Int64
    public let expectedSHA256: String
    private var handle: FileHandle?
    private var hasher = SHA256()
    /// Bytes on disk; the offset to request next.
    public private(set) var resumeOffset: Int64 = 0

    /// Open (or create) the `.partial`, hashing what's already there so the final check covers
    /// the whole file.
    public init(destination: URL, expectedSize: Int64, expectedSHA256: String) throws {
        self.destination = destination
        self.partialURL = destination.appendingPathExtension("partial")
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: partialURL.path) { fm.createFile(atPath: partialURL.path, contents: nil) }
        let handle = try FileHandle(forUpdating: partialURL)
        var existing: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            existing += Int64(chunk.count)
        }
        if existing > expectedSize {   // stale partial from a different version of the file
            try handle.truncate(atOffset: 0)
            hasher = SHA256()
            existing = 0
        }
        self.handle = handle
        resumeOffset = existing
    }

    public var isComplete: Bool { resumeOffset == expectedSize }

    /// Append a chunk that must start exactly at `resumeOffset`.
    public func append(_ data: Data, at offset: Int64) throws {
        guard offset == resumeOffset else { throw PartialError.outOfOrder(expected: resumeOffset, got: offset) }
        guard offset + Int64(data.count) <= expectedSize else { throw PartialError.tooLong }
        try handle?.write(contentsOf: data)
        hasher.update(data: data)
        resumeOffset += Int64(data.count)
    }

    /// Check size and hash, then move the file into place (replacing any older copy). A bad
    /// hash deletes the partial so the retry starts clean.
    @discardableResult
    public func finish() throws -> URL {
        try handle?.close(); handle = nil
        guard resumeOffset == expectedSize else { throw PartialError.sizeMismatch(expected: expectedSize, got: resumeOffset) }
        guard hasher.finalize().hex == expectedSHA256 else {
            try? FileManager.default.removeItem(at: partialURL)
            throw PartialError.hashMismatch
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: partialURL)
        } else {
            try fm.moveItem(at: partialURL, to: destination)
        }
        return destination
    }

    /// Close and keep the partial for a later resume.
    public func suspend() { try? handle?.close(); handle = nil }

    /// Close and delete the partial.
    public func discard() {
        suspend()
        try? FileManager.default.removeItem(at: partialURL)
    }
}
