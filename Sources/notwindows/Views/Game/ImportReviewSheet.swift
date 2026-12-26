import SwiftUI

/// Everything a settings file or community setup would change, before it does.
struct ImportReviewSheet: View {
    @Environment(GameLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    let pending: PendingImport
    @State private var installsComponents = true

    var body: some View {
        let review = library.review(pending.shared, for: pending.gameID)
        let name = library.game(pending.gameID)?.name ?? ""
        let ordinary = review.changes.filter { !$0.needsAttention }
        let sensitive = review.changes.filter(\.needsAttention)

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Import settings into \(name)?").font(.title3.bold())
                Text(source).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if pending.isOtherGame {
                        notice("These were exported from a different game, “\(pending.shared.game)”.")
                    }
                    if let engine = review.missingEngine {
                        notice("\(engine) isn't installed, so \(name) keeps its engine.")
                    }
                    if !sensitive.isEmpty {
                        group("Check these", "They change what the game's programs load or read. Only import them from someone you trust.", sensitive)
                    }
                    if !ordinary.isEmpty { group("Settings", nil, ordinary) }
                    if review.changes.isEmpty {
                        Text("\(name) already has all of these settings.").foregroundStyle(.secondary)
                    }
                    if !review.winetricks.isEmpty {
                        Toggle(isOn: $installsComponents) {
                            Text("Also install with Winetricks")
                            Text(review.winetricks.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !review.rejected.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Left out").font(.headline)
                            Text("These could affect files or programs outside the game.").font(.caption).foregroundStyle(.secondary)
                            ForEach(review.rejected, id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }

            Divider()
            HStack {
                Text("You can undo this from the game's General tab.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    let verbs = installsComponents ? review.winetricks : []
                    dismiss()
                    SettingsTransfer.apply(pending.shared, to: pending.gameID, installing: verbs, library: library)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(review.changes.isEmpty && (review.winetricks.isEmpty || !installsComponents))
            }
            .padding(14)
        }
        .frame(width: 560, height: 520)
    }

    private var source: String {
        let shared = pending.shared
        return ["From \(shared.game)", shared.summary.nilIfEmpty, shared.note.map { "“\($0)”" }].compactMap { $0 }.joined(separator: " · ")
    }

    private func notice(_ text: String) -> some View {
        NoticeRow(text).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func group(_ title: String, _ detail: String?, _ changes: [SettingsChange]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            VStack(spacing: 0) {
                ForEach(Array(changes.enumerated()), id: \.element.id) { index, change in
                    if index > 0 { RowDivider() }
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if change.needsAttention {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Check this")
                        }
                        Text(change.title).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 12)
                        Text(change.old).foregroundStyle(.secondary).strikethrough()
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary).accessibilityLabel("becomes")
                        Text(change.new).fontWeight(.medium).textSelection(.enabled)
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                }
            }
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
