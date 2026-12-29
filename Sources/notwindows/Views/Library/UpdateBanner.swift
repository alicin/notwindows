import SwiftUI

/// A quiet line about a newer runtime, engine or notwindows.
struct UpdateBanner: View {
    @Environment(GameLibrary.self) private var library
    @Environment(EngineManager.self) private var engines
    @Environment(RuntimeManager.self) private var runtime
    let notice: UpdateNotice

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title3)
                .foregroundStyle(.blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title).font(.callout.weight(.semibold))
                Text(notice.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            action
            Button { library.dismiss(notice) } label: { Image(systemName: "xmark").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .help("Don't show this version again")
                .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.blue.opacity(0.18)))
    }

    @ViewBuilder
    private var action: some View {
        switch notice.kind {
        case .runtime:
            if let progress = runtime.progress {
                DownloadProgress(value: progress) { runtime.cancelInstall() }
            } else {
                Button("Update") { Task { await library.updateRuntime() } }
            }
        case .engine(let current, let latest):
            if let progress = engines.progress[latest.name] {
                DownloadProgress(value: progress) { engines.cancelInstall(latest.name) }
            } else {
                Button("Download") { Task { await library.install(latest, replacing: current) } }
            }
        case .app(_, let page):
            Link("View Release", destination: page)
        }
    }
}

/// How far a download is, with a way to stop it.
struct DownloadProgress: View {
    let value: Double
    var width: CGFloat = 110
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: value)
                .frame(width: width)
                .accessibilityLabel("Download")
            Button(action: cancel) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .help("Cancel the download")
                .accessibilityLabel("Cancel download")
        }
    }
}
