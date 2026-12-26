import XCTest
@testable import CabinCore

/// Confidence scoring for the text-search fallback, on real albums (track counts and running
/// times as Apple Music / MusicBrainz list them).
final class MatchScoreTests: XCTestCase {

    private func fp(_ title: String, _ artist: String?, _ tracks: Int?, _ seconds: TimeInterval?, _ year: Int?) -> AlbumFingerprint {
        AlbumFingerprint(title: title, artist: artist, trackCount: tracks, duration: seconds, year: year)
    }

    // OK Computer: 12 tracks, 53:21. OKNOTOK: 23 tracks, 1:42:56, 2017.
    let okComputer = AlbumFingerprint(title: "OK Computer", artist: "Radiohead", trackCount: 12, duration: 3201, year: 1997)

    func testSameReleaseApplies() {
        let r = MatchScore.score(okComputer, fp("OK Computer", "Radiohead", 12, 3204, 1997))
        XCTAssertEqual(r.verdict, .apply)
        XCTAssertEqual(r.score, 1, accuracy: 0.001)
    }

    func testOKNOTOKIsNotOKComputer() {
        let r = MatchScore.score(okComputer, fp("OK Computer OKNOTOK 1997 2017", "Radiohead", 23, 6176, 2017))
        XCTAssertEqual(r.verdict, .reject, "score \(r.score)")
        XCTAssertLessThan(r.score, MatchScore.suggest)
    }

    func testAMByWilcoIsVetoed() {
        // Arctic Monkeys' AM (2013, 12 tracks, 41:43) vs Wilco's A.M. (1995, 13 tracks).
        let mine = fp("AM", "Arctic Monkeys", 12, 2503, 2013)
        let r = MatchScore.score(mine, fp("AM", "Wilco", 12, 2503, 2013))
        XCTAssertEqual(r.verdict, .reject, "a different artist vetoes even a perfect shape")
        XCTAssertEqual(MatchScore.score(mine, fp("AM", "Arctic Monkeys", 12, 2501, 2013)).verdict, .apply)
    }

    func testRemasterWithSameTracklistApplies() {
        // Abbey Road (1969) vs the 2009 remaster: same 17 tracks, same length, another year.
        let r = MatchScore.score(fp("Abbey Road", "The Beatles", 17, 2843, 1969),
                                 fp("Abbey Road (Remastered)", "Beatles", 17, 2845, 2009))
        XCTAssertEqual(r.verdict, .apply, "score \(r.score)")
    }

    func testDeluxeEditionIsOnlySuggestedForTheStandardAlbum() {
        // Random Access Memories: 13 tracks, 74:24. 10th Anniversary Edition: 22 tracks, 2023.
        let standard = fp("Random Access Memories", "Daft Punk", 13, 4464, 2013)
        let deluxe = fp("Random Access Memories (10th Anniversary Edition)", "Daft Punk", 22, 6677, 2023)
        let r = MatchScore.score(standard, deluxe)
        XCTAssertEqual(r.verdict, .suggest, "same name, different tracklist: never auto-applied (score \(r.score))")
        // And the other way round: a deluxe import doesn't take the standard release.
        let gkmc = fp("good kid, m.A.A.d city (Deluxe)", "Kendrick Lamar", 17, 4932, 2012)
        XCTAssertNotEqual(MatchScore.score(gkmc, fp("good kid, m.A.A.d city", "Kendrick Lamar", 12, 4092, 2012)).verdict, .apply)
        XCTAssertEqual(MatchScore.score(gkmc, fp("good kid, m.A.A.d city (Deluxe Version)", "Kendrick Lamar", 17, 4930, 2012)).verdict, .apply)
    }

    func testCompilations() {
        let pulp = fp("Pulp Fiction (Music from the Motion Picture)", "Various Artists", 16, 2490, 1994)
        XCTAssertEqual(MatchScore.score(pulp, fp("Pulp Fiction (Music From the Motion Picture)", "Various Artists", 16, 2492, 1994)).verdict, .apply)
        // A compilation must not land on one of its artists' albums, or another compilation.
        XCTAssertEqual(MatchScore.score(fp("Discovery", "Various Artists", 14, 3660, 2001),
                                        fp("Discovery", "Daft Punk", 14, 3660, 2001)).verdict, .reject)
        XCTAssertNotEqual(MatchScore.score(pulp, fp("Pulp Fiction (Collector's Edition)", "Various Artists", 25, 3700, 2002)).verdict, .apply)
    }

    func testSpellingVariantIsSuggestedNotApplied() {
        // Frank Ocean's Blonde is listed as "Blond" on some stores: same record, but the title
        // disagrees, so it waits for the user.
        let r = MatchScore.score(fp("Blonde", "Frank Ocean", 17, 3608, 2016), fp("Blond", "Frank Ocean", 17, 3608, 2016))
        XCTAssertEqual(r.verdict, .suggest, "score \(r.score)")
    }

    func testUnknownFieldsAreNeutral() {
        // A search hit with a track count but no lengths or year still applies on an exact
        // artist + title + count.
        let r = MatchScore.score(fp("Dummy", "Portishead", 11, 2930, nil), fp("Dummy", "Portishead", 11, nil, 1994))
        XCTAssertEqual(r.verdict, .apply, "score \(r.score)")
        // Title + artist alone is not enough.
        XCTAssertEqual(MatchScore.score(fp("Dummy", "Portishead", nil, nil, nil), fp("Dummy", "Portishead", nil, nil, nil)).verdict, .suggest)
    }

    func testNoArtistIsNeverApplied() {
        let r = MatchScore.score(fp("Xtal", nil, 13, 4400, 1992), fp("Selected Ambient Works 85-92", "Aphex Twin", 13, 4400, 1992))
        XCTAssertNotEqual(r.verdict, .apply)
        XCTAssertNotEqual(MatchScore.score(fp("Xtal", "Unknown Artist", 1, 290, nil), fp("Xtal", "Aphex Twin", 1, 290, nil)).verdict, .apply)
    }

    func testTolerances() {
        XCTAssertEqual(MatchScore.durationPart(3000, 3090), 1)       // 2.9%
        XCTAssertEqual(MatchScore.durationPart(3000, 3150), 0.5)     // 4.8%
        XCTAssertEqual(MatchScore.durationPart(3000, 3300), 0)
        XCTAssertEqual(MatchScore.trackPart(12, 13), 0.5)
        XCTAssertEqual(MatchScore.trackPart(12, 15), 0)
        XCTAssertEqual(MatchScore.yearPart(1997, 1998), 0.5)
        XCTAssertEqual(AlbumFingerprint.year(from: "2021-07-30T07:00:00Z"), 2021)
        XCTAssertNil(AlbumFingerprint.year(from: ""))
    }
}
