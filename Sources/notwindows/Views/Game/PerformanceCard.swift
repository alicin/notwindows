import SwiftUI

/// The switch for measuring a game and what was measured: as it happens while it runs, and its last session afterwards.
struct PerformanceCard: View {
    @Environment(GameLibrary.self) private var library
    let gameID: UUID

    var body: some View {
        if let game = library.game(gameID) {
            let live = library.performance[gameID]
            SettingsCard(title: "Measurements", symbol: "gauge.with.needle.fill", tint: .pink, subtitle: "How the game runs on this Mac") {
                if live != nil {
                    StatusPill(text: "Live", symbol: "dot.radiowaves.left.and.right", tint: .green)
                } else {
                    StatusPill(text: game.isMeasured ? "On" : "Off", tint: game.isMeasured ? .green : .secondary)
                }
            } content: {
                ToggleRow(title: "Measure while playing",
                          detail: "Follows the frame rate, CPU, memory and temperatures. They show here while the game runs, and as averages afterwards.",
                          isOn: Binding(get: { game.isMeasured }, set: { library.setMeasured($0, for: gameID) }))
                if game.isMeasured {
                    NoticeRow(Self.caution)
                    if let live {
                        Divider().opacity(0.5)
                        PerformanceFigures(record: live.record, live: live)
                        if live.isTooHot { NoticeRow("The Mac is so warm that macOS is slowing it down.", symbol: "thermometer.high", tint: .red) }
                    } else if let record = game.lastPerformance {
                        Divider().opacity(0.5)
                        PerformanceFigures(record: record)
                        if record.wasTooHot { NoticeRow("The Mac got so warm that macOS slowed it down. A frame limit in Graphics keeps it cooler.", symbol: "thermometer.high", tint: .red) }
                    }
                }
            }
        }
    }

    private static let caution: String = {
        let text = "Measuring can cost a little performance, mostly in games that draw very busy scenes. Turn it off when you don't need it."
        // Hiding Apple's overlay is only known to work from macOS 26.
        if #available(macOS 26, *) { return text }
        return text + " Apple's Metal HUD may show on screen while it's on."
    }()
}

/// A row of figures: the latest with the average below for a running game, or the averages of an earlier session.
private struct PerformanceFigures: View {
    let record: PerformanceRecord
    var live: LivePerformance?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(caption).font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 12, alignment: .topLeading)], alignment: .leading, spacing: 12) {
                figure("Frame rate", "speedometer", record.frameRate, now: live?.frameRate, missing: live?.logsFrames == false ? "From the next launch" : "Not reported") { "\(Int($0.rounded())) fps" }
                figure("CPU", "cpu", record.processor, now: live?.processor, note: "of \(ProcessInfo.processInfo.activeProcessorCount) cores") { $0.formatted(.percent.precision(.fractionLength(0))) }
                figure("Memory", "memorychip", record.memory, now: live?.memory) { Int64($0).formatted(.byteCount(style: .memory)) }
                if record.processorTemperature.seconds > 0 {
                    figure("CPU temperature", "thermometer.medium", record.processorTemperature, now: live?.temperature.processor, format: Self.degrees)
                }
                if record.graphicsTemperature.seconds > 0 {
                    figure("GPU temperature", "thermometer.medium", record.graphicsTemperature, now: live?.temperature.graphics, format: Self.degrees)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var caption: String {
        if live != nil { return "Now · \(record.renderer)" }
        let start = record.start.formatted(.dateTime.day().month(.wide).hour().minute())
        return "Averages of \(start) · \(Format.playtime(record.seconds)) · \(record.renderer)"
    }

    private func figure(_ title: String, _ symbol: String, _ figure: PerformanceRecord.Figure, now: Double?, note: String? = nil,
                        missing: String = "Measuring…", format: (Double) -> String) -> some View {
        let isMissing = figure.seconds == 0
        let value = live == nil ? figure.average : now
        let below = isMissing ? missing : live == nil ? "highest \(format(figure.highest))" : "average \(format(figure.average))"
        return VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
            Text(isMissing ? "–" : value.map(format) ?? "–")
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(note.map { isMissing ? below : "\($0), \(below)" } ?? below)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private static func degrees(_ value: Double) -> String {
        Measurement(value: value, unit: UnitTemperature.celsius)
            .formatted(.measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0))))
    }
}
