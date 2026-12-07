import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct CodexOffDeviceUsageTests {
    @Test
    func `estimate counts account tokens missing from local hours per UTC day`() throws {
        let calendar = Self.chicago
        // 2026-12-06 12:00 CST; a three-day local window starts 2026-12-04 06:00 UTC.
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 12)))
        let account = CodexAccountDailyTokens(fetchedAt: now, buckets: [
            .init(day: "2026-12-04", tokens: 1000),
            .init(day: "2026-12-05", tokens: 500),
            .init(day: "2026-12-06", tokens: 300),
            .init(day: "2026-12-07", tokens: 999),
        ])
        let local = Self.snapshot(
            hourly: [
                CostUsageHourlyEntry(hour: Self.utc(2026, 12, 5, 10), totalTokens: 200, costUSD: 1),
                CostUsageHourlyEntry(hour: Self.utc(2026, 12, 6, 3), totalTokens: 400, costUSD: 1),
            ],
            breakdowns: [Self.breakdown("gpt-6.2-astra", standardCost: 2, standardTokens: 1000)],
            now: now)

        let usage = try #require(CodexOffDeviceUsage.estimate(
            account: account,
            local: local,
            days: 3,
            now: now,
            calendar: calendar))

        // 12-04 is only partly inside the local window; 12-06 has more local than account tokens.
        #expect(usage.tokens == 300)
        #expect(abs((usage.costUSD ?? 0) - 0.6) < 1e-9)
    }

    @Test
    func `estimate falls back to every local model when gpt-6.2-astra is absent`() throws {
        let calendar = Self.chicago
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 12)))
        let account = CodexAccountDailyTokens(fetchedAt: now, buckets: [.init(day: "2026-12-06", tokens: 300)])
        let local = Self.snapshot(
            hourly: [],
            breakdowns: [Self.breakdown("gpt-6.2-sol", standardCost: 1, standardTokens: 1000)],
            now: now)

        // Two local days start 2026-12-05 06:00 UTC, so 2026-12-06 is the only full UTC day.
        let usage = try #require(CodexOffDeviceUsage.estimate(
            account: account,
            local: local,
            days: 2,
            now: now,
            calendar: calendar))

        #expect(usage.tokens == 300)
        #expect(abs((usage.costUSD ?? 0) - 0.3) < 1e-9)
    }

    @Test
    func `days without hourly rows subtract their local daily total`() throws {
        let calendar = Self.chicago
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 12)))
        let account = CodexAccountDailyTokens(fetchedAt: now, buckets: [.init(day: "2026-12-06", tokens: 300)])
        let local = Self.snapshot(
            hourly: [],
            breakdowns: [Self.breakdown("gpt-6.2-astra", standardCost: 1, standardTokens: 1000)],
            day: "2026-12-06",
            dayTokens: 250,
            now: now)

        let usage = try #require(CodexOffDeviceUsage.estimate(
            account: account,
            local: local,
            days: 2,
            now: now,
            calendar: calendar))

        #expect(usage.tokens == 50)
    }

    @Test
    func `off-device usage joins the window totals and gets its own card line`() throws {
        let base = CostUsageTokenSnapshot(
            sessionTokens: 10,
            sessionCostUSD: 1,
            last30DaysTokens: 1000,
            last30DaysCostUSD: 10,
            daily: [],
            updatedAt: Date())
        let snapshot = base.addingOffDeviceUsage(CodexOffDeviceUsage(tokens: 500, costUSD: 5))

        #expect(snapshot.last30DaysTokens == 1500)
        #expect(snapshot.last30DaysCostUSD == 15)
        #expect(snapshot.sessionCostUSD == 1)

        let section = try #require(UsageMenuCardView.Model.tokenUsageSection(
            provider: .codex,
            enabled: true,
            comparisonPeriodsEnabled: false,
            snapshot: snapshot,
            error: nil))
        #expect(section.meteredLine == "Cloud: $5.00 · \(UsageFormatter.tokenCountString(500)) tokens")
    }

    @Test
    func `account usage is read once a day after one in the morning`() throws {
        let calendar = Self.chicago
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            let parts = DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)
            return try #require(calendar.date(from: parts))
        }

        #expect(try UsageStore.codexAccountUsageIsDue(
            lastFetchedAt: nil, lastAttemptAt: nil, now: date(6, 0, 30), calendar: calendar))
        #expect(try !UsageStore.codexAccountUsageIsDue(
            lastFetchedAt: date(5, 1, 10), lastAttemptAt: nil, now: date(6, 0, 30), calendar: calendar))
        #expect(try UsageStore.codexAccountUsageIsDue(
            lastFetchedAt: date(5, 1, 10), lastAttemptAt: nil, now: date(6, 1, 5), calendar: calendar))
        #expect(try !UsageStore.codexAccountUsageIsDue(
            lastFetchedAt: date(5, 1, 10),
            lastAttemptAt: date(6, 1, 0),
            now: date(6, 1, 10),
            calendar: calendar))
    }

    private static let chicago: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return calendar
    }()

    private static func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private static func breakdown(
        _ model: String,
        standardCost: Double,
        standardTokens: Int) -> CostUsageDailyReport.ModelBreakdown
    {
        CostUsageDailyReport.ModelBreakdown(
            modelName: model,
            costUSD: standardCost,
            totalTokens: standardTokens,
            standardCostUSD: standardCost,
            standardTokens: standardTokens)
    }

    private static func snapshot(
        hourly: [CostUsageHourlyEntry],
        breakdowns: [CostUsageDailyReport.ModelBreakdown],
        day: String = "2026-12-05",
        dayTokens: Int? = nil,
        now: Date) -> CostUsageTokenSnapshot
    {
        CostUsageTokenSnapshot(
            sessionTokens: nil,
            sessionCostUSD: nil,
            last30DaysTokens: nil,
            last30DaysCostUSD: nil,
            daily: [CostUsageDailyReport.Entry(
                date: day,
                inputTokens: nil,
                outputTokens: nil,
                totalTokens: dayTokens,
                costUSD: nil,
                modelsUsed: nil,
                modelBreakdowns: breakdowns)],
            hourly: hourly,
            updatedAt: now)
    }
}
