import SwiftUI

struct LogSheet: View {
    @Environment(GameLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    let game: Game
    @State private var text = ""
    @State private var onlyErrors = false
    @State private var follows = true
    @State private var findRequest = 0

    var body: some View {
        let shown = onlyErrors ? LogLines.errors(in: text) : text
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("Last run log", systemImage: "doc.text").font(.headline)
                if library.state(of: game.id).isRunning { StatusPill(text: "Live", symbol: "dot.radiowaves.left.and.right", tint: .green) }
                Spacer()
                Toggle("Errors only", isOn: $onlyErrors)
                Toggle("Follow", isOn: $follows).help("Keep the newest lines in view")
                Button("Find", systemImage: "magnifyingglass") { findRequest += 1 }
                    .keyboardShortcut("f")
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shown, forType: .string)
                }
                .disabled(shown.isEmpty)
                .help(onlyErrors ? "Copy the error lines" : "Copy the log")
                Button("Show in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([game.lastLogURL.exists ? game.lastLogURL : game.logsDirectory])
                }
            }
            .padding(14)
            Divider()
            if shown.isEmpty {
                ContentUnavailableView(text.isEmpty ? "No Log Yet" : "No Errors", systemImage: text.isEmpty ? "doc.text" : "checkmark.circle",
                                       description: Text(text.isEmpty ? "Launch the game, then come back here." : "Wine didn't report any in this run."))
                    .frame(maxHeight: .infinity)
            } else {
                LogTextView(text: shown, follows: follows, findRequest: findRequest)
            }
            Divider()
            HStack {
                Text("Raise the log level in Advanced settings for more detail.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 820, height: 560)
        .task { await follow() }
    }

    /// Reads the log again whenever it has grown, for as long as the sheet is open.
    private func follow() async {
        let log = game.lastLogURL
        var last: FileStamp?
        var isFirst = true
        while !Task.isCancelled {
            let stamp = FileStamp(log)
            if isFirst || stamp != last {
                isFirst = false
                last = stamp
                text = await Task.detached { LogDiagnostics.readTail(log, limit: 400_000) }.value ?? ""
            }
            try? await Task.sleep(for: .milliseconds(700))
        }
    }
}
