import Foundation
import Testing
@testable import notwindows

struct RecentSectionTests {
    @Test func headingsCountWholeDaysBeforeToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 1)))
        func heading(daysAgo: Int) -> String {
            RecentSection.heading(for: calendar.date(byAdding: .day, value: -daysAgo, to: now)!, now: now, calendar: calendar)
        }
        #expect(heading(daysAgo: 2) == "Previous 7 Days")
        #expect(heading(daysAgo: 7) == "Previous 7 Days")
        #expect(heading(daysAgo: 8) == "Previous 30 Days")
        #expect(heading(daysAgo: 30) == "Previous 30 Days")
        #expect(heading(daysAgo: 31) == "Earlier")
    }
}
