import XCTest
@testable import CabinCore

final class ResumePointTests: XCTestCase {
    private let a = UUID(), b = UUID()
    private func e(_ album: UUID, _ i: Int, _ t: String) -> ResumePoint.Entry { .init(albumID: album, trackIndex: i, title: t) }

    // MARK: make

    func testMakeKeepsPlaceAndTime() {
        let p = ResumePoint.make(queue: [e(a, 0, "One"), e(a, 1, "Two")], index: 1, time: 42.37, duration: 200, contextAlbumID: a)
        XCTAssertEqual(p, ResumePoint(queue: [e(a, 0, "One"), e(a, 1, "Two")], index: 1, time: 42.4, contextAlbumID: a))
    }

    func testMakeNearEndAdvancesToNextFromTop() {
        let p = ResumePoint.make(queue: [e(a, 0, "One"), e(a, 1, "Two")], index: 0, time: 197, duration: 200)
        XCTAssertEqual(p?.index, 1)
        XCTAssertEqual(p?.time, 0)
    }

    func testMakeNearEndOfLastSongRestartsIt() {
        let p = ResumePoint.make(queue: [e(a, 0, "One")], index: 0, time: 199, duration: 200)
        XCTAssertEqual(p?.index, 0)
        XCTAssertEqual(p?.time, 0)
    }

    func testMakeDropsUnfindableSongsAndShiftsIndex() {
        let p = ResumePoint.make(queue: [nil, e(a, 0, "One"), nil, e(b, 3, "Four")], index: 3, time: 10, duration: 0)
        XCTAssertEqual(p?.queue, [e(a, 0, "One"), e(b, 3, "Four")])
        XCTAssertEqual(p?.index, 1)
    }

    func testMakeNilWhenCurrentUnfindableOrEmpty() {
        XCTAssertNil(ResumePoint.make(queue: [e(a, 0, "One"), nil], index: 1, time: 5, duration: 100))
        XCTAssertNil(ResumePoint.make(queue: [], index: 0, time: 0, duration: 0))
    }

    func testMakeTrimsLongQueueAroundCurrent() {
        let q = (0..<1000).map { e(a, $0, "T\($0)") }
        let p = ResumePoint.make(queue: q, index: 500, time: 1, duration: 100)!
        XCTAssertEqual(p.queue.count, ResumePoint.keepBefore + 1 + ResumePoint.keepAfter)
        XCTAssertEqual(p.queue[p.index], e(a, 500, "T500"))
    }

    // MARK: restore

    func testRestoreAcrossAlbums() {
        let p = ResumePoint(queue: [e(a, 1, "Two"), e(b, 0, "Bee")], index: 1, time: 30)
        let r = p.restore(tracks: { $0 == self.a ? ["One", "Two"] : $0 == self.b ? ["Bee"] : nil }, title: { $0 })
        XCTAssertEqual(r?.queue, ["Two", "Bee"])
        XCTAssertEqual(r?.index, 1)
        XCTAssertEqual(r?.time, 30)
    }

    func testRestoreFindsMovedSongByTitle() {
        let p = ResumePoint(queue: [e(a, 0, "Two")], index: 0, time: 12)
        let r = p.restore(tracks: { _ in ["Intro", "One", "Two"] }, title: { $0 })
        XCTAssertEqual(r?.queue, ["Two"])
        XCTAssertEqual(r?.time, 12)
    }

    func testRestoreDeletedAlbumSkipsToNextSongFromTop() {
        let p = ResumePoint(queue: [e(a, 0, "One"), e(b, 0, "Bee"), e(a, 1, "Two")], index: 1, time: 80)
        let r = p.restore(tracks: { $0 == self.a ? ["One", "Two"] : nil }, title: { $0 })
        XCTAssertEqual(r?.queue, ["One", "Two"])
        XCTAssertEqual(r?.index, 1)
        XCTAssertEqual(r?.time, 0)
    }

    func testRestoreNilWhenNothingLeft() {
        let p = ResumePoint(queue: [e(a, 0, "One")], index: 0, time: 5)
        XCTAssertNil(p.restore(tracks: { _ in nil as [String]? }, title: { $0 }))
        XCTAssertNil(p.restore(tracks: { _ in ["Other"] }, title: { $0 }))
    }

    // MARK: storage

    func testSaveLoadClearRoundTrip() throws {
        let suite = "ResumePointTests.\(UUID())"
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertNil(ResumePoint.load(from: d))
        let p = ResumePoint(queue: [e(a, 2, "Three")], index: 0, time: 61.5, contextAlbumID: a)
        p.save(to: d)
        XCTAssertEqual(ResumePoint.load(from: d), p)
        ResumePoint.clear(in: d)
        XCTAssertNil(ResumePoint.load(from: d))
    }
}
