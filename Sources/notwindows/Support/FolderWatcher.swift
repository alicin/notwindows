import CoreServices
import Foundation

/// Reports when files directly inside a folder are added, removed or changed.
final class FolderWatcher {
    let folder: String
    private var stream: FSEventStreamRef?
    private let onChange: @Sendable () -> Void

    /// `ignoring` names subfolders with too much going on to be told about; changes in others are filtered out.
    init?(_ folder: URL, ignoring: [String] = [], latency: TimeInterval = 2, onChange: @escaping @Sendable () -> Void) {
        // FSEvents reports real paths.
        guard let resolved = realpath(folder.path, nil) else { return nil }
        defer { free(resolved) }
        self.folder = String(cString: resolved)
        self.onChange = onChange

        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for index in 0..<count {
                // Dropped events could have been about this folder.
                let mustScan = flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
                var path = String(cString: paths[index])
                if path.count > 1, path.hasSuffix("/") { path.removeLast() }
                if mustScan || path == watcher.folder { return watcher.onChange() }
            }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [self.folder] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               latency, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else { return nil }
        self.stream = stream
        // macOS takes up to eight.
        _ = FSEventStreamSetExclusionPaths(stream, ignoring.prefix(8).map { self.folder + "/" + $0 } as CFArray)
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
