import SwiftUI

struct FrameLimitCard: View {
    @Binding var limit: Int
    /// The display the renderer keeps in step with, if it does.
    let display: DisplayTiming?
    /// Why the game's renderer can't limit frames, if it can't.
    let locked: String?

    private var choices: [Int] {
        let rates = display?.fittingRates ?? [30, 40, 50, 60, 75, 90, 100, 120, 144]
        // Imported settings, or ones made with another display, can have a limit that isn't in the list.
        return (rates + (limit > 0 && !rates.contains(limit) ? [limit] : [])).sorted()
    }

    /// What the game gets, which can be less than it's set to.
    private func rate(for limit: Int) -> Int { display?.shownRate(for: limit) ?? limit }

    private var footer: String {
        var text = "Keeps the Mac cooler and quieter. If the game has a limit of its own, the lower one applies. Turn off half-rate VSync in the game, which can halve this one."
        if let display, display.fittingRates != nil { text += " DXMT and D3DMetal keep in step with the display, so these are the rates that fit \(display.refreshRate) Hz." }
        return text
    }

    var body: some View {
        SettingsCard(title: "Frame rate", symbol: "speedometer", tint: .green, footer: footer, locked: locked) {
            StatusPill(text: locked != nil || limit == 0 ? "No limit" : "\(rate(for: limit)) fps", tint: locked != nil || limit == 0 ? .secondary : .green)
        } content: {
            SettingRow(title: "Limit frames per second") {
                Picker("Limit frames per second", selection: locked == nil ? $limit : .constant(0)) {
                    Text("Off").tag(0)
                    Divider()
                    ForEach(choices, id: \.self) { choice in
                        Text(rate(for: choice) == choice ? "\(choice) fps" : "\(choice) fps (\(rate(for: choice)) on this display)").tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}
