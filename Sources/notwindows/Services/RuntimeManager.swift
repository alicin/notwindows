import Foundation
import Observation

/// Installs the graphics/media runtime that Sikarugir ships inside its wrapper template, once, for all games.
@MainActor
@Observable
final class RuntimeManager {
    private(set) var current: Runtime?
    private(set) var latestName: String?
    private(set) var progress: Double?
    private(set) var status: String?
    /// Why the last attempt to install the runtime failed.
    private(set) var failure: String?
    private(set) var isRosettaInstalled = RuntimeManager.hasRosetta
    private(set) var isInstallingRosetta = false
    @ObservationIgnored private var installation: Task<Void, Error>?

    private static let repository = "Sikarugir-App/Template"
    private static let winetricksURL = URL(string: "https://raw.githubusercontent.com/Sikarugir-App/winetricks/HEAD/src/winetricks")!

    init() { reload() }

    var isUpdateAvailable: Bool {
        guard let latestName, let current else { return false }
        return latestName.localizedStandardCompare(current.name) == .orderedDescending
    }

    nonisolated private static var hasRosetta: Bool {
        FileManager.default.fileExists(atPath: "/Library/Apple/usr/share/rosetta/rosetta")
    }

    /// Notices Rosetta being installed some other way, in Terminal for example.
    func refreshRosetta() {
        if isRosettaInstalled != Self.hasRosetta { isRosettaInstalled = Self.hasRosetta }
    }

    /// Has macOS install Rosetta. The player agrees to Apple's licence by pressing the button that calls this.
    func installRosetta() async throws {
        guard !isInstallingRosetta else { return }
        isInstallingRosetta = true
        defer {
            isInstallingRosetta = false
            refreshRosetta()
        }
        _ = try await ProcessRunner.output(URL(fileURLWithPath: "/usr/sbin/softwareupdate"), ["--install-rosetta", "--agree-to-license"])
        guard Self.hasRosetta else {
            throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "macOS didn't install Rosetta. Try again, or run this in Terminal:\n\nsoftwareupdate --install-rosetta --agree-to-license"])
        }
    }

    func reload() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Paths.runtime.path)) ?? []
        current = names
            .filter { $0.hasPrefix("Template-") }
            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            .lazy
            .map { Runtime(name: $0, directory: Paths.runtime.appendingPathComponent($0, isDirectory: true)) }
            .first(where: \.isValid)
    }

    func checkForUpdate() async {
        let text = try? await Downloader.string(URL(string: "https://raw.githubusercontent.com/\(Self.repository)/HEAD/NewestVersion.txt")!)
        let name = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, name.hasPrefix("Template-") { latestName = name }
    }

    func installLatest() async throws {
        if latestName == nil { await checkForUpdate() }
        guard let name = latestName else {
            throw URLError(.cannotFindHost, userInfo: [NSLocalizedDescriptionKey: "Couldn't find the latest Sikarugir runtime."])
        }
        try await install(name: name)
    }

    func install(name: String) async throws {
        guard installation == nil else { return }
        failure = nil
        let task = Task { try await performInstall(name: name) }
        installation = task
        defer { installation = nil }
        do {
            try await task.value
        } catch {
            if !error.isCancellation { failure = error.localizedDescription }
            throw error
        }
    }

    func cancelInstall() { installation?.cancel() }

    private func performInstall(name: String) async throws {
        progress = 0
        status = "Downloading \(name)…"
        defer { progress = nil; status = nil }

        let url = URL(string: "https://github.com/\(Self.repository)/releases/download/v1.0/\(name).tar.xz")!
        let archive = try await Downloader.download(url) { value in
            Task { @MainActor in if self.progress != nil, self.progress != 0.9 { self.progress = value * 0.85 } }
        }
        defer { try? FileManager.default.removeItem(at: archive) }

        try Task.checkCancellation()
        status = "Unpacking…"
        progress = 0.9
        let staging = Paths.runtime.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let archiveMembers = try await Downloader.members(in: archive)
        func containsArchivePath(_ path: String) -> Bool {
            let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return archiveMembers.contains { member in
                let normalizedMember = member.hasSuffix("/") ? String(member.dropLast()) : member
                return normalizedMember == normalizedPath
                    || normalizedMember.hasSuffix("/\(normalizedPath)")
                    || normalizedMember.contains("/\(normalizedPath)/")
            }
        }

        let hasFrameworkRenderer = containsArchivePath("Contents/Frameworks/renderer")
        let hasSharedRenderer = containsArchivePath("Contents/SharedSupport/renderer")
        guard containsArchivePath("Contents/Frameworks"), hasFrameworkRenderer || hasSharedRenderer else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "The runtime archive must contain Contents/Frameworks and a renderer directory at Contents/Frameworks/renderer or Contents/SharedSupport/renderer."
            ])
        }

        var members = ["*/Contents/Frameworks"]
        if containsArchivePath("Contents/Resources/vulkan") {
            members.append("*/Contents/Resources/vulkan")
        }
        if !hasFrameworkRenderer, hasSharedRenderer {
            members.append("*/Contents/SharedSupport/renderer")
        }
        if containsArchivePath("Contents/Configure.app/Contents/Resources/cabextract") {
            members.append("*/Contents/Configure.app/Contents/Resources/cabextract")
        }
        try await Downloader.extract(archive, into: staging, members: members)
        try Task.checkCancellation()

        guard let app = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "The runtime archive has an unexpected layout."])
        }
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        // The Template archive stores renderer components in SharedSupport,
        // while notwindows expects them under Frameworks.
        let sharedRenderer = contents.appendingPathComponent(
            "SharedSupport/renderer",
            isDirectory: true
        )
        let frameworkRenderer = contents.appendingPathComponent(
            "Frameworks/renderer",
            isDirectory: true
        )

        if !frameworkRenderer.exists, sharedRenderer.exists {
            try FileManager.default.createDirectory(
                at: frameworkRenderer.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(
                at: sharedRenderer,
                to: frameworkRenderer
            )
        }
        let rendererNames = (try? FileManager.default.contentsOfDirectory(atPath: frameworkRenderer.path)) ?? []
        guard frameworkRenderer.isDirectoryURL, !rendererNames.isEmpty else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "The runtime archive contains no renderer components at Contents/Frameworks/renderer."
            ])
        }
        let tools = contents.appendingPathComponent("Tools", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let cabextract = contents.appendingPathComponent("Configure.app/Contents/Resources/cabextract")
        if cabextract.exists { try FileManager.default.moveItem(at: cabextract, to: tools.appendingPathComponent("cabextract")) }
        try? FileManager.default.removeItem(at: contents.appendingPathComponent("Configure.app"))

        // Prepare and validate the complete replacement before touching an installed runtime.
        let candidate = staging.appendingPathComponent("Runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: contents,
            to: candidate.appendingPathComponent("Contents", isDirectory: true)
        )
        guard Runtime(name: name, directory: candidate).isValid else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "The extracted runtime is missing required framework or renderer files."
            ])
        }

        let previous = current
        let destination = Paths.runtime.appendingPathComponent(name, isDirectory: true)
        let backup = Paths.runtime.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
        let hadDestination = destination.exists
        if hadDestination {
            try FileManager.default.moveItem(at: destination, to: backup)
        }
        do {
            try FileManager.default.moveItem(at: candidate, to: destination)
            guard Runtime(name: name, directory: destination).isValid else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSLocalizedDescriptionKey: "The installed runtime failed validation after being moved into place."
                ])
            }
        } catch let installError {
            if destination.exists { try? FileManager.default.removeItem(at: destination) }
            if hadDestination {
                do {
                    try FileManager.default.moveItem(at: backup, to: destination)
                } catch let restoreError {
                    throw CocoaError(.fileWriteUnknown, userInfo: [
                        NSLocalizedDescriptionKey: "Runtime installation failed (\(installError.localizedDescription)) and the previous runtime could not be restored (\(restoreError.localizedDescription)). Its backup remains at \(backup.path)."
                    ])
                }
            }
            throw installError
        }
        if hadDestination { try? FileManager.default.removeItem(at: backup) }

        reload()
        if let previous, let current, previous.name != current.name {
            try? FileManager.default.removeItem(at: previous.directory)
        }
        removeInvalidRuntimeDirectories()
    }

    private func removeInvalidRuntimeDirectories() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Paths.runtime.path)) ?? []
        for name in names where name.hasPrefix("Template-") {
            let directory = Paths.runtime.appendingPathComponent(name, isDirectory: true)
            guard directory.isDirectoryURL, !Runtime(name: name, directory: directory).isValid else { continue }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Fetches Sikarugir's winetricks fork on first use.
    func winetricksScript() async throws -> URL {
        let url = Paths.tools.appendingPathComponent("winetricks")
        if url.exists,
           let cached = try? String(contentsOf: url, encoding: .utf8),
           cached.contains("w_metadata ") {
            return url
        }
        try await downloadWinetricks()
        return url
    }

    /// Replaces the script only once a new one has arrived whole, so a failed update leaves the old one working.
    private func downloadWinetricks() async throws {
        try Self.installWinetricks(try await Downloader.string(Self.winetricksURL))
    }

    nonisolated static func installWinetricks(_ script: String) throws {
        guard script.contains("w_metadata ") else {
            throw URLError(.badServerResponse, userInfo: [
                NSLocalizedDescriptionKey: "The Winetricks server did not return a valid script."
            ])
        }
        let url = Paths.tools.appendingPathComponent("winetricks")
        try FileManager.default.createDirectory(at: Paths.tools, withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func refreshWinetricks() async throws {
        try await downloadWinetricks()
    }
}
