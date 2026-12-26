import Foundation

/// Whether the Windows Steam client is signed in, from the files it keeps in its prefix.
enum SteamSignIn {
    /// The client's last word on its connection since `start`, from its connection log: true when it's logged on, nil
    /// when the log says nothing newer. Reading the file avoids starting Wine just to ask.
    static func status(since start: Date, prefix: URL) -> Bool? {
        guard let root = SteamLibraryScanner.steamRoot(in: prefix),
              let handle = try? FileHandle(forReadingFrom: root.appendingPathComponent("logs/connection_log.txt")) else { return nil }
        defer { try? handle.close() }
        let limit: UInt64 = 262_144
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > limit ? size - limit : 0)
        return status(since: start, log: String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self))
    }

    /// Lines look like "[2026-12-26 21:54:33] [Logged On, 4, 3] [U:1:1] RecvMsgClientLogOnResponse() …", in local time.
    static func status(since start: Date, log: String) -> Bool? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"),
                  let date = formatter.date(from: String(line[line.index(after: line.startIndex)..<close])) else { continue }
            // The log has whole seconds.
            if date.timeIntervalSince(start) < -1 { return nil }
            let rest = line[line.index(after: close)...]
            if rest.hasPrefix(" [Logged On,") { return true }
            if rest.hasPrefix(" [Logged Off,") || rest.hasPrefix(" [Logging") { return false }
        }
        return nil
    }

    /// Whether the registry still names a signed-in user. Steam clears it when it quits, but not when it's killed.
    static func hasStaleUser(prefix: URL) -> Bool {
        guard let text = try? Data(contentsOf: prefix.appendingPathComponent("user.reg")) else { return false }
        return hasUser(inRegistry: String(decoding: text, as: UTF8.self))
    }

    static func hasUser(inRegistry text: String) -> Bool {
        guard let key = text.range(of: #"[Software\\Valve\\Steam\\ActiveProcess]"#, options: .caseInsensitive) else { return false }
        for line in text[key.upperBound...].split(whereSeparator: \.isNewline).dropFirst() {
            if line.hasPrefix("[") { break }
            if line.lowercased().hasPrefix(#""activeuser"=dword:"#) { return !line.hasSuffix(":00000000") }
        }
        return false
    }

    static let clearedUser = """
    REGEDIT4

    [HKEY_CURRENT_USER\\Software\\Valve\\Steam\\ActiveProcess]
    "ActiveUser"=dword:00000000

    """
}
