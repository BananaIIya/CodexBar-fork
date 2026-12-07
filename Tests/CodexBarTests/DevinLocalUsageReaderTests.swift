#if os(macOS)

import Foundation
import SQLite3
import Testing
@testable import CodexBarCore

struct DevinLocalUsageReaderTests {
    @Test
    func `copied response nodes count once and vendor routes are priced`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.createSessionsDatabase()
        let claude = Self.metrics(input: 100, output: 1000, cacheRead: 10000, cacheWrite: 2000)
        try fixture.insertNode(request: "r1", model: "claude-test-5-1-max", metrics: claude)
        try fixture.insertNode(request: "r1", model: "claude-test-5-1-max", metrics: claude)
        try fixture.insertNode(
            request: "r2", model: "gpt-9-1-test-high", metrics: Self.metrics(input: 3, output: 500, cacheRead: 20000))
        try fixture.insertNode(request: "r3", model: "swe-test-max", metrics: Self.metrics(input: 900, output: 90))
        try fixture.insertNode(request: "r4", role: "user", model: "", metrics: Self.metrics(input: 5, output: 5))
        try fixture.insertNode(request: "r5", model: "claude-test-5-1-max", metrics: nil)

        let result = try fixture.read()

        #expect(result.isAvailable)
        #expect(result.isComplete)
        let day = try #require(result.report.data.first)
        #expect(result.report.data.count == 1)
        #expect(day.requestCount == 3)
        #expect(day.unpricedRequestCount == 1)
        let claudeMicros: Double = 100 * 5.0 + 1000 * 25.0 + 10000 * 0.5 + 2000 * 6.25
        let gptMicros: Double = 3 * 2.0 + 500 * 10.0 + 20000 * 0.2
        let claudeCost = claudeMicros / 1_000_000
        let gptCost = gptMicros / 1_000_000
        #expect(abs((day.costUSD ?? -1) - (claudeCost + gptCost)) < 1e-12)
        #expect(day.inputTokens == 1003)
        #expect(day.cacheReadTokens == 30000)
        #expect(day.cacheCreationTokens == 2000)
        let swe = try #require(day.modelBreakdowns?.first { $0.modelName == "swe-test-max" })
        #expect(swe.costUSD == nil)
        #expect(swe.totalTokens == 990)
    }

    @Test
    func `model routes undo dashed versions and effort suffixes`() {
        #expect(DevinModelPricing.route(for: "gpt-9-1-test-max-priority") == .init(
            providerID: "openai",
            modelIDs: ["gpt-9.1-test-max", "gpt-9-1-test-max", "gpt-9.1-test", "gpt-9-1-test"],
            isPriority: true,
            isFast: false))
        #expect(DevinModelPricing.route(for: "claude-test-5-1-xhigh") == .init(
            providerID: "anthropic",
            modelIDs: ["claude-test-5-1-xhigh", "claude-test-5-1"],
            isPriority: false,
            isFast: false))
        #expect(DevinModelPricing.route(for: "kimi-k9-1-test-high") == .init(
            providerID: "moonshotai",
            modelIDs: ["kimi-k9.1-test-high", "kimi-k9-1-test-high", "kimi-k9.1-test", "kimi-k9-1-test"],
            isPriority: false,
            isFast: false))
        #expect(DevinModelPricing.route(for: "glm-9-1-test-low") == .init(
            providerID: "zai",
            modelIDs: ["glm-9.1-test-low", "glm-9-1-test-low", "glm-9.1-test", "glm-9-1-test"],
            isPriority: false,
            isFast: false))
        #expect(DevinModelPricing.route(for: "swe-test-max") == nil)
        #expect(DevinModelPricing.route(for: "compactor") == nil)
    }

    @Test
    func `kimi and glm models price from their vendor catalogs`() {
        let resolver = CostUsagePricing.ClaudeResolver(catalog: Self.catalog)
        let tokens = DevinLocalUsageReader.Tokens(input: 1000, output: 100, cacheRead: 10000, cacheWrite: 0)
        let kimi = DevinModelPricing.costUSD(
            model: "kimi-k9-1-test-high", tokens: tokens, customPricing: .empty, pricing: resolver)
        let glm = DevinModelPricing.costUSD(
            model: "glm-9-1-test-low", tokens: tokens, customPricing: .empty, pricing: resolver)
        #expect(abs((kimi ?? -1) - (1000 * 3.0 + 100 * 15.0 + 10000 * 0.3) / 1_000_000) < 1e-12)
        #expect(abs((glm ?? -1) - (1000 * 0.15 + 100 * 0.5 + 10000 * 0.03) / 1_000_000) < 1e-12)
    }

    @Test
    func `SWE models use Devin list prices without speed tiers or unpublished cache writes`() {
        let resolver = CostUsagePricing.ClaudeResolver(catalog: Self.catalog)
        let tokens = DevinLocalUsageReader.Tokens(input: 1000, output: 100, cacheRead: 10000, cacheWrite: 0)
        func cost(_ model: String, _ tokens: DevinLocalUsageReader.Tokens, _ custom: CostUsageCustomPricing = .empty)
            -> Double?
        {
            DevinModelPricing.costUSD(model: model, tokens: tokens, customPricing: custom, pricing: resolver)
        }
        #expect(abs((cost("swe-2-1-max", tokens) ?? -1) - (1000 * 2.0 + 100 * 10.0 + 10000 * 0.2) / 1_000_000)
            < 1e-12)
        #expect(abs((cost("swe-2-max", tokens) ?? -1) - (1000 * 3.0 + 100 * 15.0 + 10000 * 0.3) / 1_000_000)
            < 1e-12)
        #expect(cost("swe-2-1-max-fast", tokens) == nil)
        #expect(cost("swe-2-1-ultrafast-max", tokens) == nil)
        let withCacheWrite = DevinLocalUsageReader.Tokens(input: 1000, output: 100, cacheRead: 0, cacheWrite: 50)
        #expect(cost("swe-2-1-max", withCacheWrite) == nil)

        let custom = CostUsageCustomPricing.parse(Data(#"{"devin/swe-2-1-max":{"input":1,"output":1}}"#.utf8))
        let noCache = DevinLocalUsageReader.Tokens(input: 1000, output: 1000, cacheRead: 0, cacheWrite: 0)
        #expect(abs((cost("swe-2-1-max", noCache, custom) ?? -1) - 0.002) < 1e-12)
    }

    @Test
    func `speed tiers never read as standard prices`() {
        let resolver = CostUsagePricing.ClaudeResolver(catalog: Self.catalog)
        let tokens = DevinLocalUsageReader.Tokens(input: 1000, output: 1000, cacheRead: 0, cacheWrite: 0)
        let standard = DevinModelPricing.costUSD(
            model: "gpt-9-1-test-max", tokens: tokens, customPricing: .empty, pricing: resolver)
        let priority = DevinModelPricing.costUSD(
            model: "gpt-9-1-test-max-priority", tokens: tokens, customPricing: .empty, pricing: resolver)
        #expect(abs((standard ?? -1) - 0.012) < 1e-12)
        #expect(abs((priority ?? -1) - 0.024) < 1e-12)
        #expect(DevinModelPricing.costUSD(
            model: "claude-test-5-1-max-fast", tokens: tokens, customPricing: .empty, pricing: resolver) == nil)

        let custom = CostUsageCustomPricing.parse(Data(#"{"devin/swe-test-max":{"input":1,"output":2}}"#.utf8))
        #expect(abs((DevinModelPricing.costUSD(
            model: "swe-test-max", tokens: tokens, customPricing: custom, pricing: resolver) ?? -1) - 0.003) < 1e-12)
    }

    @Test
    func `responses before the history window are excluded`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.createSessionsDatabase()
        let old = Self.now.addingTimeInterval(-40 * 24 * 60 * 60)
        try fixture.insertNode(
            request: "old", model: "claude-test-5-1", metrics: Self.metrics(input: 1, output: 1), at: old)
        try fixture.insertNode(request: "new", model: "claude-test-5-1", metrics: Self.metrics(input: 1, output: 1))

        let result = try fixture.read()

        #expect(result.report.data.map(\.requestCount) == [1])
    }

    @Test
    func `sessions directory override and missing database`() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let moved = fixture.root.appendingPathComponent("moved", isDirectory: true)
        #expect(DevinLocalUsageReader.databaseURL(environment: [
            "HOME": fixture.root.path,
            DevinLocalUsageReader.sessionsDirectoryEnvironmentKey: moved.path,
        ]) == moved.appendingPathComponent("sessions.db"))

        let result = try fixture.read()

        #expect(!result.isAvailable)
        #expect(result.report.data.isEmpty)
    }

    @Test
    func `cost fetcher prices local Devin history from the cached catalog`() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.createSessionsDatabase()
        try fixture.insertNode(
            request: "r1", model: "claude-test-5-1-max", metrics: Self.metrics(input: 1000, output: 1000))
        let cache = fixture.root.appendingPathComponent("pricing-cache", isDirectory: true)
        #expect(ModelsDevCache.save(catalog: Self.catalog, fetchedAt: Self.now, cacheRoot: cache))

        let snapshot = try await CostUsageFetcher(scannerOptions: .init(cacheRoot: cache, calendar: Self.calendar))
            .loadTokenSnapshot(
                provider: .devin,
                environment: ["HOME": fixture.root.path],
                now: Self.now,
                allowPricingRefresh: false)

        #expect(abs((snapshot.last30DaysCostUSD ?? -1) - 0.03) < 1e-12)
        #expect(snapshot.last30DaysTokens == 2000)
        #expect(DevinProviderDescriptor.descriptor.cli.supportsCostCommand)
    }

    // MARK: - Fixtures

    fileprivate static let now = Date(timeIntervalSince1970: 1_795_000_000)
    fileprivate static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static var catalog: ModelsDevCatalog {
        ModelsDevCatalog(providers: [
            "anthropic": .init(id: "anthropic", name: "Anthropic", models: ["claude-test-5-1": .init(
                id: "claude-test-5-1",
                name: nil,
                cost: .init(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
                limit: nil)]),
            "openai": .init(id: "openai", name: "OpenAI", models: ["gpt-9.1-test": .init(
                id: "gpt-9.1-test", name: nil, cost: .init(input: 2, output: 10, cacheRead: 0.2), limit: nil)]),
            "moonshotai": .init(id: "moonshotai", name: "Moonshot AI", models: ["kimi-k9.1-test": .init(
                id: "kimi-k9.1-test",
                name: nil,
                cost: .init(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3),
                limit: nil)]),
            "zai": .init(id: "zai", name: "Z.AI", models: ["glm-9.1-test": .init(
                id: "glm-9.1-test",
                name: nil,
                cost: .init(input: 0.15, output: 0.5, cacheRead: 0.03, cacheWrite: 0),
                limit: nil)]),
        ])
    }

    private static func metrics(
        input: Int,
        output: Int,
        cacheRead: Int? = nil,
        cacheWrite: Int? = nil) -> [String: Any]
    {
        var metrics: [String: Any] = ["input_tokens": input, "output_tokens": output]
        if let cacheRead { metrics["cache_read_tokens"] = cacheRead }
        if let cacheWrite { metrics["cache_creation_tokens"] = cacheWrite }
        return metrics
    }

    private struct Fixture {
        let root: URL
        let databaseURL: URL
        private let nodeCounter = Counter()

        init() throws {
            self.root = FileManager.default.temporaryDirectory
                .appendingPathComponent("DevinLocalUsageReaderTests-\(UUID().uuidString)", isDirectory: true)
            self.databaseURL = DevinLocalUsageReader.databaseURL(environment: ["HOME": self.root.path])
            try FileManager.default.createDirectory(
                at: self.databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: self.root)
        }

        func read() throws -> DevinLocalUsageReader.Result {
            try DevinLocalUsageReader.read(
                environment: ["HOME": self.root.path],
                now: DevinLocalUsageReaderTests.now,
                historyDays: 30,
                calendar: DevinLocalUsageReaderTests.calendar,
                customPricing: .empty,
                pricing: CostUsagePricing.ClaudeResolver(catalog: DevinLocalUsageReaderTests.catalog))
        }

        func createSessionsDatabase() throws {
            try self.withDatabase { db in
                try Self.exec(db, """
                    CREATE TABLE message_nodes (
                      row_id INTEGER PRIMARY KEY AUTOINCREMENT,
                      session_id TEXT NOT NULL,
                      node_id INTEGER NOT NULL,
                      parent_node_id INTEGER,
                      chat_message TEXT NOT NULL,
                      created_at INTEGER NOT NULL,
                      metadata TEXT
                    );
                """)
            }
        }

        func insertNode(
            request: String,
            role: String = "assistant",
            model: String,
            metrics: [String: Any]?,
            at date: Date = DevinLocalUsageReaderTests.now.addingTimeInterval(-3600)) throws
        {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            // Devin writes microsecond precision.
            let stamp = formatter.string(from: date).replacingOccurrences(of: "Z", with: "123Z")
            var metadata: [String: Any] = ["request_id": request, "created_at": stamp, "generation_model": model]
            if let metrics { metadata["metrics"] = metrics }
            let message: [String: Any] = ["role": role, "content": "", "metadata": metadata]
            let json = try String(data: JSONSerialization.data(withJSONObject: message), encoding: .utf8) ?? "{}"
            let node = self.nodeCounter.next()
            try self.withDatabase { db in
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(
                    db,
                    "INSERT INTO message_nodes (session_id, node_id, chat_message, created_at) VALUES (?, ?, ?, ?)",
                    -1,
                    &stmt,
                    nil) == SQLITE_OK
                else { throw FixtureError.sqlite }
                defer { sqlite3_finalize(stmt) }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                sqlite3_bind_text(stmt, 1, "session-1", -1, transient)
                sqlite3_bind_int64(stmt, 2, Int64(node))
                sqlite3_bind_text(stmt, 3, json, -1, transient)
                sqlite3_bind_int64(stmt, 4, Int64(date.timeIntervalSince1970) + 1)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw FixtureError.sqlite }
            }
        }

        private func withDatabase(_ body: (OpaquePointer?) throws -> Void) throws {
            var db: OpaquePointer?
            guard sqlite3_open(self.databaseURL.path, &db) == SQLITE_OK else { throw FixtureError.sqlite }
            defer { sqlite3_close(db) }
            try body(db)
        }

        private static func exec(_ db: OpaquePointer?, _ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw FixtureError.sqlite }
        }
    }

    private final class Counter: @unchecked Sendable {
        private var value = 0
        func next() -> Int {
            self.value += 1
            return self.value
        }
    }

    private enum FixtureError: Error {
        case sqlite
    }
}

struct DevinAppQuotaCacheReaderTests {
    @Test
    func `cached quota maps weekly usage, hidden daily quota, plan, and overage balance`() throws {
        let fixture = try Self.writeCache(#"""
        {"planName":"Max","quota":{"dailyRemainingPercent":100,"weeklyRemainingPercent":75,
        "overageBalanceMicros":10000000,"dailyResetAtUnix":1795593600,"weeklyResetAtUnix":1795939200,
        "hideDailyQuota":true,"hideWeeklyQuota":false}}
        """#)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let result = try DevinAppQuotaCacheReader(databaseURL: fixture)
            .read(now: Date(timeIntervalSince1970: 1_795_590_000))

        #expect(!result.isEstimated)
        #expect(result.snapshot.daily == nil)
        #expect(result.snapshot.weekly == DevinQuotaWindow(
            usedPercent: 25, resetsAt: Date(timeIntervalSince1970: 1_795_939_200)))
        #expect(result.snapshot.planName == "Max")
        #expect(result.snapshot.overageBalance == 10)
        let usage = result.snapshot.toUsageSnapshot()
        #expect(usage.secondary?.usedPercent == 25)
        #expect(usage.providerCost?.used == 10)
    }

    @Test
    func `windows past their reset restart at zero until the next reset`() throws {
        let fixture = try Self.writeCache(#"""
        {"planName":"Max","quota":{"dailyRemainingPercent":40,"weeklyRemainingPercent":75,
        "dailyResetAtUnix":1795593600,"weeklyResetAtUnix":1795939200}}
        """#)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let now = Date(timeIntervalSince1970: 1_795_600_000)
        let result = try DevinAppQuotaCacheReader(databaseURL: fixture).read(now: now)

        #expect(result.isEstimated)
        #expect(result.snapshot.daily == DevinQuotaWindow(
            usedPercent: 0, resetsAt: Date(timeIntervalSince1970: 1_795_593_600 + 86400)))
        #expect(result.snapshot.weekly?.usedPercent == 25)
    }

    @Test
    func `missing cache and missing quota report distinct errors`() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevinAppQuotaCacheReaderTests-\(UUID().uuidString)/state.vscdb")
        #expect(throws: DevinAppQuotaCacheError.notFound) {
            _ = try DevinAppQuotaCacheReader(databaseURL: missing).read()
        }
        let fixture = try Self.writeCache(#"{"planName":"Max"}"#)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        #expect(throws: DevinAppQuotaCacheError.noQuota) {
            _ = try DevinAppQuotaCacheReader(databaseURL: fixture).read()
        }
    }

    private static func writeCache(_ json: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevinAppQuotaCacheReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("state.vscdb")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CacheError.sqlite }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(
            db,
            "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)",
            nil,
            nil,
            nil) == SQLITE_OK
        else { throw CacheError.sqlite }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO ItemTable (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK
        else { throw CacheError.sqlite }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, "windsurf.reactSettings.cachedPlanInfoData:user-test", -1, transient)
        sqlite3_bind_text(stmt, 2, json, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CacheError.sqlite }
        return url
    }

    private enum CacheError: Error {
        case sqlite
    }
}

#endif
