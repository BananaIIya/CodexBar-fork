import CodexBarCore
import Foundation
import Testing

/// Codex starts a weekly window at its first request. Between a reset and that request the usage
/// API floats `resetsAt` at `capturedAt + 7d` on every refresh. Treating those floating values as
/// forecasts manufactured one window per refresh, so the real previous window fell out of the four
/// listed and the request that opened the new window (logged 13 ms before its nominal start)
/// rendered as an eight-minute "Previous window".
struct CodexQuotaWindowIdleGapTests {
    @Test
    func `floating forecasts after a redeemed reset add no windows`() throws {
        let fixture = try RedeemedResetFixture()
        let weeks = fixture.snapshot.quotaWeekSummaries(
            resetAt: fixture.liveReset,
            windowMinutes: CostUsageTokenSnapshot.quotaWeekMinutes,
            resetObservations: fixture.observations,
            now: fixture.now,
            calendar: fixture.calendar)

        try #require(weeks.count >= 3)
        #expect(weeks[0].start == fixture.liveReset.addingTimeInterval(-Self.week))
        #expect(weeks[0].end == fixture.liveReset)
        // The opening request belongs to the window it opened.
        #expect(Self.cents(weeks[0].totalCostUSD) == 4553)
        #expect(weeks[1].start == fixture.previousStart)
        // Without a reported redemption the first idle refresh bounds the previous window.
        #expect(weeks[1].end == fixture.firstIdleRefresh)
        #expect(Self.cents(weeks[1].totalCostUSD) == 35300)
        #expect(weeks[2].end == fixture.previousStart)
        #expect(Self.cents(weeks[2].totalCostUSD) == 45300)
        #expect(!weeks.contains { $0.end.timeIntervalSince($0.start) < 24 * 60 * 60 })
    }

    @Test
    func `a reported redemption ends the previous window and starts no window of its own`() throws {
        let fixture = try RedeemedResetFixture()
        let redeemed = try Self.date("2026-12-02T05:00:00Z")
        let weeks = fixture.snapshot.quotaWeekSummaries(
            resetAt: fixture.liveReset,
            windowMinutes: CostUsageTokenSnapshot.quotaWeekMinutes,
            observedResetInstants: [redeemed],
            resetObservations: fixture.observations,
            now: fixture.now,
            calendar: fixture.calendar)

        try #require(weeks.count >= 2)
        #expect(weeks[0].start == fixture.liveReset.addingTimeInterval(-Self.week))
        #expect(Self.cents(weeks[0].totalCostUSD) == 4553)
        #expect(weeks[1].start == fixture.previousStart)
        #expect(weeks[1].end == redeemed)
        #expect(Self.cents(weeks[1].totalCostUSD) == 35300)
    }

    @Test
    func `raw boundaries ignore floating forecasts`() throws {
        let fixture = try RedeemedResetFixture()
        let boundaries = CostUsageTokenSnapshot.quotaWeekBoundaries(
            liveNextReset: fixture.liveReset,
            observedNextResets: [],
            resetObservations: fixture.observations,
            windowMinutes: CostUsageTokenSnapshot.quotaWeekMinutes,
            now: fixture.now,
            calendar: fixture.calendar)
        let floatingStarts = try ["2026-12-02T05:04:18Z", "2026-12-02T05:59:42Z", "2026-12-02T06:04:42Z"]
            .map(Self.date)
        #expect(!boundaries.contains { floatingStarts.contains($0) })
        #expect(boundaries.contains(fixture.previousStart))
    }

    @Test
    func `an idle stretch after a natural rollover is folded into the next window`() throws {
        let calendar = try Self.utcCalendar()
        let rollover = try Self.date("2026-07-16T15:00:00Z")
        let firstRequest = rollover.addingTimeInterval(5 * 3600)
        let now = firstRequest.addingTimeInterval(3600)
        let observations = [
            CostUsageQuotaResetObservation(capturedAt: rollover.addingTimeInterval(-3 * 86400), resetsAt: rollover),
            // Idle refreshes: the forecast floats a full week ahead of each refresh.
            CostUsageQuotaResetObservation(
                capturedAt: rollover.addingTimeInterval(3600),
                resetsAt: rollover.addingTimeInterval(3600 + Self.week - 1)),
            CostUsageQuotaResetObservation(
                capturedAt: rollover.addingTimeInterval(2 * 3600),
                resetsAt: rollover.addingTimeInterval(2 * 3600 + Self.week - 2)),
        ]
        let snapshot = Self.snapshot(now: now, slices: [
            (rollover.addingTimeInterval(-86400), 10),
            (firstRequest.addingTimeInterval(-0.5), 1),
            (firstRequest.addingTimeInterval(1800), 5),
        ])
        let weeks = snapshot.quotaWeekSummaries(
            resetAt: firstRequest.addingTimeInterval(Self.week),
            windowMinutes: CostUsageTokenSnapshot.quotaWeekMinutes,
            resetObservations: observations,
            now: now,
            calendar: calendar)

        try #require(weeks.count >= 2)
        #expect(weeks[0].start == firstRequest)
        #expect(Self.cents(weeks[0].totalCostUSD) == 600)
        #expect(weeks[1].start == rollover.addingTimeInterval(-Self.week))
        #expect(weeks[1].end == rollover)
        #expect(Self.cents(weeks[1].totalCostUSD) == 1000)
    }

    @Test
    func `a refresh right after a first request does not hide that window`() throws {
        let calendar = try Self.utcCalendar()
        let start = try Self.date("2026-07-10T09:00:00Z")
        let bankedStart = start.addingTimeInterval(2 * 86400)
        let now = bankedStart.addingTimeInterval(2 * 3600)
        let observations = [
            // Thirty seconds after the first request the forecast still reads almost a full week.
            CostUsageQuotaResetObservation(
                capturedAt: start.addingTimeInterval(30),
                resetsAt: start.addingTimeInterval(Self.week)),
            CostUsageQuotaResetObservation(
                capturedAt: start.addingTimeInterval(3600),
                resetsAt: start.addingTimeInterval(Self.week)),
            CostUsageQuotaResetObservation(
                capturedAt: bankedStart.addingTimeInterval(3600),
                resetsAt: bankedStart.addingTimeInterval(Self.week)),
        ]
        let snapshot = Self.snapshot(now: now, slices: [
            (start.addingTimeInterval(600), 7),
            (bankedStart.addingTimeInterval(1800), 3),
        ])
        let weeks = snapshot.quotaWeekSummaries(
            resetAt: bankedStart.addingTimeInterval(Self.week),
            windowMinutes: CostUsageTokenSnapshot.quotaWeekMinutes,
            resetObservations: observations,
            now: now,
            calendar: calendar)

        try #require(weeks.count >= 2)
        #expect(Self.cents(weeks[0].totalCostUSD) == 300)
        #expect(weeks[1].start == start)
        #expect(weeks[1].end == bankedStart)
        #expect(Self.cents(weeks[1].totalCostUSD) == 700)
    }

    private static let week = TimeInterval(CostUsageTokenSnapshot.quotaWeekMinutes * 60)

    private static func cents(_ value: Double?) -> Int? {
        value.map { Int(($0 * 100).rounded()) }
    }

    private static func utcCalendar() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        return calendar
    }

    private static func date(_ value: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return try #require(formatter.date(from: value))
    }

    private static func snapshot(now: Date, slices: [(Date, Double)]) -> CostUsageTokenSnapshot {
        CostUsageTokenSnapshot(
            sessionTokens: nil,
            sessionCostUSD: nil,
            last30DaysTokens: nil,
            last30DaysCostUSD: nil,
            historyDays: 30,
            daily: [],
            quotaSlices: slices.map { CostUsageTimedEntry(timestamp: $0.0, totalTokens: 100, costUSD: $0.1) },
            updatedAt: now)
    }

    /// Weekly observations recorded by the app around a reset-credit redemption on 2026-12-01
    /// (America/Chicago), copied from its plan-utilization history.
    private struct RedeemedResetFixture {
        let calendar: Calendar
        let now: Date
        let liveReset: Date
        let previousStart: Date
        let firstIdleRefresh: Date
        let observations: [CostUsageQuotaResetObservation]
        let snapshot: CostUsageTokenSnapshot

        init() throws {
            self.calendar = try CodexQuotaWindowIdleGapTests.utcCalendar()
            self.now = try CodexQuotaWindowIdleGapTests.date("2026-12-02T18:42:40Z")
            self.liveReset = try CodexQuotaWindowIdleGapTests.date("2026-12-09T06:12:23Z")
            self.previousStart = try CodexQuotaWindowIdleGapTests.date("2026-11-28T18:53:27Z")
            self.firstIdleRefresh = try CodexQuotaWindowIdleGapTests.date("2026-12-02T05:04:19Z")
            let pairs = [
                ("2026-11-24T18:51:04Z", "2026-12-01T18:11:21Z"),
                ("2026-11-26T06:59:03Z", "2026-12-03T06:50:43Z"),
                ("2026-11-28T11:55:42Z", "2026-12-03T06:50:43Z"),
                ("2026-11-28T18:59:47Z", "2026-12-05T18:53:27Z"),
                ("2026-12-01T21:55:13Z", "2026-12-05T18:53:27Z"),
                ("2026-12-02T04:54:19Z", "2026-12-05T18:53:27Z"),
                ("2026-12-02T05:04:19Z", "2026-12-09T05:04:18Z"),
                ("2026-12-02T05:59:44Z", "2026-12-09T05:59:42Z"),
                ("2026-12-02T06:04:43Z", "2026-12-09T06:04:42Z"),
                ("2026-12-02T06:55:30Z", "2026-12-09T06:12:23Z"),
                ("2026-12-02T18:42:40Z", "2026-12-09T06:12:23Z"),
            ]
            self.observations = try pairs.map {
                try CostUsageQuotaResetObservation(
                    capturedAt: CodexQuotaWindowIdleGapTests.date($0.0),
                    resetsAt: CodexQuotaWindowIdleGapTests.date($0.1))
            }
            self.snapshot = try CodexQuotaWindowIdleGapTests.snapshot(now: self.now, slices: [
                (CodexQuotaWindowIdleGapTests.date("2026-11-27T03:00:00Z"), 453),
                (CodexQuotaWindowIdleGapTests.date("2026-11-30T12:00:00Z"), 121),
                (CodexQuotaWindowIdleGapTests.date("2026-12-01T15:00:00Z"), 232),
                // The request that opened the new window, logged just before `resetsAt - 7d`.
                (CodexQuotaWindowIdleGapTests.date("2026-12-02T06:12:22.987Z"), 0.53),
                (CodexQuotaWindowIdleGapTests.date("2026-12-02T08:00:00Z"), 45),
            ])
        }
    }
}
