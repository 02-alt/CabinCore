import XCTest
@testable import CabinCore

final class TripSetTests: XCTestCase {
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    func testPicksAlreadyOnDiskAreNeverPartOfTheTrip() {
        var trip = TripSet()
        trip.add([a, b, c], alreadyDownloaded: [b], ends: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(trip.albumIDs, [a, c])
        XCTAssertEqual(trip.ends, Date(timeIntervalSince1970: 100))
    }

    func testCleanupOnlyTouchesTripAlbumsThatAreDownloaded() {
        var trip = TripSet()
        trip.add([a, b, c], alreadyDownloaded: [])
        // a and b made it to disk, c failed; d is the user's own download.
        XCTAssertEqual(trip.cleanupTargets(downloaded: [a, b, d]), [a, b])
    }

    func testAnAlbumTheUserDownloadsLeavesTheTrip() {
        var trip = TripSet()
        trip.add([a, b], alreadyDownloaded: [], ends: Date(timeIntervalSince1970: 100))
        trip.claim(a)
        XCTAssertFalse(trip.contains(a))
        XCTAssertEqual(trip.cleanupTargets(downloaded: [a, b]), [b])
        trip.claim(b)
        XCTAssertTrue(trip.isEmpty)
        XCTAssertNil(trip.ends, "an empty trip has no end date")
    }

    func testAddingToATripKeepsItsEndDateUnlessANewOneIsGiven() {
        var trip = TripSet()
        trip.add([a], alreadyDownloaded: [], ends: Date(timeIntervalSince1970: 100))
        trip.add([b], alreadyDownloaded: [])
        XCTAssertEqual(trip.ends, Date(timeIntervalSince1970: 100))
        trip.add([c], alreadyDownloaded: [], ends: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(trip.ends, Date(timeIntervalSince1970: 200))
        XCTAssertEqual(trip.albumIDs, [a, b, c])
    }

    func testIsOverOnlyAfterTheEndDateAndWithAlbums() {
        var trip = TripSet()
        let end = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(trip.isOver(at: end))
        trip.add([a], alreadyDownloaded: [], ends: end)
        XCTAssertFalse(trip.isOver(at: end.addingTimeInterval(-1)))
        XCTAssertTrue(trip.isOver(at: end))
        trip.extend(to: end.addingTimeInterval(60))
        XCTAssertFalse(trip.isOver(at: end))
        trip.end()
        XCTAssertTrue(trip.isEmpty)
        XCTAssertFalse(trip.isOver(at: end.addingTimeInterval(3_600)))
    }

    func testStoreRoundTripsAndClearsWhenEmpty() throws {
        let suite = "cabin.tests.trip.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = TripStore(suiteName: suite)
        XCTAssertEqual(store.load(), TripSet())
        var trip = TripSet()
        trip.add([a, b], alreadyDownloaded: [], ends: Date(timeIntervalSince1970: 42))
        store.save(trip)
        XCTAssertEqual(store.load(), trip)
        trip.end()
        store.save(trip)
        XCTAssertNil(UserDefaults(suiteName: suite)?.data(forKey: TripStore.key))
    }
}

final class DownloadLedgerTests: XCTestCase {
    func job(_ title: String, trip: Bool = true) -> BatchDownloadJob {
        BatchDownloadJob(id: UUID(), pageURL: "https://bandcamp.com/download?id=\(title)",
                         artist: "Artist", title: title, allowsCellular: false, isTrip: trip)
    }

    func testEnqueueSkipsAlbumsAlreadyInTheLedger() {
        var ledger = DownloadLedger()
        let one = job("one"), two = job("two")
        XCTAssertEqual(ledger.enqueue([one, two]).count, 2)
        XCTAssertEqual(ledger.enqueue([one]).count, 0)
        let batch = ledger.nextBatch(size: 1)
        ledger.start(batch[0], taskID: 7)
        XCTAssertEqual(ledger.enqueue([one]).count, 0, "running albums aren't queued twice")
        XCTAssertEqual(ledger.queued.map(\.title), ["two"])
    }

    func testBatchesComeOutInOrderAndSmall() {
        var ledger = DownloadLedger()
        ledger.enqueue(["a", "b", "c", "d", "e"].map { job($0) })
        XCTAssertEqual(ledger.nextBatch(size: 2).map(\.title), ["a", "b"])
        XCTAssertEqual(ledger.nextBatch(size: 2).map(\.title), ["c", "d"])
        XCTAssertEqual(ledger.nextBatch(size: 2).map(\.title), ["e"])
        XCTAssertTrue(ledger.nextBatch(size: 2).isEmpty)
    }

    func testTaskMapsBackToItsAlbumThroughStagingAndInstall() {
        var ledger = DownloadLedger()
        let j = job("album")
        ledger.enqueue([j])
        ledger.start(ledger.nextBatch(size: 3)[0], taskID: 12)
        XCTAssertEqual(ledger.job(forTask: 12)?.id, j.id)
        XCTAssertEqual(ledger.runningTaskIDs, [12])

        let staged = ledger.stage(taskID: 12, fileName: "f.download", statusCode: 200, mimeType: "application/zip")
        XCTAssertEqual(staged?.job.id, j.id)
        XCTAssertNil(ledger.job(forTask: 12))
        XCTAssertNil(ledger.stage(taskID: 12, fileName: "again", statusCode: 200, mimeType: nil), "a task stages once")
        XCTAssertEqual(ledger.pendingAlbumIDs, [j.id])

        ledger.unstage(albumID: j.id, installed: InstalledDownload(albumID: j.id, isTrip: true, relativePaths: ["A - album/01.flac"]))
        XCTAssertTrue(ledger.staged.isEmpty)
        XCTAssertEqual(ledger.installed.map(\.albumID), [j.id])
        ledger.consumeInstalled([j.id])
        XCTAssertTrue(ledger.isIdle)
    }

    func testTransientFailuresRetryThenGiveUp() {
        var ledger = DownloadLedger()
        let j = job("flaky")
        ledger.enqueue([j])
        for attempt in 1..<DownloadLedger.maxAttempts {
            ledger.start(ledger.nextBatch(size: 1)[0], taskID: attempt)
            XCTAssertNil(ledger.finish(taskID: attempt, transient: true), "retry \(attempt)")
            XCTAssertEqual(ledger.queued.first?.attempts, attempt)
        }
        ledger.start(ledger.nextBatch(size: 1)[0], taskID: 99)
        XCTAssertEqual(ledger.finish(taskID: 99, transient: true)?.id, j.id)
        XCTAssertTrue(ledger.isIdle)
    }

    func testPermanentFailureIsReturnedAtOnce() {
        var ledger = DownloadLedger()
        ledger.enqueue([job("gone")])
        ledger.start(ledger.nextBatch(size: 1)[0], taskID: 1)
        XCTAssertEqual(ledger.finish(taskID: 1, transient: false)?.title, "gone")
        XCTAssertNil(ledger.finish(taskID: 1, transient: false), "unknown task")
    }

    func testRelaunchRequeuesJobsWhoseTasksAreGone() {
        var ledger = DownloadLedger()
        ledger.enqueue(["kept", "lost", "later"].map { job($0) })
        let batch = ledger.nextBatch(size: 2)
        ledger.start(batch[0], taskID: 1)
        ledger.start(batch[1], taskID: 2)
        let lost = ledger.reconcile(liveTaskIDs: [1])
        XCTAssertEqual(lost.map(\.title), ["lost"])
        XCTAssertEqual(ledger.queued.map(\.title), ["lost", "later"])
        XCTAssertEqual(ledger.job(forTask: 1)?.title, "kept")
    }

    func testATaskTheLedgerLostStillStagesFromItsOwnJob() {
        var ledger = DownloadLedger()
        let j = job("relaunched")
        ledger.enqueue([j])
        ledger.start(ledger.nextBatch(size: 1)[0], taskID: 3)
        ledger.reconcile(liveTaskIDs: [])            // relaunch before the events arrived
        XCTAssertEqual(ledger.queued.map(\.id), [j.id])
        let s = ledger.stage(taskID: 3, fileName: "r.download", statusCode: 200, mimeType: nil, recovered: j)
        XCTAssertEqual(s?.job.id, j.id)
        XCTAssertTrue(ledger.queued.isEmpty, "not downloaded twice")
        XCTAssertNil(ledger.stage(taskID: 3, fileName: "dup", statusCode: 200, mimeType: nil, recovered: j))
        XCTAssertNil(ledger.stage(taskID: 4, fileName: "x", statusCode: 200, mimeType: nil), "unknown, nothing to recover")
    }

    func testBudgetKeepsRoomForTheBiggestUnzipAndAReserve() {
        let gb: Int64 = 1_000_000_000
        XCTAssertEqual(DownloadBudget.bytesNeeded([]), 0)
        XCTAssertEqual(DownloadBudget.bytesNeeded([gb, 2 * gb], reserve: 0), 5 * gb)
        XCTAssertEqual(DownloadBudget.fittingCount([gb, gb, gb], free: 3 * gb, reserve: gb), 1)
        XCTAssertEqual(DownloadBudget.fittingCount([gb, gb, gb], free: 5 * gb, reserve: gb), 3)
        XCTAssertEqual(DownloadBudget.fittingCount([4 * gb, gb], free: 5 * gb, reserve: gb), 0)
    }

    func testCancelDropsAlbumsEverywhere() {
        var ledger = DownloadLedger()
        let q = job("queued"), r = job("running"), s = job("staged"), keep = job("keep", trip: false)
        ledger.enqueue([r, s, q, keep])
        let batch = ledger.nextBatch(size: 2)
        ledger.start(batch[0], taskID: 5)
        ledger.start(batch[1], taskID: 6)
        ledger.stage(taskID: 6, fileName: "s.download", statusCode: 200, mimeType: nil)
        let out = ledger.cancel([q.id, r.id, s.id])
        XCTAssertEqual(out.taskIDs, [5])
        XCTAssertEqual(out.stagedFiles, ["s.download"])
        XCTAssertEqual(ledger.pendingAlbumIDs, [keep.id])
    }

    func testStorePersistsTaskMappingAcrossLaunches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DownloadLedgerStore(fileURL: dir.appendingPathComponent("ledger.json"))
        XCTAssertTrue(store.load().isIdle)

        var ledger = DownloadLedger()
        let j = job("persisted")
        ledger.enqueue([j, job("next")])
        ledger.start(ledger.nextBatch(size: 1)[0], taskID: 314)
        store.save(ledger)

        let reloaded = store.load()          // a new launch
        XCTAssertEqual(reloaded, ledger)
        XCTAssertEqual(reloaded.job(forTask: 314)?.id, j.id)
        XCTAssertEqual(reloaded.queued.map(\.title), ["next"])

        store.save(DownloadLedger())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "an idle ledger leaves no file")
    }
}
