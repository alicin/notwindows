import SwiftUI

/// Backing up and restoring a game's saves.
struct SaveBackupsCard: View {
    @Environment(GameLibrary.self) private var library
    let gameID: UUID
    @State private var backups: [SaveBackup] = []

    var body: some View {
        if let game = library.game(gameID) {
            let isBusy = library.state(of: gameID).isBusy
            SettingsCard(title: "Save backups", symbol: "externaldrive.fill.badge.timemachine", tint: .green,
                         footer: "The last \(SaveFiles.kept) backups are kept. Saves that are only online, or in places notwindows can't tell are this game's, aren't included.") {
                if !backups.isEmpty { StatusPill(text: "\(backups.count)", tint: .green) }
            } content: {
                SettingRow(title: "Back up saves", detail: "Copies the game's save files to a zip in the library's Backups folder.") {
                    Button("Back Up Now") { library.backUpSaves(gameID) }
                        .disabled(isBusy || !game.isPrefixInitialized)
                }
                ForEach(backups) { backup in
                    RowDivider()
                    SettingRow(title: backup.date.formatted(date: .abbreviated, time: .shortened), detail: detail(of: backup)) {
                        HStack(spacing: 10) {
                            Button("Restore…") { confirmRestore(backup, game: game) }
                                .disabled(isBusy || !game.isPrefixInitialized)
                            Menu {
                                Button("Show in Finder", systemImage: "folder") { if let archive = backup.archive { NSWorkspace.shared.activateFileViewerSelecting([archive]) } }
                                Button("Delete…", systemImage: "trash", role: .destructive) { confirmDelete(backup) }
                            } label: {
                                Image(systemName: "ellipsis").accessibilityLabel("More for this backup")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }
                    }
                }
            }
            .task(id: isBusy) { refresh() }
        }
    }

    private func detail(of backup: SaveBackup) -> String {
        [backup.reason.title, backup.summary].compactMap { $0 }.joined(separator: " · ")
    }

    private func refresh() {
        guard let game = library.game(gameID) else { return }
        Task { backups = await Task.detached(priority: .utility) { SaveFiles.backups(of: game) }.value }
    }

    private func confirmRestore(_ backup: SaveBackup, game: Game) {
        var text = "Files from the backup replace the ones there now, which are backed up first."
        let others = library.saveUsers(of: game).filter { $0.id != game.id }.map(\.name)
        if backup.coversPrefix, library.sharesPrefix(game) {
            text += "\n\nnotwindows couldn't tell this game's saves apart, so the backup has everything saved in the prefix. Restoring it also takes "
                + (others.isEmpty ? "other games" : others.prefix(3).formatted(.list(type: .and))) + " back to that day."
        }
        if game.isSteamGame { text += "\n\nIf the game uses Steam Cloud, Steam may ask which saves to keep the next time you play." }
        guard Confirmation.ask("Restore \(game.name)'s saves from \(backup.date.formatted(date: .abbreviated, time: .shortened))?", text, button: "Restore", isDestructive: false) != nil else { return }
        library.restoreSaves(backup, for: gameID)
    }

    private func confirmDelete(_ backup: SaveBackup) {
        guard Confirmation.ask("Delete this backup?", "The backup from \(backup.date.formatted(date: .abbreviated, time: .shortened)) will be deleted right away.", button: "Delete") != nil else { return }
        SaveFiles.delete(backup)
        refresh()
    }
}
