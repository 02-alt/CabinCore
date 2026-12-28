import Foundation

/// The albums Cabin picked and downloaded for a trip, and when the trip ends. Kept per device
/// (never synced): each device has its own downloads, so each has its own trip.
///
/// The one rule it enforces: clean-up only ever removes albums *Cabin* picked. An album the user
/// downloads themselves is theirs — it leaves the set (`claim`) and stays on disk after the trip.
public struct TripSet: Codable, Equatable, Sendable {
    /// Albums Cabin picked for this trip (downloaded or still on the way).
    public private(set) var albumIDs: Set<UUID>
    /// When the trip is over and its albums may be cleared. Nil = no end date set.
    public private(set) var ends: Date?

    public init(albumIDs: Set<UUID> = [], ends: Date? = nil) {
        self.albumIDs = albumIDs
        self.ends = ends
    }

    public var isEmpty: Bool { albumIDs.isEmpty }
    public func contains(_ id: UUID) -> Bool { albumIDs.contains(id) }

    /// True once the end date has passed (and there's something to clear).
    public func isOver(at now: Date = Date()) -> Bool {
        guard let ends, !albumIDs.isEmpty else { return false }
        return now >= ends
    }

    /// Add Cabin's picks to the trip. Albums already on the device were the user's before the
    /// trip, so they are never added — clean-up must not delete them. `ends` replaces the end
    /// date when given (a new or extended trip); nil keeps the current one.
    public mutating func add<S: Sequence>(_ picks: S, alreadyDownloaded: Set<UUID>, ends: Date? = nil)
    where S.Element == UUID {
        for id in picks where !alreadyDownloaded.contains(id) { albumIDs.insert(id) }
        if let ends { self.ends = ends }
        if albumIDs.isEmpty { self.ends = nil }
    }

    /// The user downloaded this album themselves: it's theirs now, not the trip's.
    public mutating func claim(_ id: UUID) {
        albumIDs.remove(id)
        if albumIDs.isEmpty { ends = nil }
    }

    /// Drop one album from the trip without touching its files (e.g. it left the library).
    public mutating func remove(_ id: UUID) { claim(id) }

    /// What a clean-up deletes: the trip's albums that are actually on disk. Everything else
    /// downloaded — the user's own downloads — stays.
    public func cleanupTargets(downloaded: Set<UUID>) -> Set<UUID> {
        albumIDs.intersection(downloaded)
    }

    /// Forget the trip (after a clean-up, or when the user keeps everything).
    public mutating func end() {
        albumIDs = []
        ends = nil
    }

    /// Push the end date out (e.g. "Keep another week").
    public mutating func extend(to date: Date) {
        guard !albumIDs.isEmpty else { return }
        ends = date
    }
}

/// Where a device keeps its `TripSet`: one JSON value in UserDefaults under a new key (no
/// existing setting changes). Pass a suite in tests.
public struct TripStore: Sendable {
    public static let key = "cabin.trip"
    private let defaultsName: String?

    /// `suiteName` nil = `UserDefaults.standard`.
    public init(suiteName: String? = nil) { defaultsName = suiteName }

    private var defaults: UserDefaults {
        defaultsName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    public func load() -> TripSet {
        guard let data = defaults.data(forKey: Self.key),
              let trip = try? JSONDecoder().decode(TripSet.self, from: data) else { return TripSet() }
        return trip
    }

    public func save(_ trip: TripSet) {
        if trip.isEmpty { defaults.removeObject(forKey: Self.key); return }
        if let data = try? JSONEncoder().encode(trip) { defaults.set(data, forKey: Self.key) }
    }
}
