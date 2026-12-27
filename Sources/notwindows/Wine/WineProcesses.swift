import AppKit

/// A Wine process, as macOS reports it. Command lines carry Windows paths for programs Wine started itself.
struct WineProcess: Hashable {
    let pid: Int32
    /// The Mac program running it: Wine's loader, or rosettax87's.
    let program: String
    let arguments: [String]
    let prefix: String

    var isServer: Bool { program.hasSuffix("/wineserver") }

    /// Whether the process runs a program inside `target`, a folder or a single file on the Mac.
    func runs(from target: URL) -> Bool {
        let target = Self.comparable(target)
        // The program is among the first arguments, after the likes of `start /wait /unix`.
        return arguments.prefix(5).contains { argument in
            guard let url = unixURL(argument) else { return false }
            let path = Self.comparable(url)
            return path == target || path.hasPrefix(target + "/")
        }
    }

    private func unixURL(_ argument: String) -> URL? {
        if argument.hasPrefix("/"), argument.count > 1 { return URL(fileURLWithPath: argument) }
        return SteamLibraryScanner.unixPath(fromWindows: argument, prefix: URL(fileURLWithPath: prefix, isDirectory: true))
    }

    private static func comparable(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }
}

enum WineProcesses {
    /// The processes notwindows' engines are running in `prefix`, leaving out the Wine server. A program counts only
    /// when it was started with one of our engines and this WINEPREFIX, so nothing else on the Mac can match.
    static func running(in prefix: URL) async -> [WineProcess] {
        let key = GameLibrary.key(prefix)
        let roots = programRoots()
        return processIDs().compactMap { read($0, roots: roots) }.filter {
            !$0.isServer && GameLibrary.key(URL(fileURLWithPath: $0.prefix, isDirectory: true)) == key
        }
    }

    /// Those of `prefix`'s processes running from `target`, or all of them without one.
    static func running(in prefix: URL, from target: URL?) async -> [WineProcess] {
        let all = await running(in: prefix)
        guard let target else { return all }
        return all.filter { $0.runs(from: target) }
    }

    /// Whether the program in front of all others on the Mac runs in `prefix`.
    @MainActor static func isInFront(_ prefix: URL) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, let process = read(app.processIdentifier, roots: programRoots()) else { return false }
        return GameLibrary.key(URL(fileURLWithPath: process.prefix, isDirectory: true)) == GameLibrary.key(prefix)
    }

    /// Where our engines and rosettax87 really are. The Engines folder, or one engine in it, can be a link to another
    /// drive, and macOS reports programs by their real path.
    static func programRoots() -> [String] {
        let engines = (try? FileManager.default.contentsOfDirectory(atPath: Paths.engines.path)) ?? []
        return ([Paths.engines, Paths.tools] + engines.map { Paths.engines.appendingPathComponent($0) })
            .map { $0.resolvingSymlinksInPath().path + "/" }
    }

    static func isOurs(_ program: String, roots: [String]) -> Bool {
        let path = URL(fileURLWithPath: program).resolvingSymlinksInPath().path
        return roots.contains { path.hasPrefix($0) }
    }

    private static func processIDs() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        // Leave room for processes that start in between.
        var ids = [Int32](repeating: 0, count: Int(count) + 256)
        let filled = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<Int32>.size))
        return ids.prefix(Int(max(filled, 0))).filter { $0 > 0 }
    }

    /// Nil for processes that our engines don't run, that aren't ours to read or that have no WINEPREFIX.
    private static func read(_ pid: Int32, roots: [String]) -> WineProcess? {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        // Leaves out nearly all of the Mac's processes before reading their arguments, which takes much longer.
        let program = String(cString: path)
        guard isTemporaryLoader(program) || isOurs(program, roots: roots) else { return nil }
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        guard let process = parse(Array(buffer[..<size]), pid: pid, program: program), isOurs(process.program, roots: roots) else { return nil }
        return process
    }

    /// CrossOver 23 and 24 give each Windows program a name of its own by running it from a link to their loader, in a
    /// temporary folder. The loader's own path is in the environment.
    private static func isTemporaryLoader(_ program: String) -> Bool { program.contains("/winetemp-") }

    /// KERN_PROCARGS2 holds the argument count, the program's path, padding, the arguments and then the environment,
    /// each ending in a zero byte.
    static func parse(_ bytes: [UInt8], pid: Int32, program: String) -> WineProcess? {
        guard bytes.count > 4 else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = bytes[4...].firstIndex(of: 0) ?? bytes.count
        while index < bytes.count, bytes[index] == 0 { index += 1 }
        guard index < bytes.count, count >= 0 else { return nil }
        let strings = bytes[index...].split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        func variable(_ name: String) -> String? {
            strings.dropFirst(count).first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
        }
        guard let prefix = variable("WINEPREFIX") else { return nil }
        return WineProcess(pid: pid, program: isTemporaryLoader(program) ? variable("WINELOADER") ?? program : program,
                           arguments: Array(strings.prefix(count)), prefix: prefix)
    }
}
