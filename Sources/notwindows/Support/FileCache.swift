import Foundation

/// Tells whether a file changed since it was last read.
struct FileStamp: Codable, Equatable {
    var modified: Date
    var size: Int64

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        size = Int64(info.st_size)
    }
}

/// Values read from files, read again only once the file changes. Views ask for these on every redraw.
final class FileCache<Value>: @unchecked Sendable {
    private var entries: [String: (stamp: FileStamp?, value: Value)] = [:]
    private let lock = NSLock()

    /// `read` runs for a file that is new, changed or gone. `key` tells apart several values from one file.
    func value(of url: URL, key: String = "", read: (URL) -> Value) -> Value {
        let id = url.path + "\0" + key
        let stamp = FileStamp(url)
        lock.lock()
        let cached = entries[id]
        lock.unlock()
        if let cached, cached.stamp == stamp { return cached.value }
        let value = read(url)
        lock.lock()
        entries[id] = (stamp, value)
        lock.unlock()
        return value
    }
}
