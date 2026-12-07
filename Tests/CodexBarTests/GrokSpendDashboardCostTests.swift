import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct GrokSpendDashboardCostTests {
    @Test
    func `recorded grok cost reaches the dashboard beside unmetered and zero token days`() throws {
        let calendar = Calendar.current
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let days = try (0..<4).map { offset in
            try #require(calendar.date(byAdding: .day, value: -offset, to: now))
        }.map { CostUsageLocalDay.key(from: $0, calendar: calendar) }
        let daily = [
            Self.entry(date: days[3], tokens: 400, costUSD: nil, unmetered: 2),
            Self.entry(date: days[2], tokens: 0, costUSD: nil, unmetered: nil),
            Self.entry(date: days[1], tokens: 900, costUSD: 3, unmetered: nil),
            Self.entry(date: days[0], tokens: 100, costUSD: 1.5, unmetered: 1),
        ]
        let snapshot = CostUsageTokenSnapshot(
            sessionTokens: 100,
            sessionCostUSD: 1.5,
            last30DaysTokens: 1400,
            last30DaysCostUSD: 4.5,
            historyDays: 30,
            historyCoverageIsEstablished: true,
            meteredCostUSD: 4.5,
            costProvenance: .vendorMetered,
            daily: daily,
            updatedAt: now)

        let model = SpendDashboardModel.build(
            inputs: [.init(provider: .grok, displayName: "Grok", snapshot: snapshot)],
            requestedDays: 30,
            now: now)
        let row = try #require(model.groups.flatMap(\.providers).first { $0.id == UsageProvider.grok.rawValue })

        #expect(row.totalCost == 4.5)
        #expect(row.totalTokens == 1400)
    }

    @Test
    func `unexplained missing grok cost still withholds the total`() throws {
        let calendar = Calendar.current
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let daily = [
            Self.entry(date: CostUsageLocalDay.key(from: yesterday, calendar: calendar), tokens: 400, costUSD: nil),
            Self.entry(date: CostUsageLocalDay.key(from: now, calendar: calendar), tokens: 100, costUSD: 1),
        ]
        let snapshot = CostUsageTokenSnapshot(
            sessionTokens: 100,
            sessionCostUSD: 1,
            last30DaysTokens: 500,
            last30DaysCostUSD: 1,
            historyDays: 30,
            historyCoverageIsEstablished: true,
            meteredCostUSD: 1,
            costProvenance: .vendorMetered,
            daily: daily,
            updatedAt: now)

        let model = SpendDashboardModel.build(
            inputs: [.init(provider: .grok, displayName: "Grok", snapshot: snapshot)],
            requestedDays: 30,
            now: now)
        let row = try #require(model.groups.flatMap(\.providers).first { $0.id == UsageProvider.grok.rawValue })

        #expect(row.totalCost == nil)
    }

    private static func entry(
        date: String,
        tokens: Int,
        costUSD: Double?,
        unmetered: Int? = nil) -> CostUsageDailyReport.Entry
    {
        CostUsageDailyReport.Entry(
            date: date,
            inputTokens: nil,
            outputTokens: nil,
            totalTokens: tokens,
            requestCount: 1,
            costUSD: costUSD,
            modelsUsed: ["grok-4.7-build-fast"],
            modelBreakdowns: nil,
            unmeteredRequestCount: unmetered)
    }
}
