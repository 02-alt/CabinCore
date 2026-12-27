import Foundation
import zlib

/// One album in a single flat file (`.cabinalbum`, UTI `com.cabin.album`): what "Share › AirDrop"
/// and "Export as Cabin Album…" make on the Mac and the iPhone opens (`AlbumArchive` in the iOS
/// app). An uncompressed zip — FLAC doesn't shrink further, and storing keeps it fast — holding
///
///     manifest.json   { "version": 1, "album": <portable album>, "files": [...], "cover": "cover.jpg" }
///     cover.jpg       optional (cover.png for a PNG cover)
///     <audio files>   in play order, as listed in "files"
///
/// The album is `PortableAlbumCodec`'s JSON (file URLs and artwork stripped, UUID kept). Names are
/// plain and unique; the reader only accepts plain names. The type doesn't conform to
/// `public.zip-archive`, so Files doesn't claim it.
public enum CabinAlbumArchive {
    public static let fileExtension = "cabinalbum"
    public static let typeIdentifier = "com.cabin.album"
    public static let manifestName = "manifest.json"
    public static let currentVersion = 1
    /// Without ZIP64 an archive must stay under 4 GB. AirDrop gets unreliable well before that
    /// (around 3 GB); bigger albums go over Wi-Fi.
    public static let maxSize: Int64 = 0xFFFF_0000

    public enum ArchiveError: Error, Equatable {
        case noAudio
        case tooLarge(bytes: Int64)
        case unreadable
    }

    /// manifest.json, without the album (which is spliced in as raw JSON).
    public struct Manifest: Codable, Equatable {
        public var version: Int
        public var files: [String]
        public var cover: String?
    }

    /// "Artist - Title.cabinalbum", safe as a file name.
    public static func suggestedName<A: PortableAlbum>(for album: A) -> String {
        let base = "\(album.artist) - \(album.title)"
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (base.isEmpty ? "Album" : String(base.prefix(200))) + "." + fileExtension
    }

    /// Bytes the archive will take (files + cover + a little zip overhead).
    public static func estimatedSize<A: PortableAlbum>(of album: A) -> Int64 {
        let audio = PortableAlbumCodec.audioURLs(of: album).reduce(Int64(0)) { $0 + fileSize($1) }
        return audio + Int64(album.artworkData?.count ?? 0) + 64 * 1024
    }

    /// Write `album` with its audio files and cover to `url` (replaced if it exists).
    /// `progress` gets (bytes written, total).
    public static func write<A: PortableAlbum>(_ album: A, to url: URL,
                                               progress: ((Int64, Int64) -> Void)? = nil) throws {
        let audio = PortableAlbumCodec.audioURLs(of: album)
        guard !audio.isEmpty else { throw ArchiveError.noAudio }
        let total = estimatedSize(of: album)
        guard total < maxSize else { throw ArchiveError.tooLarge(bytes: total) }

        let names = memberNames(for: audio)
        let encoded = try PortableAlbumCodec.encode(album)
        var cover: (name: String, data: Data)?
        if let art = encoded.artwork, !art.isEmpty {
            cover = (art.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "cover.png" : "cover.jpg", art)
        }
        let manifest = try manifestJSON(album: encoded.metadata, files: names, cover: cover?.name)

        let fm = FileManager.default
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let writer = try ZipWriter(url: url)
        var done: Int64 = 0
        do {
            try writer.add(name: manifestName, data: manifest)
            if let cover { try writer.add(name: cover.name, data: cover.data) }
            for (src, name) in zip(audio, names) {
                try writer.add(name: name, file: src) { n in done += n; progress?(done, total) }
            }
            try writer.finish()
        } catch {
            try? writer.close()
            try? fm.removeItem(at: url)
            throw error
        }
    }

    /// Plain, unique member names in play order. Two files with the same name (from different
    /// folders) get their position in front, so neither is lost.
    static func memberNames(for files: [URL]) -> [String] {
        var seen = Set<String>()
        return files.enumerated().map { i, url in
            var name = url.lastPathComponent
            if name.hasPrefix(".") || name == manifestName || name.hasPrefix("cover.") { name = String(format: "%02d %@", i + 1, name) }
            if !seen.insert(name.lowercased()).inserted {
                name = String(format: "%02d %@", i + 1, url.lastPathComponent)
                seen.insert(name.lowercased())
            }
            return name
        }
    }

    static func manifestJSON(album: Data, files: [String], cover: String?) throws -> Data {
        var object: [String: Any] = ["version": currentVersion, "files": files]
        object["album"] = try JSONSerialization.jsonObject(with: album)
        if let cover { object["cover"] = cover }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    // MARK: Reading (tests, and a future Mac import)

    /// The members of an archive this writer made (stored entries), name → data range.
    public static func members(of url: URL) throws -> [(name: String, offset: UInt64, size: UInt64)] {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let end = try h.seekToEnd()
        guard end >= 22 else { throw ArchiveError.unreadable }
        try h.seek(toOffset: end - 22)
        let eocd = h.readData(ofLength: 22)
        guard eocd.le32(0) == 0x0605_4b50 else { throw ArchiveError.unreadable }
        let count = Int(eocd.le16(10)), cdOffset = UInt64(eocd.le32(16))
        try h.seek(toOffset: cdOffset)
        var out: [(String, UInt64, UInt64)] = []
        for _ in 0..<count {
            let fixed = h.readData(ofLength: 46)
            guard fixed.count == 46, fixed.le32(0) == 0x0201_4b50 else { throw ArchiveError.unreadable }
            let nameLen = Int(fixed.le16(28)), extra = Int(fixed.le16(30)), comment = Int(fixed.le16(32))
            let size = UInt64(fixed.le32(24)), local = UInt64(fixed.le32(42))
            let name = String(decoding: h.readData(ofLength: nameLen), as: UTF8.self)
            _ = h.readData(ofLength: extra + comment)
            let here = try h.offset()
            try h.seek(toOffset: local)
            let lh = h.readData(ofLength: 30)
            guard lh.le32(0) == 0x0403_4b50 else { throw ArchiveError.unreadable }
            out.append((name, local + 30 + UInt64(lh.le16(26)) + UInt64(lh.le16(28)), size))
            try h.seek(toOffset: here)
        }
        return out
    }

    public static func data(of member: String, in url: URL) throws -> Data {
        guard let m = try members(of: url).first(where: { $0.name == member }) else { throw ArchiveError.unreadable }
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: m.offset)
        return h.readData(ofLength: Int(m.size))
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

/// A minimal streaming zip writer: stored (uncompressed) entries, UTF-8 names, sizes and CRC
/// patched into each local header after its data (no data descriptors), no ZIP64.
final class ZipWriter {
    private let handle: FileHandle
    private var central = Data()
    private var count: UInt16 = 0
    private let time: UInt16, date: UInt16

    init(url: URL, now: Date = Date()) throws {
        handle = try FileHandle(forWritingTo: url)
        let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: now)
        time = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2)
        date = UInt16(max(0, (c.year ?? 1980) - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
    }

    func add(name: String, data: Data) throws {
        try add(name: name) { write in try write(data) }
    }

    func add(name: String, file: URL, wrote: (Int64) -> Void) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        try add(name: name) { write in
            while true {
                let chunk = try input.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { break }
                try write(chunk)
                wrote(Int64(chunk.count))
            }
        }
    }

    private func add(name: String, body: ((Data) throws -> Void) throws -> Void) throws {
        let nameData = Data(name.utf8)
        let offset = try handle.offset()
        guard offset < UInt64(CabinAlbumArchive.maxSize) else { throw CabinAlbumArchive.ArchiveError.tooLarge(bytes: Int64(offset)) }
        var header = Data()
        header.put32(0x0403_4b50); header.put16(20); header.put16(0x0800); header.put16(0)
        header.put16(time); header.put16(date)
        header.put32(0); header.put32(0); header.put32(0)          // crc, sizes: patched below
        header.put16(UInt16(nameData.count)); header.put16(0)
        header.append(nameData)
        try handle.write(contentsOf: header)

        var crc: uLong = crc32(0, nil, 0)
        var size: UInt64 = 0
        try body { chunk in
            crc = chunk.withUnsafeBytes { crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
            size += UInt64(chunk.count)
            try handle.write(contentsOf: chunk)
        }
        guard size < UInt64(CabinAlbumArchive.maxSize) else { throw CabinAlbumArchive.ArchiveError.tooLarge(bytes: Int64(size)) }
        let end = try handle.offset()
        var patch = Data()
        patch.put32(UInt32(crc)); patch.put32(UInt32(size)); patch.put32(UInt32(size))
        try handle.seek(toOffset: offset + 14)
        try handle.write(contentsOf: patch)
        try handle.seek(toOffset: end)

        var entry = Data()
        entry.put32(0x0201_4b50); entry.put16(20); entry.put16(20); entry.put16(0x0800); entry.put16(0)
        entry.put16(time); entry.put16(date)
        entry.put32(UInt32(crc)); entry.put32(UInt32(size)); entry.put32(UInt32(size))
        entry.put16(UInt16(nameData.count)); entry.put16(0); entry.put16(0)   // name, extra, comment
        entry.put16(0); entry.put16(0); entry.put32(0)                       // disk, internal, external attrs
        entry.put32(UInt32(offset))
        entry.append(nameData)
        central.append(entry)
        count += 1
    }

    func finish() throws {
        let cdOffset = try handle.offset()
        try handle.write(contentsOf: central)
        var eocd = Data()
        eocd.put32(0x0605_4b50); eocd.put16(0); eocd.put16(0)
        eocd.put16(count); eocd.put16(count)
        eocd.put32(UInt32(central.count)); eocd.put32(UInt32(cdOffset)); eocd.put16(0)
        try handle.write(contentsOf: eocd)
        try handle.close()
    }

    func close() throws { try handle.close() }
}

private extension Data {
    mutating func put16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func put32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    func le16(_ at: Int) -> UInt16 { UInt16(self[startIndex + at]) | UInt16(self[startIndex + at + 1]) << 8 }
    func le32(_ at: Int) -> UInt32 { UInt32(le16(at)) | UInt32(le16(at + 2)) << 16 }
}
