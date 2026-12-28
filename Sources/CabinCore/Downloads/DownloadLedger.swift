import Foundation

/// One album to download in a batch (Download All, a trip). Carries what's needed to resolve
/// its link and install it later — possibly after the app was suspended or relaunched.
public struct BatchDownloadJob: Codable, Equatable, Sendable, Identifiable {
    /// The album's id in the library.
    public var id: UUID
    /// The album's Bandcamp download page. Its file link is resolved just before the download
    /// starts (links expire), never stored.
    public var pageURL: String
    public var artist: String
    public var title: String
    /// The user OK'd cellular for this batch. Otherwise it waits for Wi-Fi.
    public var allowsCellular: Bool
    /// Cabin picked it for a trip (vs. the user's own Download All).
    public var isTrip: Bool
    /// Bandcamp's listed size, when known (a hint for the system's scheduler).
    public var expectedBytes: Int64?
    /// Times it was started and failed on a transient error (network drop).
    public var attempts: Int

    public init(id: UUID, pageURL: String, artist: String, title: String,
                allowsCellular: Bool, isTrip: Bool, expectedBytes: Int64? = nil, attempts: Int = 0) {
        self.id = id; self.pageURL = pageURL; self.artist = artist; self.title = title
        self.allowsCellular = allowsCellular; self.isTrip = isTrip
        self.expectedBytes = expectedBytes; self.attempts = attempts
    }
}

/// A finished transfer whose file is waiting in the staging folder to be unzipped and added to
/// the library. Survives relaunches: installing runs whenever the app is next awake.
public struct StagedDownload: Codable, Equatable, Sendable {
    public var job: BatchDownloadJob
    /// File name inside the staging folder.
    public var fileName: String
    public var statusCode: Int
    public var mimeType: String?

    public init(job: BatchDownloadJob, fileName: String, statusCode: Int, mimeType: String?) {
        self.job = job; self.fileName = fileName; self.statusCode = statusCode; self.mimeType = mimeType
    }
}

/// An album installed in the library by a batch, waiting for the app's model to pick it up
/// (the files are on disk; the album list doesn't know yet). Paths are relative to the
/// library folder so they survive the app container moving.
public struct InstalledDownload: Codable, Equatable, Sendable {
    public var albumID: UUID
    public var isTrip: Bool
    public var relativePaths: [String]

    public init(albumID: UUID, isTrip: Bool, relativePaths: [String]) {
        self.albumID = albumID; self.isTrip = isTrip; self.relativePaths = relativePaths
    }
}

/// The batch-download bookkeeping: which URLSession task belongs to which album, what's still
/// queued, what's finished but not yet installed. Pure value type — the app persists it after
/// every change (`DownloadLedgerStore`) so a background relaunch knows what it was doing.
public struct DownloadLedger: Codable, Equatable, Sendable {
    /// Waiting to start, in order. Links are resolved per small batch, just before it starts.
    public private(set) var queued: [BatchDownloadJob] = []
    /// Started: URLSession task identifier → job. (Keyed by string so the JSON is an object.)
    private var runningByTask: [String: BatchDownloadJob] = [:]
    /// Transferred, file staged, not installed yet.
    public private(set) var staged: [StagedDownload] = []
    /// Installed on disk, not yet picked up by the album list.
    public private(set) var installed: [InstalledDownload] = []

    /// A job gets this many tries on transient errors before it fails for good.
    public static let maxAttempts = 3

    public init() {}

    public var running: [Int: BatchDownloadJob] {
        Dictionary(uniqueKeysWithValues: runningByTask.compactMap { k, v in Int(k).map { ($0, v) } })
    }
    public var runningTaskIDs: Set<Int> { Set(runningByTask.keys.compactMap(Int.init)) }

    /// Every album the ledger still owes the library (queued, running, staged or installed).
    public var pendingAlbumIDs: Set<UUID> {
        Set(queued.map(\.id)).union(runningByTask.values.map(\.id))
            .union(staged.map(\.job.id)).union(installed.map(\.albumID))
    }
    /// Albums still on the network side (queued or transferring).
    public var transferringAlbumIDs: Set<UUID> {
        Set(queued.map(\.id)).union(runningByTask.values.map(\.id))
    }
    public var isIdle: Bool { queued.isEmpty && runningByTask.isEmpty && staged.isEmpty && installed.isEmpty }

    /// Queue jobs, skipping albums already anywhere in the ledger. Returns the ones added.
    @discardableResult
    public mutating func enqueue(_ jobs: [BatchDownloadJob]) -> [BatchDownloadJob] {
        var known = pendingAlbumIDs
        var added: [BatchDownloadJob] = []
        for j in jobs where known.insert(j.id).inserted {
            queued.append(j); added.append(j)
        }
        return added
    }

    /// Take the next `size` queued jobs to resolve and start. They leave the queue; call
    /// `start` for each one that got a task, or `requeue` / drop the ones that didn't.
    public mutating func nextBatch(size: Int) -> [BatchDownloadJob] {
        let n = min(max(size, 0), queued.count)
        let batch = Array(queued.prefix(n))
        queued.removeFirst(n)
        return batch
    }

    /// Record that `job` is now URLSession task `taskID`.
    public mutating func start(_ job: BatchDownloadJob, taskID: Int) {
        runningByTask[String(taskID)] = job
    }

    public func job(forTask taskID: Int) -> BatchDownloadJob? { runningByTask[String(taskID)] }

    /// The task finished transferring and its file was moved to staging. `recovered` is the job
    /// the task itself carried (its description): used when the ledger lost the task — e.g. a
    /// relaunch requeued it before the session delivered its events — so the file isn't lost.
    @discardableResult
    public mutating func stage(taskID: Int, fileName: String, statusCode: Int, mimeType: String?,
                               recovered: BatchDownloadJob? = nil) -> StagedDownload? {
        let job: BatchDownloadJob
        if let known = runningByTask.removeValue(forKey: String(taskID)) {
            job = known
        } else if let recovered, !staged.contains(where: { $0.job.id == recovered.id }) {
            queued.removeAll { $0.id == recovered.id }
            job = recovered
        } else {
            return nil
        }
        let s = StagedDownload(job: job, fileName: fileName, statusCode: statusCode, mimeType: mimeType)
        staged.append(s)
        return s
    }

    /// The task ended without a staged file. If `transient` and the job has tries left, it goes
    /// back to the front of the queue (its link gets resolved again) and nil is returned;
    /// otherwise the failed job is returned. Unknown task → nil.
    public mutating func finish(taskID: Int, transient: Bool) -> BatchDownloadJob? {
        guard var job = runningByTask.removeValue(forKey: String(taskID)) else { return nil }
        job.attempts += 1
        if transient && job.attempts < Self.maxAttempts {
            queued.insert(job, at: 0)
            return nil
        }
        return job
    }

    /// Put a job (that never got a task, e.g. its link couldn't be resolved yet) back in front.
    public mutating func requeue(_ job: BatchDownloadJob) {
        guard !pendingAlbumIDs.contains(job.id) else { return }
        queued.insert(job, at: 0)
    }

    /// Done with a staged file: it was installed (pass the result) or rejected (nil).
    public mutating func unstage(albumID: UUID, installed result: InstalledDownload?) {
        staged.removeAll { $0.job.id == albumID }
        if let result { installed.removeAll { $0.albumID == albumID }; installed.append(result) }
    }

    /// The album list picked these up.
    public mutating func consumeInstalled(_ albumIDs: Set<UUID>) {
        installed.removeAll { albumIDs.contains($0.albumID) }
    }

    /// Drop albums from the ledger (clean-up, the user cancelled, the album left the library).
    /// Returns the task identifiers to cancel and the staged file names to delete.
    public mutating func cancel(_ albumIDs: Set<UUID>) -> (taskIDs: [Int], stagedFiles: [String]) {
        queued.removeAll { albumIDs.contains($0.id) }
        let tasks = runningByTask.filter { albumIDs.contains($0.value.id) }.keys
        for k in tasks { runningByTask.removeValue(forKey: k) }
        let files = staged.filter { albumIDs.contains($0.job.id) }.map(\.fileName)
        staged.removeAll { albumIDs.contains($0.job.id) }
        installed.removeAll { albumIDs.contains($0.albumID) }
        return (tasks.compactMap(Int.init).sorted(), files)
    }

    /// After a relaunch: running jobs whose task the session no longer has (the app was force-
    /// quit, which cancels background tasks) go back to the front of the queue. Returns them.
    @discardableResult
    public mutating func reconcile(liveTaskIDs: Set<Int>) -> [BatchDownloadJob] {
        let lost = runningByTask.filter { Int($0.key).map { !liveTaskIDs.contains($0) } ?? true }
        for k in lost.keys { runningByTask.removeValue(forKey: k) }
        let jobs = lost.values.sorted { $0.title < $1.title }
        queued.insert(contentsOf: jobs, at: 0)
        return jobs
    }
}

/// How much of an ordered batch fits on the device. Downloads land as a zip and are unzipped
/// next to it, so the largest album needs room twice while it installs; `reserve` is kept free
/// on top (the system needs space too).
public enum DownloadBudget {
    public static let defaultReserve: Int64 = 1_000_000_000

    /// Bytes the whole batch needs: every album, plus the biggest one again, plus `reserve`.
    public static func bytesNeeded(_ sizes: [Int64], reserve: Int64 = defaultReserve) -> Int64 {
        guard !sizes.isEmpty else { return 0 }
        return sizes.reduce(0, +) + (sizes.max() ?? 0) + reserve
    }

    /// How many albums from the front of `sizes` fit in `free` bytes.
    public static func fittingCount(_ sizes: [Int64], free: Int64, reserve: Int64 = defaultReserve) -> Int {
        var n = 0
        while n < sizes.count, bytesNeeded(Array(sizes.prefix(n + 1)), reserve: reserve) <= free { n += 1 }
        return n
    }
}

/// Saves the ledger as one JSON file (Application Support, excluded from backup). Every write
/// is atomic, so a relaunch never reads half a ledger.
public struct DownloadLedgerStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() -> DownloadLedger {
        guard let data = try? Data(contentsOf: fileURL),
              let ledger = try? JSONDecoder().decode(DownloadLedger.self, from: data) else { return DownloadLedger() }
        return ledger
    }

    public func save(_ ledger: DownloadLedger) {
        let fm = FileManager.default
        if ledger.isIdle { try? fm.removeItem(at: fileURL); return }
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        do { try data.write(to: fileURL, options: .atomic) }
        catch { NSLog("Cabin: couldn't save the download ledger: \(error.localizedDescription)") }
    }
}
