import XCTest
@testable import CabinCore

/// The auto-match gate: a search hit is applied only when its title AND artist agree with the
/// album's own tags. Cases are real albums and the ways their search hits differ.
final class AlbumMatchTests: XCTestCase {

    private func ok(_ title: String, _ artist: String, want wt: String, _ wa: String?,
                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(AlbumMatch.accepts(title: title, artist: artist, wantTitle: wt, wantArtist: wa),
                      "\(title) / \(artist) should match \(wt) / \(wa ?? "nil")", file: file, line: line)
    }
    private func no(_ title: String, _ artist: String, want wt: String, _ wa: String?,
                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(AlbumMatch.accepts(title: title, artist: artist, wantTitle: wt, wantArtist: wa),
                       "\(title) / \(artist) should NOT match \(wt) / \(wa ?? "nil")", file: file, line: line)
    }

    // MARK: Same album, different spelling

    func testEditionSuffixesAreIgnored() {
        ok("Abbey Road (Remastered)", "The Beatles", want: "Abbey Road", "Beatles")
        ok("Random Access Memories (10th Anniversary Edition)", "Daft Punk", want: "Random Access Memories", "Daft Punk")
        ok("good kid, m.A.A.d city (Deluxe)", "Kendrick Lamar", want: "good kid, m.A.A.d city", "Kendrick Lamar")
        ok("Rumours [2004 Remaster]", "Fleetwood Mac", want: "Rumours", "Fleetwood Mac")
        ok("Skinty Fia - EP", "Fontaines D.C.", want: "Skinty Fia", "Fontaines D.C.")
    }

    func testCasePunctuationAndAccents() {
        ok("IGOR", "Tyler, The Creator", want: "Igor", "Tyler, the Creator")
        ok("( )", "Sigur Ros", want: "( )", "Sigur Rós")
        // Apple Music folder names swap "/" and ":" for "_".
        ok("Speakerboxxx/The Love Below", "OutKast", want: "Speakerboxxx_The Love Below", "Outkast")
        ok("Don’t Smile at Me", "Billie Eilish", want: "dont smile at me", "Billie Eilish")
        ok("Rock & Roll", "X", want: "Rock and Roll", "X")
    }

    func testGuestAndCollaborationArtists() {
        // Track 1's artist carries a guest; the release lists only the lead.
        ok("18 Months", "Calvin Harris", want: "18 Months", "Calvin Harris feat. Rihanna")
        ok("Watch the Throne", "Jay-Z & Kanye West", want: "Watch the Throne", "Kanye West")
    }

    // MARK: Different album — must be rejected

    func testDifferentAlbumSameArtistIsRejected() {
        no("OK Computer OKNOTOK 1997 2017", "Radiohead", want: "OK Computer", "Radiohead")
        no("Blond", "Frank Ocean", want: "Blonde", "Frank Ocean")
        no("Fearless (Taylor's Version)", "Taylor Swift", want: "Fearless", "Taylor Swift")
    }

    func testSameTitleDifferentArtistIsRejected() {
        no("AM", "Wilco", want: "AM", "Arctic Monkeys")
        no("Ciara", "Ciara", want: "Ciara", "Ciarán")
        // A compilation seed must not land on one of its artists' albums.
        no("Discovery", "Daft Punk", want: "Discovery", "Various Artists")
    }

    func testNoArtistMeansNoAutoMatch() {
        no("Xtal", "Aphex Twin", want: "Xtal", nil)
        no("Xtal", "Aphex Twin", want: "Xtal", "Unknown Artist")
        no("", "Aphex Twin", want: "", "Aphex Twin")
    }

    // MARK: Track-position credits

    func testPositionFallbackOnlyWhenTrackCountsMatch() {
        XCTAssertTrue(AlbumMatch.positionFallbackAllowed(albumTrackCount: 11, releaseTrackCount: 11))
        XCTAssertFalse(AlbumMatch.positionFallbackAllowed(albumTrackCount: 11, releaseTrackCount: 15))
        XCTAssertFalse(AlbumMatch.positionFallbackAllowed(albumTrackCount: nil, releaseTrackCount: 11))
    }

    func testFieldedMusicBrainzQuery() {
        XCTAssertEqual(AlbumMatch.musicBrainzQuery(title: "Abbey Road", artist: "The Beatles"),
                       #"release:"Abbey Road" AND artist:"The Beatles""#)
        XCTAssertEqual(AlbumMatch.musicBrainzQuery(title: #"Say "Hi""#, artist: nil),
                       #"release:"Say \"Hi\"""#)
    }
}
