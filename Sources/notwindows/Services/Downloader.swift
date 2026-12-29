import Foundation

enum Downloader {
    /// Downloads `url` into the downloads folder, reporting progress in 0...1. Cancelling the task stops it.
    static func download(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let (temp, response) = try await FileDownload(progress: progress).run(url)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode)): \(url.lastPathComponent)"])
        }
        try FileManager.default.createDirectory(at: Paths.downloads, withIntermediateDirectories: true)
        let destination = Paths.downloads.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    static func string(_ url: URL) async throws -> String {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Request failed (HTTP \(http.statusCode)): \(url.absoluteString)"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func json<T: Decodable>(_ type: T.Type, from url: URL) async throws -> T {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Request failed (HTTP \(http.statusCode)): \(url.absoluteString)"])
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Extracts a tarball (any compression bsdtar understands). `members` limits extraction to matching paths.
    static func extract(_ archive: URL, into directory: URL, members: [String] = []) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await ProcessRunner.output(
            URL(fileURLWithPath: "/usr/bin/tar"),
            ["-xf", archive.path, "-C", directory.path] + members
        )
    }

    /// Lists paths in a tarball so callers can avoid requesting optional members that are absent.
    static func members(in archive: URL) async throws -> [String] {
        let output = try await ProcessRunner.output(
            URL(fileURLWithPath: "/usr/bin/tar"),
            ["-tf", archive.path]
        )
        return output.split(whereSeparator: \.isNewline).map(String.init)
    }
}

/// One download. The async URLSession calls never report progress, so this uses a session with a delegate.
private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private var lastReported = -1.0
    private var file: Result<URL, Error>?
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?

    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

    /// Returns a temporary file the caller has to move or delete.
    func run(_ url: URL) async throws -> (URL, URLResponse) {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        if fraction - lastReported >= 0.005 || fraction >= 1 {
            lastReported = fraction
            progress(fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone once this returns.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("notwindows-\(UUID().uuidString)")
        file = Result {
            try FileManager.default.moveItem(at: location, to: kept)
            return kept
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let error {
            continuation?.resume(throwing: error)
        } else if let response = task.response, let file {
            continuation?.resume(with: file.map { ($0, response) })
        } else {
            continuation?.resume(throwing: URLError(.badServerResponse))
        }
    }
}

extension Error {
    /// Whether this is the player's own doing rather than something to report.
    var isCancellation: Bool { self is CancellationError || (self as? URLError)?.code == .cancelled }
}
