import Foundation

/// Diagnostics log at ~/Library/Logs/KeyboardGuru.log: timings, decisions and failures.
/// Past 2 MB it moves to KeyboardGuru.old.log and starts over.
enum Log {
    private static let queue = DispatchQueue(label: "KeyboardGuru.log", qos: .utility)
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/KeyboardGuru.log")
    private static let maxSize: UInt64 = 2 * 1024 * 1024
    /// Used on `queue` only.
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let date = Date()
        queue.async {
            append(Data("\(formatter.string(from: date)) \(message)\n".utf8))
        }
    }

    private static func append(_ data: Data) {
        guard let handle = try? FileHandle(forWritingTo: url) else {
            try? data.write(to: url)
            return
        }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        try? handle.write(contentsOf: data)
        if size + UInt64(data.count) > maxSize {
            let old = url.deletingPathExtension().appendingPathExtension("old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
    }
}
