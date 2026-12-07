import Foundation
import Testing
@testable import CodexBarCore

struct GrokLocalUsageRecordsTests {
    @Test
    func `per turn usage records carry recorded cost and model breakdowns`() throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calendar = Calendar.current
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let session = try Self.session(in: home, named: "session-a")
        try Self.writeUsage(at: session, turns: [
            Self.turn(
                endedAt: yesterday,
                input: 900,
                output: 60,
                cacheRead: 800,
                reasoning: 40,
                ticks: 25_000_000_000,
                models: ["grok-4.6-build": (960, 25_000_000_000)]),
            Self.turn(
                endedAt: now,
                input: 400,
                output: 20,
                cacheRead: 300,
                reasoning: 0,
                ticks: 7_500_000_000,
                models: ["grok-4.6-build": (300, 5_000_000_000), "grok-4.7-build-fast": (120, 2_500_000_000)]),
        ])

        let summary = GrokLocalSessionScanner.summarize(env: ["GROK_HOME": home.path], lookbackDays: 7, now: now)
        #expect(summary.sessionCount == 1)
        #expect(summary.totalTokens == 1380)
        #expect(summary.daily.map(\.costUSD) == [2.5, 0.75])
        #expect(summary.daily.map(\.inputTokens) == [900, 400])
        #expect(summary.daily.map(\.cacheReadTokens) == [800, 300])
        #expect(summary.daily.map(\.sessionCount) == [1, 1])

        let snapshot = try #require(summary.toCostUsageTokenSnapshot(historyDays: 7))
        #expect(snapshot.last30DaysCostUSD == 3.25)
        #expect(snapshot.meteredCostUSD == 3.25)
        #expect(snapshot.costProvenance == .vendorMetered)
        #expect(snapshot.sessionTokens == 420)
        #expect(snapshot.sessionCostUSD == 0.75)
        let today = try #require(snapshot.daily.last?.modelBreakdowns)
        #expect(today.map(\.modelName) == ["grok-4.6-build", "grok-4.7-build-fast"])
        #expect(today.map(\.costUSD) == [0.5, 0.25])
        #expect(today.map(\.totalTokens) == [300, 120])
    }

    @Test
    func `usage records replace signals for the same session`() throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let session = try Self.session(in: home, named: "session-a")
        try JSONSerialization.data(withJSONObject: [
            "contextTokensUsed": 5000,
            "totalTokensBeforeCompaction": 0,
            "primaryModelId": "grok-4.6-build",
        ]).write(to: session.appendingPathComponent("signals.json"))
        try Self.writeUsage(at: session, turns: [
            Self.turn(
                endedAt: now,
                input: 90,
                output: 10,
                ticks: 1_000_000_000,
                models: ["grok-4.6-build": (100, nil)]),
        ])
        let legacy = try Self.session(in: home, named: "session-b")
        let signals = legacy.appendingPathComponent("signals.json")
        try JSONSerialization.data(withJSONObject: [
            "contextTokensUsed": 70,
            "totalTokensBeforeCompaction": 0,
            "primaryModelId": "grok-4.5-build",
        ]).write(to: signals)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: signals.path)

        let summary = GrokLocalSessionScanner.summarize(env: ["GROK_HOME": home.path], lookbackDays: 7, now: now)
        #expect(summary.sessionCount == 2)
        #expect(summary.totalTokens == 170)
        let day = try #require(summary.daily.first)
        #expect(day.costUSD == 0.1)
        #expect(day.sessionCount == 2)
        #expect(Set(day.models) == ["grok-4.6-build", "grok-4.5-build"])
        // The model share recorded no cost of its own, so it stays unpriced rather than inheriting the turn's.
        #expect(day.modelUsage == [GrokLocalModelUsage(model: "grok-4.6-build", totalTokens: 100, costUSD: nil)])
    }

    @Test
    func `turns outside the window and turns without recorded cost add no dollars`() throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calendar = Calendar.current
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let old = try #require(calendar.date(byAdding: .day, value: -10, to: now))
        let session = try Self.session(in: home, named: "session-a")
        try Self.writeUsage(at: session, turns: [
            Self.turn(endedAt: old, input: 5000, output: 0, ticks: 90_000_000_000, models: [:]),
            Self.turn(endedAt: now, input: 80, output: 20, ticks: nil, models: [:], primaryModel: "grok-4.7-build"),
        ])

        let summary = GrokLocalSessionScanner.summarize(env: ["GROK_HOME": home.path], lookbackDays: 7, now: now)
        #expect(summary.totalTokens == 100)
        let day = try #require(summary.daily.first)
        #expect(summary.daily.count == 1)
        #expect(day.costUSD == nil)
        #expect(day.unmeteredTurnCount == 1)
        #expect(day.modelUsage == [GrokLocalModelUsage(model: "grok-4.7-build", totalTokens: 100, costUSD: nil)])

        let snapshot = try #require(summary.toCostUsageTokenSnapshot(historyDays: 7))
        #expect(snapshot.last30DaysCostUSD == nil)
        #expect(snapshot.costProvenance == .unknown)
        #expect(snapshot.daily.first?.unmeteredRequestCount == 1)
    }

    @Test
    func `zero token days cost nothing and signals only tokens count as unmetered`() throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calendar = Calendar.current
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let earlier = try #require(calendar.date(byAdding: .day, value: -2, to: now))
        let recorded = try Self.session(in: home, named: "session-a")
        try Self.writeUsage(at: recorded, turns: [
            Self.turn(endedAt: earlier, input: 0, output: 0, ticks: nil, models: [:]),
            Self.turn(endedAt: now, input: 80, output: 20, ticks: 2_000_000_000, models: [:]),
        ])
        let legacy = try Self.session(in: home, named: "session-b")
        let signals = legacy.appendingPathComponent("signals.json")
        try JSONSerialization.data(withJSONObject: ["contextTokensUsed": 50, "totalTokensBeforeCompaction": 0])
            .write(to: signals)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: signals.path)

        let summary = GrokLocalSessionScanner.summarize(env: ["GROK_HOME": home.path], lookbackDays: 7, now: now)
        #expect(summary.daily.map(\.totalTokens) == [0, 150])
        // A recorded zero-token day is a proven $0; today's recorded cost is a lower bound beside unmetered tokens.
        #expect(summary.daily.map(\.costUSD) == [0, 0.2])
        #expect(summary.daily.map(\.unmeteredTurnCount) == [0, 1])
    }

    @Test
    func `signals only histories stay token only`() throws {
        let home = try Self.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let signals = try Self.session(in: home, named: "session-a").appendingPathComponent("signals.json")
        try JSONSerialization.data(withJSONObject: ["contextTokensUsed": 0, "totalTokensBeforeCompaction": 0])
            .write(to: signals)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: signals.path)

        let summary = GrokLocalSessionScanner.summarize(env: ["GROK_HOME": home.path], lookbackDays: 7, now: now)
        #expect(summary.daily.map(\.costUSD) == [nil])
        let snapshot = try #require(summary.toCostUsageTokenSnapshot(historyDays: 7))
        #expect(snapshot.last30DaysCostUSD == nil)
        #expect(snapshot.costProvenance == .unknown)
    }

    @Test
    func `grok microsecond timestamps parse`() throws {
        let date = try #require(GrokLocalSessionScanner.parseTimestamp("2026-10-20T10:10:04.547412+00:00"))
        #expect(abs(date.timeIntervalSince1970 - 1_792_491_004.547) < 0.001)
        #expect(GrokLocalSessionScanner.parseTimestamp("2026-10-20T10:10:04Z") != nil)
        #expect(GrokLocalSessionScanner.parseTimestamp("2026-10-20T10:10:04.5Z") != nil)
        #expect(GrokLocalSessionScanner.parseTimestamp("not a date") == nil)
    }

    // MARK: - Fixtures

    private typealias ModelShares = [String: (tokens: Int, ticks: Int64?)]

    private static func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-usage-records-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private static func session(in home: URL, named name: String) throws -> URL {
        let url = home.appendingPathComponent("sessions/%2Ftmp%2Fdemo/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func turn(
        endedAt: Date,
        input: Int,
        output: Int,
        cacheRead: Int = 0,
        reasoning: Int = 0,
        ticks: Int64?,
        models: ModelShares,
        primaryModel: String? = nil) -> [String: Any]
    {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Grok writes six fractional digits and a numeric offset.
        let stamp = formatter.string(from: endedAt).replacingOccurrences(of: "Z", with: "123+00:00")
        var turn: [String: Any] = [
            "endedAt": stamp,
            "inputTokens": input,
            "outputTokens": output,
            "cachedReadTokens": cacheRead,
            "cacheCreationTokens": 0,
            "reasoningTokens": reasoning,
            "totalTokens": input + output,
            "modelCalls": 1,
        ]
        if let ticks { turn["costUsdTicks"] = ticks }
        if let primaryModel { turn["primaryModelId"] = primaryModel }
        if !models.isEmpty {
            turn["modelUsage"] = models.mapValues { share -> [String: Any] in
                var usage: [String: Any] = ["totalTokens": share.tokens]
                if let ticks = share.ticks { usage["costUsdTicks"] = ticks }
                return usage
            }
        }
        return turn
    }

    private static func writeUsage(at session: URL, turns: [[String: Any]]) throws {
        let url = session.appendingPathComponent("usage.json")
        try JSONSerialization.data(withJSONObject: ["sessionId": session.lastPathComponent, "turns": turns])
            .write(to: url)
    }
}
