import SwiftUI

/// The switch for measuring a game and what was measured: as it happens while it runs, its last session afterwards, and
/// each renderer's result to compare them.
struct PerformanceCard: View {
    @Environment(GameLibrary.self) private var library
    let gameID: UUID
    /// Whether another renderer could draw the game.
    var hasOtherRenderers = true

    var body: some View {
        if let game = library.game(gameID) {
            let live = library.performance[gameID]
            // On its own, the last session is already shown in full.
            let results = live == nil && game.rendererResults == [game.lastPerformance] ? [] : game.rendererResults
            SettingsCard(title: "Performance Stats", symbol: "gauge.with.needle.fill", tint: .pink, subtitle: "How the game runs on this Mac") {
                if live != nil {
                    StatusPill(text: "Live", symbol: "dot.radiowaves.left.and.right", tint: .green)
                } else {
                    StatusPill(text: game.isMeasured ? "On" : "Off", tint: game.isMeasured ? .green : .secondary)
                }
            } content: {
                ToggleRow(title: "Record performance while playing",
                          detail: "Follows the frame rate, CPU, memory and temperatures. They show here while the game runs, and afterwards as averages for each renderer you play with.",
                          isOn: Binding(get: { game.isMeasured }, set: { library.setMeasured($0, for: gameID) }))
                if game.isMeasured { NoticeRow(Self.caution) }
                if let record = live?.record ?? game.lastPerformance {
                    Divider().opacity(0.5)
                    PerformanceFigures(record: record, live: live)
                    if live?.isTooHot == true {
                        NoticeRow("The Mac is so warm that macOS is slowing it down.", symbol: "thermometer.high", tint: .red)
                    } else if live == nil, record.wasTooHot {
                        NoticeRow("The Mac got so warm that macOS slowed it down. A frame limit in Graphics keeps it cooler.", symbol: "thermometer.high", tint: .red)
                    }
                }
                if !results.isEmpty {
                    Divider().opacity(0.5)
                    RendererResults(results: results)
                }
                if game.lastPerformance != nil || !results.isEmpty {
                    Divider().opacity(0.5)
                    HStack(spacing: 14) {
                        Text(!results.isEmpty ? "Each renderer's latest session of a minute or more. To compare them fairly, play the same part of the game with the same graphics settings."
                                : hasOtherRenderers ? "Choose another renderer in Graphics and play again to compare the two here." : "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Clear Results") { library.clearMeasurements(gameID) }
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private static let caution: String = {
        let text = "Uses slightly more CPU, mostly in games that draw very busy scenes. Turn it off when you don't need it."
        // Hiding Apple's overlay is only known to work from macOS 26.
        if #available(macOS 26, *) { return text }
        return text + " Apple's Metal HUD may show on screen while it's on."
    }()
}

/// A grid of figures: the latest with the average below for a running game, or the averages of an earlier session.
private struct PerformanceFigures: View {
    let record: PerformanceRecord
    var live: LivePerformance?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(caption).font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12, alignment: .topLeading)], alignment: .leading, spacing: 12) {
                figure("Frame rate", "speedometer", record.frameRate, now: live?.frameRate, missing: noFrames, format: Show.rate)
                tile("Slowest 1%", "tortoise", record.slowestRate.map(Show.rate),
                     record.slowestRate == nil ? noFrames : live == nil ? "the nearer the average, the smoother" : "so far this session")
                figure("CPU", "cpu", record.processor, now: live?.processor, note: "of \(ProcessInfo.processInfo.activeProcessorCount) cores", format: Show.share)
                figure("Memory", "memorychip", record.memory, now: live?.memory, format: Show.memory)
                if record.processorTemperature.seconds > 0 {
                    figure("CPU temperature", "thermometer.medium", record.processorTemperature, now: live?.temperature.processor, format: Show.degrees)
                }
                if record.graphicsTemperature.seconds > 0 {
                    figure("GPU temperature", "thermometer.medium", record.graphicsTemperature, now: live?.temperature.graphics, format: Show.degrees)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var caption: String {
        if let live {
            return ["Now", record.renderer, record.restraints, live.isCounting ? nil : "averages are paused while the game is in the background"]
                .compactMap { $0 }.joined(separator: " · ")
        }
        let start = record.start.formatted(.dateTime.day().month(.wide).hour().minute())
        return ["Averages of \(start)", Format.playtime(record.seconds), record.renderer, record.restraints].compactMap { $0 }.joined(separator: " · ")
    }

    private var noFrames: String {
        guard let live else { return "Not reported" }
        return live.logsFrames ? "Waiting for data…" : "From the next launch"
    }

    private func figure(_ title: String, _ symbol: String, _ figure: PerformanceRecord.Figure, now: Double?, note: String? = nil,
                        missing: String = "Waiting for data…", format: (Double) -> String) -> some View {
        let isMissing = figure.seconds == 0
        let below = isMissing ? missing : live == nil ? "highest \(format(figure.highest))" : "average \(format(figure.average))"
        return tile(title, symbol, live == nil ? isMissing ? nil : format(figure.average) : now.map(format),
                    note.map { isMissing ? below : "\($0), \(below)" } ?? below)
    }

    private func tile(_ title: String, _ symbol: String, _ value: String?, _ below: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
            Text(value ?? "–")
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(below)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A row for each renderer, the fastest first.
private struct RendererResults: View {
    let results: [PerformanceRecord]

    private struct Column: Identifiable {
        let id: String
        let value: (PerformanceRecord) -> String?

        init(_ title: String, _ value: @escaping (PerformanceRecord) -> String?) {
            id = title
            self.value = value
        }

        init(_ title: String, _ figure: KeyPath<PerformanceRecord, PerformanceRecord.Figure>, _ format: @escaping (Double) -> String) {
            self.init(title) { $0[keyPath: figure].seconds > 0 ? format($0[keyPath: figure].average) : nil }
        }
    }

    private static let frames = [Column("Frame rate", \.frameRate, Show.rate), Column("Slowest 1%") { $0.slowestRate.map(Show.rate) }]
    private static let usage = [Column("CPU", \.processor, Show.share), Column("Memory", \.memory, Show.memory)]
    private static let temperatures = [Column("CPU temp.", \.processorTemperature, Show.degrees), Column("GPU temp.", \.graphicsTemperature, Show.degrees)]

    var body: some View {
        let temperatures = Self.temperatures.filter { column in results.contains { column.value($0) != nil } }
        ViewThatFits(in: .horizontal) {
            table(Self.frames + Self.usage + temperatures)
            table(Self.frames + Self.usage)
            table(Self.frames)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func table(_ columns: [Column]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 20, verticalSpacing: 10) {
            GridRow {
                Text("Renderer").gridColumnAlignment(.leading)
                ForEach(columns) { Text($0.id) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityHidden(true)
            ForEach(results.sorted(by: Self.isFaster), id: \.renderer) { record in
                GridRow {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(record.renderer).font(.callout.weight(.semibold))
                        Text([record.start.formatted(.dateTime.day().month(.wide)), Format.playtime(record.seconds), record.restraints].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(columns.compactMap { column in column.value(record).map { "\(column.id) \($0)" } }.joined(separator: ", "))
                    ForEach(columns) { column in
                        Text(column.value(record) ?? "–")
                            .font(.callout)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    /// The display holds many games to the same rate. The one that keeps to it best is ahead then.
    private static func isFaster(_ a: PerformanceRecord, _ b: PerformanceRecord) -> Bool {
        let rates = (a.frameRate.average.rounded(), b.frameRate.average.rounded())
        return rates.0 == rates.1 ? (a.slowestRate ?? 0) > (b.slowestRate ?? 0) : rates.0 > rates.1
    }
}

private extension PerformanceRecord {
    /// The settings that kept the frame rate down, which make a comparison unfair.
    var restraints: String? {
        let limit = ["DXMT", "DXVK", "D9VK", "D3DMetal"].contains(renderer) ? frameLimit.map { "limited to \($0) fps" } : nil
        let parts = [limit, isRetina == true ? "Retina" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private enum Show {
    static func rate(_ value: Double) -> String { "\(Int(value.rounded())) fps" }

    static func share(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }

    static func memory(_ value: Double) -> String { Int64(value).formatted(.byteCount(style: .memory)) }

    static func degrees(_ value: Double) -> String {
        Measurement(value: value, unit: UnitTemperature.celsius)
            .formatted(.measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0))))
    }
}
