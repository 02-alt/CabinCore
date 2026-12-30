import Foundation

/// Where you left off: the queue, the song you were on and the moment in it, kept across launches.
/// Port of the Mac's `PlayerEngine.ResumePoint`, extended with the queue. Stream links expire, so
/// only each song's album, its place in that album and its title are stored; the app rebuilds the
/// tracks from its library on the next launch.
public struct ResumePoint: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var albumID: UUID
        public var trackIndex: Int
        public var title: String
        public init(albumID: UUID, trackIndex: Int, title: String) {
            self.albumID = albumID; self.trackIndex = trackIndex; self.title = title
        }
    }

    public var queue: [Entry]
    /// The current song's place in `queue`.
    public var index: Int
    /// Seconds into the current song.
    public var time: Double
    /// The album the player was opened from (nil for a playlist / mix / radio queue).
    public var contextAlbumID: UUID?

    public init(queue: [Entry], index: Int, time: Double, contextAlbumID: UUID? = nil) {
        self.queue = queue; self.index = index; self.time = time; self.contextAlbumID = contextAlbumID
    }

    public static let defaultsKey = "cabin.resume"
    /// Songs kept before / after the current one, so a long radio queue stays a small save.
    public static let keepBefore = 100, keepAfter = 300

    /// A point for the player's state, or nil when there's nothing to come back to. `queue` entries
    /// are nil for songs that can't be found again (no album / position); they're dropped, and if the
    /// current song is one of them there's no point. Within the last few seconds counts as heard:
    /// next time starts on the following song, from the top.
    public static func make(queue: [Entry?], index: Int, time: Double, duration: Double,
                            contextAlbumID: UUID? = nil) -> ResumePoint? {
        guard queue.indices.contains(index), queue[index] != nil else { return nil }
        var i = index, t = max(0, time)
        if duration > 0, t > duration - 5 {
            t = 0
            if let n = queue.indices.dropFirst(index + 1).first(where: { queue[$0] != nil }) { i = n }
        }
        let lo = max(0, i - keepBefore), hi = min(queue.count - 1, i + keepAfter)
        var kept: [Entry] = [], newIndex = 0
        for j in lo...hi {
            guard let e = queue[j] else { continue }
            if j == i { newIndex = kept.count }
            kept.append(e)
        }
        return ResumePoint(queue: kept, index: newIndex, time: (t * 10).rounded() / 10,
                           contextAlbumID: contextAlbumID)
    }

    /// Rebuilds the queue from the library. `tracks(albumID)` returns an album's songs (nil when the
    /// album is gone). A song is found at its saved place if the title still matches, else by title,
    /// else dropped. If the current song is gone, the next song that's left starts from the top.
    /// Nil when nothing playable is left.
    public func restore<T>(tracks: (UUID) -> [T]?, title: (T) -> String) -> (queue: [T], index: Int, time: Double)? {
        guard queue.indices.contains(index) else { return nil }
        var cache: [UUID: [T]?] = [:]
        func album(_ id: UUID) -> [T]? {
            if let hit = cache[id] { return hit }
            let list = tracks(id); cache[id] = list; return list
        }
        var out: [T] = []
        var newIndex: Int?, startTime = time
        for (j, e) in queue.enumerated() {
            let found: T? = album(e.albumID).flatMap { list in
                if list.indices.contains(e.trackIndex), e.title.isEmpty || title(list[e.trackIndex]) == e.title {
                    return list[e.trackIndex]
                }
                guard !e.title.isEmpty else { return nil }
                return list.first { title($0) == e.title }
            }
            guard let found else { continue }
            if newIndex == nil, j >= index {
                newIndex = out.count
                if j != index { startTime = 0 }   // the saved song is gone: its follower, from the top
            }
            out.append(found)
        }
        guard let newIndex, !out.isEmpty else { return nil }
        return (out, newIndex, startTime)
    }

    // MARK: Storage

    public static func load(from defaults: UserDefaults = .standard) -> ResumePoint? {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(ResumePoint.self, from: $0) }
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    public static func clear(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }
}
