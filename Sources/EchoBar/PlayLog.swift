import AppKit
import Foundation

/// A short log of what Amazon answered when EchoBar asked it to play something, in
/// ~/Library/Logs/EchoBar/play.log. It holds no cookies or sign-in details.
enum PlayLog {
    static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/EchoBar", isDirectory: true)
            .appendingPathComponent("play.log")
    }

    static func add(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = Data("\(stamp)  \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(entry)
            try? handle.close()
            // Keep it small.
            if let size = try? fm.attributesOfItem(atPath: file.path)[.size] as? Int, size > 200_000,
               let text = try? String(contentsOf: file, encoding: .utf8) {
                try? String(text.suffix(100_000)).write(to: file, atomically: true, encoding: .utf8)
            }
        } else {
            try? entry.write(to: file)
        }
    }

    static func show() {
        if !FileManager.default.fileExists(atPath: file.path) { add("log started") }
        NSWorkspace.shared.open(file)
    }
}
