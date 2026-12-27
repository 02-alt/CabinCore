import Foundation

/// The folder both apps keep their caches in: `Application Support/Vinyl` (the original app name,
/// kept so existing installs find their files).
enum AppSupport {
    static func file(_ name: String) -> URL {
        let dir = base.appendingPathComponent("Vinyl", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    private static var base: URL {
        if let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return url
        }
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
        #else
        return FileManager.default.temporaryDirectory
        #endif
    }
}
