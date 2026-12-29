import SwiftUI

/// Moves a highlight through games laid out in rows, for the arrow keys.
enum GridNavigation {
    /// Splits each section into rows of `columns`, since a new section starts a new row.
    static func rows<ID>(_ sections: [[ID]], columns: Int) -> [[ID]] {
        let columns = max(columns, 1)
        return sections.flatMap { section in
            stride(from: 0, to: section.count, by: columns).map { Array(section[$0..<min($0 + columns, section.count)]) }
        }
    }

    static func move<ID: Equatable>(from current: ID?, _ direction: MoveCommandDirection, in rows: [[ID]]) -> ID? {
        guard let current, let row = rows.firstIndex(where: { $0.contains(current) }), let column = rows[row].firstIndex(of: current) else {
            return rows.first?.first
        }
        let all = rows.flatMap { $0 }
        let index = all.firstIndex(of: current) ?? 0
        switch direction {
        case .left: return all[max(index - 1, 0)]
        case .right: return all[min(index + 1, all.count - 1)]
        case .up: return row == 0 ? current : rows[row - 1][min(column, rows[row - 1].count - 1)]
        case .down: return row == rows.count - 1 ? current : rows[row + 1][min(column, rows[row + 1].count - 1)]
        @unknown default: return current
        }
    }

    /// How many columns LazyVGrid's adaptive layout makes of `width`.
    static func columns(width: CGFloat, minimum: CGFloat, spacing: CGFloat) -> Int {
        max(Int((width + spacing) / (minimum + spacing)), 1)
    }
}
