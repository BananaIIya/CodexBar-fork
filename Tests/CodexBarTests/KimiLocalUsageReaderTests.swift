import Foundation
import Testing
@testable import CodexBarCore

struct KimiLocalUsageReaderTests {
    @Test
    func `K2 point 8 coding alias uses disclosed reference rates and accepts an override`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([Self.record(model: "kimi-code/kimi-for-coding")])
        let row = try #require(fixture.read().report.data.first)
        #expect(row.totalTokens == 19)
        #expect(try abs(#require(row.costUSD) - 0.0000205) < 1e-12)
        let custom = CostUsageCustomPricing.parse(Data("""
        {"kimi-for-coding/kimi-for-coding":{"input":2,"output":10,"cacheRead":0.2,"cacheWrite":4}}
        """.utf8))
        #expect(try abs(#require(fixture.read(prices: custom).report.data.first?.costUSD) - 0.000048) < 1e-12)
    }

    @Test
    func `counts request tokens once and prices cache components separately`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([
            Self.record(),
            Self.record(type: "context.append_loop_event"),
            Self.record(type: "agent.message.appended"),
            Self.record(scope: "session"),
            Self.record(model: "openai/fictitious-model"),
        ])
        let result = try fixture.read(prices: Self.prices)
        #expect(result.isComplete)
        let row = try #require(result.report.data.first)
        #expect(row.inputTokens == 16)
        #expect(row.outputTokens == 3)
        #expect(row.cacheReadTokens == 10)
        #expect(row.cacheCreationTokens == 2)
        #expect(row.totalTokens == 19)
        #expect(row.requestCount == 1)
        #expect(row.modelsUsed == ["kimi-test-model"])
        #expect(try abs(#require(row.costUSD) - 0.000048) < 1e-12)
        #expect(row.estimatedRequestCount == 1)
    }

    @Test
    func `subscription catalog zero stays unknown but explicit free pricing is honored`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([Self.record()])
        let catalog = try Self.catalog(cost: ["input": 0, "output": 0, "cache_read": 0, "cache_write": 0])
        let unknown = try fixture.read(catalog: catalog)
        #expect(unknown.report.data.first?.costUSD == nil)
        #expect(unknown.report.data.first?.unpricedRequestCount == 1)
        let free = CostUsageCustomPricing.parse(Data("""
        {"kimi-test-model":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}
        """.utf8))
        #expect(try fixture.read(prices: free, catalog: catalog).report.data.first?.costUSD == 0)
    }

    @Test
    func `exact Kimi catalog prices work and partial overlays do not borrow missing rates`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([Self.record()])
        let catalog = try Self.catalog(cost: ["input": 2, "output": 10, "cache_read": 0.2, "cache_write": 4])
        #expect(try abs(#require(fixture.read(catalog: catalog).report.summary?.totalCostUSD) - 0.000048) < 1e-12)
        let partial = CostUsageCustomPricing.parse(Data("{\"kimi-test-model\":{\"input\":2}}".utf8))
        #expect(try fixture.read(prices: partial, catalog: catalog).report.data.first?.costUSD == nil)
    }

    @Test
    func `invalid tokens mark partial history without discarding valid requests`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([
            Self.record(), Self.record(input: -1), Self.record(input: Int.max),
        ])
        let result = try fixture.read()
        #expect(!result.isComplete)
        #expect(result.report.summary?.totalTokens == 19)
        #expect(result.report.data.first?.requestCount == 1)
    }

    @Test
    func `date filtering uses the selected calendar and ignores future events`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([
            Self.record(time: Self.now.timeIntervalSince1970 * 1000),
            Self.record(time: Self.now.addingTimeInterval(-86400).timeIntervalSince1970 * 1000),
            Self.record(time: Self.now.addingTimeInterval(1).timeIntervalSince1970 * 1000),
        ])
        let result = try fixture.read(historyDays: 1)
        #expect(result.report.data.count == 1)
        #expect(result.report.data.first?.requestCount == 1)
        #expect(result.report.data.first?.date == "2026-11-02")
    }

    @Test
    func `missing and oversized histories do not claim complete zero usage`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        #expect(try !fixture.read().isAvailable)
        try fixture.write([Self.record()])
        var limits = KimiLocalUsageReader.Limits()
        limits.fileBytes = 1
        let result = try fixture.read(limits: limits)
        #expect(result.isAvailable)
        #expect(!result.isComplete)
        #expect(result.report.data.isEmpty)
    }

    @Test
    func `fetcher exposes local tokens without manufacturing a dollar total`() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.write([Self.record()])
        let cache = fixture.root.appendingPathComponent("cache")
        #expect(ModelsDevCache.save(
            catalog: ModelsDevCatalog(providers: [:]), fetchedAt: Self.now, cacheRoot: cache))
        let fetcher = CostUsageFetcher(scannerOptions: .init(cacheRoot: cache, calendar: Self.calendar))
        let snapshot = try await fetcher.loadTokenSnapshot(
            provider: .kimi, environment: fixture.environment, now: Self.now, allowPricingRefresh: false)
        #expect(snapshot.last30DaysTokens == 19)
        #expect(snapshot.last30DaysCostUSD == nil)
        #expect(snapshot.sessionCostUSD == nil)
        #expect(snapshot.daily.first?.unpricedRequestCount == 1)
        #expect(KimiProviderDescriptor.descriptor.cli.supportsCostCommand)
    }

    private static let now = Date(timeIntervalSince1970: 1_793_620_800)
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static let prices = CostUsageCustomPricing.parse(Data("""
    {"kimi-for-coding/kimi-test-model":{"input":2,"output":10,"cacheRead":0.2,"cacheWrite":4}}
    """.utf8))

    private static func record(
        type: String = "usage.record",
        scope: String = "turn",
        model: String = "kimi-code/kimi-test-model",
        input: Int = 4,
        time: Double = Self.now.timeIntervalSince1970 * 1000) -> [String: Any]
    {
        [
            "type": type,
            "time": time,
            "model": model,
            "usageScope": scope,
            "usage": ["inputOther": input, "output": 3, "inputCacheRead": 10, "inputCacheCreation": 2],
        ]
    }

    private static func catalog(cost: [String: Double]) throws -> ModelsDevCatalog {
        let data = try JSONSerialization.data(withJSONObject: [
            "kimi-for-coding": [
                "id": "kimi-for-coding",
                "models": ["kimi-test-model": ["id": "kimi-test-model", "cost": cost]],
            ],
        ])
        return try JSONDecoder().decode(ModelsDevCatalog.self, from: data)
    }

    private struct Fixture {
        let root: URL

        init() throws {
            self.root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("kimi-local-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        }

        var environment: [String: String] {
            ["HOME": self.root.path, "KIMI_CODE_HOME": self.root.path]
        }

        func cleanUp() { try? FileManager.default.removeItem(at: self.root) }

        func write(_ records: [[String: Any]]) throws {
            let file = self.root.appendingPathComponent("sessions/workspace/session/agents/main/wire.jsonl")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = Data()
            for record in records {
                try data.append(JSONSerialization.data(withJSONObject: record))
                data.append(0x0A)
            }
            try data.write(to: file)
        }

        func read(
            prices: CostUsageCustomPricing = .empty,
            catalog: ModelsDevCatalog = ModelsDevCatalog(providers: [:]),
            historyDays: Int = 30,
            limits: KimiLocalUsageReader.Limits = .init()) throws -> KimiLocalUsageReader.Result
        {
            try KimiLocalUsageReader.read(
                environment: self.environment,
                now: KimiLocalUsageReaderTests.now,
                historyDays: historyDays,
                calendar: KimiLocalUsageReaderTests.calendar,
                customPricing: prices,
                pricing: CostUsagePricing.ClaudeResolver(catalog: catalog),
                limits: limits)
        }
    }
}
