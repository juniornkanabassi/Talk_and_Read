// Data root and the files inside it; TALKREAD_HOME overrides the root for tests. Owned by WP2.
import Foundation

public enum Paths {
    public static let dataRoot: URL = {
        if let home = ProcessInfo.processInfo.environment["TALKREAD_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        // Never renamed with the app (0.5.0 "Talk & Read"): this folder holds the models and settings and is never shown.
        // An alpha (build.sh TALKREAD_ALPHA=1) keeps its own, app and bundled CLI alike, so it never touches these.
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(isAlpha ? "Talk and Read Alpha" : "Talk and Read", isDirectory: true)
    }()
    /// Running from inside an alpha build (the app itself or its bundled CLI), whatever the bundle is renamed to: the
    /// enclosing app's bundle id ends in ".alpha" (build.sh TALKREAD_ALPHA=1).
    public static var isAlpha: Bool {
        var url = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
        while url.path != "/" && url.pathExtension != "app" { url.deleteLastPathComponent() }
        return isAlpha(bundleID: url.pathExtension == "app" ? Bundle(url: url)?.bundleIdentifier : Bundle.main.bundleIdentifier)
    }
    static func isAlpha(bundleID: String?) -> Bool { bundleID?.hasSuffix(".alpha") == true }

    public static var controlSocket: URL { dataRoot.appendingPathComponent("control.sock") }
    public static var settings: URL { dataRoot.appendingPathComponent("settings.json") }
    public static var library: URL { dataRoot.appendingPathComponent("library.json") }
    public static var documents: URL { dataRoot.appendingPathComponent("Documents", isDirectory: true) }
    public static var history: URL { dataRoot.appendingPathComponent("dictation-history.json") }
    public static var reads: URL { dataRoot.appendingPathComponent("reads.json") }
    public static var pronunciations: URL { dataRoot.appendingPathComponent("pronunciations.json") }
    public static var vocabulary: URL { dataRoot.appendingPathComponent("vocabulary.json") }
    public static var log: URL { dataRoot.appendingPathComponent("talkread.log") }
}

/// Appends one timestamped line to `talkread.log`; at 5 MB the file is rotated to `talkread.1.log` (one generation).
public enum Log {
    static let maxBytes = 5_000_000
    private static let lock = NSLock()

    public static func write(_ message: String) { write(message, to: Paths.log) }

    static func write(_ message: String, to url: URL) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size >= maxBytes {
            let old = url.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? handle.write(contentsOf: Data("\(stamp) \(message)\n".utf8))
    }
}
