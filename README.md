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
