# Mac → iPhone transfer (CabinCore/Transfer)

The shared core of the Wi-Fi transfer: model, wire and trust. No UI and no app wiring yet.
The Mac side (listener, Settings › iPhone) and the iPhone side (browse, download engine) build on this.

## Model (S1)

- `LibraryManifest`: the sender's device, every offered `AlbumEntry` and every `PlaylistEntry`.
- `AlbumEntry`: id (kept on arrival), source (`imported`/`bandcamp`), `dedupeKey`, portable metadata (the app's
  own album JSON without `url`/`localTracks`/`artworkData`), cover size + SHA-256, and `FileEntry`s (name, size,
  SHA-256, format). Bandcamp albums the Mac hasn't downloaded are listed with no files, so playlists still remap.
- `PortableAlbum` / `PortablePlaylist`: what each app's own `Album`/`Playlist` conforms to (app-side extension).
  `PortableAlbumCodec` is the same strip/re-point logic CloudSync always used; CloudSync now calls it.
- `AlbumMatcher`: Bandcamp key → UUID → hash of a previous transfer → title+artist. It gives the four states (Get,
  ✓, Streaming only → Download, Newer on Mac) and the sender→receiver id map for playlists.
  `file:` keys are absolute paths, so they never match across devices; imported albums match by UUID.
- Formats (`TransferOptions`): send originals; WAV/AIFF → ALAC; "Save space" = lossless → AAC 256. Lossy files and
  unprobed `.m4a` are always sent as they are. The converted size and hash come in `FileBegin`, not the manifest.

## Wire (S2)

- TCP + TLS with a pre-shared key, with `TransferFramer` on top. The 20-byte header is
  `type · requestID · offset · length`. Control frames carry `ControlMessage` JSON (32 MB cap) and chunk frames
  carry file bytes at an offset (4 MB cap).
  The sender refuses an oversized frame (`frameTooLarge`) instead of letting the peer's framer drop the
  connection; a manifest over the cap comes back as an `internalError` failure saying so. Playlist entries
  drop `artworkData` from their track/album refs (covers come from the album entries).
- **TLS 1.2, not 1.3.** Network.framework fails TLS 1.3 handshakes with external PSKs (`-9858`, macOS 27).
  The connection pins `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`, which is forward secret. The server still
  accepts a plain `TLS_PSK_*` suite when a client offers only that, so both ends check the negotiated suite and
  drop anything else (`insecureCipherSuite`).
- Resume: `FileRequest(offset:length:)` and `PartialFile` (`.partial`, `resumeOffset`, SHA-256 checked over the
  whole file, then an atomic move).
- Bonjour: `_cabin-sync._tcp` is the library listener. `_cabin-pair._tcp` is the pairing listener, up only while a
  code is on screen. The TXT record carries only the device id and name.

## Trust (S3)

| Who | PSK identity | Key |
|---|---|---|
| Same Apple Account | `acct.v1` | HKDF(iCloud Keychain secret, server id) |
| Paired by code | `dev.v1:<phone id>` | 256-bit device key from pairing |
| Pairing session | `pair.v1` | HKDF(6-digit code, server id) on the pairing listener only |

- `AccountTrust`: one 256-bit secret, synced in iCloud Keychain under access group `JLR4F273N8.com.cabin.transfer`.
  Whoever finds it missing creates it with add-if-absent.
- `PairingCode` + `PairingHandshake`: the code only opens the pairing session. Inside it, each side sends a
  `pairKey` (an ephemeral X25519 public key), and the device key is HKDF(ECDH, salt: code key). Brute-forcing a
  recorded session's code offline therefore doesn't reveal the device key. The Mac should drop the code after a
  few failed handshakes (M3).
- `PairingStore`: this device's random id plus the paired devices and their keys, in the Keychain (this device
  only, readable after first unlock for background transfers).
- `TransferTrust.serverKeys()` gives the listener's keys. Pairing or removing a device means restarting the
  listener, because TLS options are fixed per listener. `clientKeys(server:)` returns the keys to try, best first;
  an empty list means ask for the code.

## Entitlements needed (not applied yet)

**Mac** (`Cabin.entitlements`, `Cabin-MAS.entitlements`, `Cabin-MAS-test.entitlements`)
- `keychain-access-groups` = [`JLR4F273N8.com.cabin.player`, `JLR4F273N8.com.cabin.transfer`].
  Put the app's own group first so the default group doesn't change.
- MAS only: `com.apple.security.network.server` (`network.client` is already there).
- Info.plist (package.sh): `NSLocalNetworkUsageDescription`, and `NSBonjourServices` =
  [`_cabin-sync._tcp`, `_cabin-pair._tcp`].
- Regenerate `Cabin_DeveloperID.provisionprofile` and `Cabin_MacAppStore.provisionprofile` so they carry the
  keychain group. The App ID needs Keychain Sharing, and the Developer ID profile expires 2027-02-01 anyway.
- `KeychainSecretStore(dataProtection: true)` needs that provisioned build. The unsigned debug build keeps using
  the login keychain, so code pairing works there and same-account trust doesn't.

**iPhone** (`Yoin-iOS.entitlements`)
- `keychain-access-groups`: add `$(AppIdentifierPrefix)com.cabin.transfer` after the existing
  `$(AppIdentifierPrefix)com.yoin.player.ios`.
- Info.plist: `NSLocalNetworkUsageDescription`, and `NSBonjourServices` = [`_cabin-sync._tcp`, `_cabin-pair._tcp`].
  Later (I6) also `BGTaskSchedulerPermittedIdentifiers` for `BGContinuedProcessingTask`.
- Both apps are on team JLR4F273N8, so `$(AppIdentifierPrefix)` resolves to `JLR4F273N8.`.
