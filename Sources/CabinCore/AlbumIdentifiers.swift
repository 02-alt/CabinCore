import Foundation

/// The exact catalogue ids an imported album's files carry, read from their tags by the app
/// (AVFoundation) and resolved here without any text search.
///
/// Where they come from:
/// - `appleAlbumID`: the iTunes `plID` atom (Apple Music / iTunes Store files). It's the
///   album's catalogue `collectionId`, so iTunes Lookup returns that exact album.
/// - `storefront`: the iTunes `sfID` atom (143441 = US, 143442 = FR…). Some albums only
///   resolve in the storefront they were bought from.
/// - `isrcs`: the iTunes `xid ` atom ("Universal:isrc:USUM72105922"), ID3 `TSRC`, or a
///   freeform `ISRC` tag.
/// - `upc`: a freeform `BARCODE` / `UPC` tag (MusicBrainz Picard and most taggers write it).
/// - `musicbrainzAlbumID`: a `MusicBrainz Album Id` tag (the release MBID).
public struct AlbumIdentifiers: Codable, Equatable, Sendable {
    public var appleAlbumID: String?
    public var storefront: String?
    public var upc: String?
    public var isrcs: [String]
    public var musicbrainzAlbumID: String?

    public init(appleAlbumID: String? = nil, storefront: String? = nil, upc: String? = nil,
                isrcs: [String] = [], musicbrainzAlbumID: String? = nil) {
        self.appleAlbumID = appleAlbumID.flatMap(Self.normalizedAppleID)
        self.storefront = storefront.flatMap(Self.countryCode(storefront:))
        self.upc = upc.flatMap(Self.normalizedUPC)
        self.isrcs = Self.dedupe(isrcs.compactMap(Self.normalizedISRC))
        self.musicbrainzAlbumID = musicbrainzAlbumID.flatMap(Self.normalizedMBID)
    }

    public var isEmpty: Bool {
        appleAlbumID == nil && upc == nil && isrcs.isEmpty && musicbrainzAlbumID == nil
    }

    /// Fill what's missing from another track's ids (ISRCs are pooled, first few kept).
    public mutating func merge(_ o: AlbumIdentifiers) {
        appleAlbumID = appleAlbumID ?? o.appleAlbumID
        storefront = storefront ?? o.storefront
        upc = upc ?? o.upc
        musicbrainzAlbumID = musicbrainzAlbumID ?? o.musicbrainzAlbumID
        isrcs = Array(Self.dedupe(isrcs + o.isrcs).prefix(4))
    }

    // MARK: Normalising

    /// A positive integer id (the atom may come back as a number or a string).
    public static func normalizedAppleID(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let n = Int64(t), n > 0 else { return nil }
        return String(n)
    }

    /// Digits only. UPC-A is 12 digits, EAN-13 is 13 (a UPC with a leading 0), GTIN-14 is 14.
    /// Returned as 12 digits when it's a zero-padded UPC, so either spelling finds the release.
    public static func normalizedUPC(_ s: String) -> String? {
        let d = s.filter(\.isNumber)
        guard (12...14).contains(d.count), d.contains(where: { $0 != "0" }) else { return nil }
        var out = Substring(d)
        while out.count > 12, out.first == "0" { out = out.dropFirst() }
        return String(out)
    }

    /// ISRC: CC-XXX-YY-NNNNN, 12 characters, dashes and spaces dropped, upper-cased.
    public static func normalizedISRC(_ s: String) -> String? {
        let t = s.uppercased().filter { $0.isLetter || $0.isNumber }
        guard t.count == 12, t.prefix(2).allSatisfy(\.isLetter), t.suffix(7).allSatisfy(\.isNumber) else { return nil }
        return t
    }

    /// A release MBID is a UUID.
    public static func normalizedMBID(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        return UUID(uuidString: t) != nil ? t : nil
    }

    /// The ISRC inside an iTunes `xid ` atom: "<provider>:isrc:<ISRC>".
    public static func isrc(fromXID xid: String) -> String? {
        let parts = xid.components(separatedBy: ":")
        guard let i = parts.firstIndex(where: { $0.lowercased() == "isrc" }), i + 1 < parts.count else { return nil }
        return normalizedISRC(parts[i + 1])
    }

    /// Two-letter storefront country for an iTunes `sfID` (or the code itself if already one).
    /// Only the common storefronts; an unknown one returns nil and Lookup uses its default (US).
    public static func countryCode(storefront: String) -> String? {
        let t = storefront.trimmingCharacters(in: .whitespaces)
        if t.count == 2, t.allSatisfy(\.isLetter) { return t.lowercased() }
        let id = t.split(separator: "-").first.map(String.init) ?? t
        return storefronts[id]
    }

    private static let storefronts: [String: String] = [
        "143441": "us", "143442": "fr", "143443": "de", "143444": "gb", "143445": "at",
        "143446": "be", "143447": "fi", "143448": "gr", "143449": "ie", "143450": "it",
        "143451": "lu", "143452": "nl", "143453": "pt", "143454": "es", "143455": "ca",
        "143456": "se", "143457": "no", "143458": "dk", "143459": "ch", "143460": "au",
        "143461": "nz", "143462": "jp", "143465": "cn", "143466": "kr", "143468": "mx",
        "143469": "ru", "143470": "tw", "143471": "ar", "143472": "za", "143473": "pl",
        "143480": "tr", "143503": "br"
    ]

    private static func dedupe(_ xs: [String]) -> [String] {
        var seen = Set<String>()
        return xs.filter { seen.insert($0).inserted }
    }
}
