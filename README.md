# CabinCore

The shared core of Cabin's Mac and iPhone apps: service clients, parsers, the credit model, the
equalizer presets, and the Mac → iPhone transfer (`Sources/CabinCore/Transfer`, see `TRANSFER.md`).
It uses only Foundation, CryptoKit, Network and Security (no AppKit, UIKit or SwiftUI), so it builds
for both platforms.

Both apps include it as a git submodule at `Packages/CabinCore` and depend on it as a local path
package (`Package.swift` on the Mac, `YoinIOS.xcodeproj` on iOS).

```sh
swift test          # macOS
xcrun --sdk iphoneos swiftc -typecheck -target arm64-apple-ios26.0 Sources/CabinCore/*.swift Sources/CabinCore/Transfer/*.swift -module-name CabinCore
```

## Album matching

Imported albums (Apple Music folders, loose files) are matched to a catalogue release so they get
a clean name, a cover and credits. The rules live here so both apps behave the same:

1. **Exact ids first** (`AlbumIdentifiers`, read from the files' tags by the app):
   MusicBrainz album id → Apple catalogue id (`plID`, iTunes Lookup, then MusicBrainz through its
   Apple Music URL link) → barcode/UPC (MusicBrainz `barcode:`, iTunes Lookup `upc=`) → ISRC
   (`xid ` / `TSRC`, MusicBrainz `/isrc`) → MusicBrainz release → Cover Art Archive.
2. **Confidence search** only when the files carry no id (`ReleaseMatcher.searchScored`): a
   fielded MusicBrainz query plus an iTunes search, each hit scored by `MatchScore`
   (artist .35 · title .25 · track count .20 · total duration ±3% .15 · year .05). At ≥ .85 it
   is applied automatically; below that it is never applied and the app marks the album
   "Needs match" (a hit ≥ .60 is offered first in Fix Match). A clearly different artist vetoes.
3. **Applying** is the app's job: an automatic match only fills blanks (year, label, genre,
   credits + release id, a cover when there is none) and records undo history. `AlbumMatch`
   keeps the stricter artist + title gate the Yukon fix introduced.

## API map

| Service | Used for | Key | Where | Status |
|---|---|---|---|---|
| iTunes Lookup / Search | Exact album by Apple id or UPC, track lengths, hi-res covers; search hits | none | `CatalogClient` | **Core** |
| MusicBrainz WS/2 | Release ids, barcode/ISRC/URL lookups, credits, labels, genres, artist origin, Wikipedia links | none (User-Agent, ≤1 req/s via `MusicBrainzThrottle`) | `CatalogClient`, `ArtistBioService`, apps' `MetadataService` | **Core** |
| Cover Art Archive | Cover by release MBID | none | `CatalogClient.coverArtURL` | **Core** |
| Wikipedia + Wikidata | Artist and album bios (through MusicBrainz url-rels) | none | `ArtistBioService` | Core |
| LRCLIB | Time-synced lyrics | none | `LyricsService` | Core |
| Discogs | Deeper credits (vinyl, electronic) in Fix Match and per-track credits | user token | apps' `MetadataService` | Optional, off without a token |
| Genius | Per-song credits | user token | `GeniusService` | Optional, off without a token. Bios dropped (Wikipedia covers them) |
| Last.fm | Similar artists / tags for radio, last-resort bio | user key | apps (`LastFMClient`) | Optional, off without a key |

Every `musicbrainz.org` request in both apps and this package goes through
`MusicBrainzThrottle.shared`.
