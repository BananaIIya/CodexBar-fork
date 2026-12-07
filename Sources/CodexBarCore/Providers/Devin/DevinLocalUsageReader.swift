import Foundation

#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite3)
import CSQLite3
#endif

/// Reads the token metrics that the Devin CLI records for local agent turns. Devin Desktop bundles the same CLI,
/// so its local sessions land in the same database. Cloud sessions run remotely and leave no token history here.
///
/// Devin bills by quota, not per token, and records no dollar cost. Dollars are list-price estimates: vendor models
/// use the vendor's catalog price, and Devin's own SWE models use Devin's published list price.
enum DevinLocalUsageReader {
    static let sessionsDirectoryEnvironmentKey = "DEVIN_SESSIONS_DIR"

    struct Result {
        let report: CostUsageDailyReport
        let isAvailable: Bool
        let isComplete: Bool
    }

    struct Tokens: Equatable {
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int

        var total: Int? {
            CheckedSum.integers([self.input, self.output, self.cacheRead, self.cacheWrite])
        }
    }

    private struct Row {
        let model: String
        let date: Date
        let tokens: Tokens
    }

    private struct SQLiteReadFailure: Error {
        let code: Int32
    }

    /// `DEVIN_SESSIONS_DIR` moves the session database; otherwise it lives under `~/.local/share/devin/cli`.
    static func databaseURL(environment: [String: String]) -> URL {
        if let directory = SettingsValue.cleaned(environment[self.sessionsDirectoryEnvironmentKey]) {
            return URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent("sessions.db", isDirectory: false)
        }
        let home = environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("devin", isDirectory: true)
            .appendingPathComponent("cli", isDirectory: true)
            .appendingPathComponent("sessions.db", isDirectory: false)
    }

    // swiftlint:disable:next function_parameter_count
    static func read(
        environment: [String: String],
        now: Date,
        historyDays: Int,
        calendar: Calendar,
        customPricing: CostUsageCustomPricing,
        pricing: CostUsagePricing.ClaudeResolver,
        checkCancellation: () throws -> Void = {}) throws -> Result
    {
        let databaseURL = self.databaseURL(environment: environment)
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return Result(report: .init(data: [], summary: nil), isAvailable: false, isComplete: false)
        }
        let since = calendar.date(
            byAdding: .day, value: -(max(1, historyDays) - 1), to: calendar.startOfDay(for: now)) ?? now

        let scan: (rows: [Row], isComplete: Bool)
        do {
            scan = try self.readRows(databaseURL: databaseURL, since: since, now: now, immutable: false)
        } catch let failure as SQLiteReadFailure {
            // A clean WAL shutdown can remove both sidecars; immutable mode reads that idle file without them.
            guard failure.code == SQLITE_CANTOPEN,
                  !FileManager.default.fileExists(atPath: databaseURL.path + "-wal"),
                  let fallback = try? self.readRows(databaseURL: databaseURL, since: since, now: now, immutable: true)
            else { return Result(report: .init(data: [], summary: nil), isAvailable: false, isComplete: false) }
            scan = fallback
        }
        try checkCancellation()

        let entries = scan.rows.map { row in
            self.entry(row: row, calendar: calendar, customPricing: customPricing, pricing: pricing)
        }
        return Result(
            report: .merged([.init(data: entries, summary: nil)], calendar: calendar),
            isAvailable: true,
            isComplete: scan.isComplete)
    }

    /// One response can be stored on several message nodes (branches and compaction copies) with identical
    /// metrics, so each `request_id` counts once.
    private static let usageSQL = """
        SELECT
          json_extract(chat_message, '$.metadata.request_id'),
          session_id,
          node_id,
          created_at,
          json_extract(chat_message, '$.metadata.created_at'),
          COALESCE(json_extract(chat_message, '$.metadata.generation_model'), ''),
          json_extract(chat_message, '$.metadata.metrics.input_tokens'),
          json_extract(chat_message, '$.metadata.metrics.output_tokens'),
          json_extract(chat_message, '$.metadata.metrics.cache_read_tokens'),
          json_extract(chat_message, '$.metadata.metrics.cache_creation_tokens')
        FROM message_nodes
        WHERE created_at >= ?
          AND json_valid(chat_message)
          AND json_extract(chat_message, '$.role') = 'assistant'
          AND json_type(chat_message, '$.metadata.metrics') = 'object'
        ORDER BY row_id
    """

    private static func readRows(
        databaseURL: URL,
        since: Date,
        now: Date,
        immutable: Bool) throws -> (rows: [Row], isComplete: Bool)
    {
        var db: OpaquePointer?
        let filename = immutable ? "\(databaseURL.absoluteURL.absoluteString)?immutable=1" : databaseURL.path
        let flags = immutable ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI : SQLITE_OPEN_READONLY
        let openResult = sqlite3_open_v2(filename, &db, flags, nil)
        guard openResult == SQLITE_OK else {
            let code = db.map { sqlite3_errcode($0) } ?? openResult
            sqlite3_close(db)
            throw SQLiteReadFailure(code: code)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, self.usageSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteReadFailure(code: sqlite3_errcode(db))
        }
        defer { sqlite3_finalize(stmt) }
        // Node rows are written after their response, so a node older than the window holds an older response.
        sqlite3_bind_int64(stmt, 1, Int64(since.timeIntervalSince1970.rounded(.down)))

        var rows: [Row] = []
        var seenRequests = Set<String>()
        var complete = true
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                complete = false
                break
            }
            let sessionID = self.text(stmt, 1) ?? ""
            let requestKey = self.text(stmt, 0).flatMap { $0.isEmpty ? nil : $0 }
                ?? "\(sessionID)#\(sqlite3_column_int64(stmt, 2))"
            guard seenRequests.insert(requestKey).inserted else { continue }

            guard let tokens = self.tokens(stmt) else {
                complete = false
                continue
            }
            guard tokens.total.map({ $0 > 0 }) ?? false else {
                if tokens.total == nil { complete = false }
                continue
            }
            let nodeSeconds = sqlite3_column_int64(stmt, 3)
            guard let date = self.text(stmt, 4).flatMap(self.parseDate)
                ?? (nodeSeconds > 0 ? Date(timeIntervalSince1970: TimeInterval(nodeSeconds)) : nil)
            else {
                complete = false
                continue
            }
            guard date >= since, date <= now else { continue }
            rows.append(Row(model: self.text(stmt, 5) ?? "", date: date, tokens: tokens))
        }
        return (rows, complete)
    }

    /// Output tokens must be present; absent cache classes count as zero. Negative counts are malformed.
    private static func tokens(_ stmt: OpaquePointer?) -> Tokens? {
        guard sqlite3_column_type(stmt, 7) == SQLITE_INTEGER else { return nil }
        let values = (6...9).map { index -> Int? in
            switch sqlite3_column_type(stmt, Int32(index)) {
            case SQLITE_NULL: 0
            case SQLITE_INTEGER: Int(exactly: sqlite3_column_int64(stmt, Int32(index)))
            default: nil
            }
        }
        guard values.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        let counts = values.compactMap(\.self)
        return Tokens(input: counts[0], output: counts[1], cacheRead: counts[2], cacheWrite: counts[3])
    }

    private static func text(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        // Devin writes microseconds; drop the fraction if this platform's formatter rejects that precision.
        guard let fraction = raw.range(of: #"\.\d+"#, options: .regularExpression) else {
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: raw)
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw.replacingCharacters(in: fraction, with: ""))
    }

    private static func entry(
        row: Row,
        calendar: Calendar,
        customPricing: CostUsageCustomPricing,
        pricing: CostUsagePricing.ClaudeResolver) -> CostUsageDailyReport.Entry
    {
        let trimmed = row.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = trimmed.isEmpty ? "unknown" : trimmed
        let cost = trimmed.isEmpty ? nil : DevinModelPricing.costUSD(
            model: trimmed, tokens: row.tokens, customPricing: customPricing, pricing: pricing)
        let tokens = row.tokens
        return .init(
            date: CostUsageLocalDay.key(from: row.date, calendar: calendar),
            inputTokens: tokens.input,
            outputTokens: tokens.output,
            cacheReadTokens: tokens.cacheRead,
            cacheCreationTokens: tokens.cacheWrite,
            totalTokens: tokens.total,
            requestCount: 1,
            costUSD: cost,
            modelsUsed: [model],
            modelBreakdowns: [.init(
                modelName: model,
                costUSD: cost,
                totalTokens: tokens.total,
                requestCount: 1,
                inputTokens: tokens.input,
                outputTokens: tokens.output,
                cacheReadTokens: tokens.cacheRead,
                cacheCreationTokens: tokens.cacheWrite)],
            unpricedRequestCount: cost == nil ? 1 : 0,
            estimatedRequestCount: cost == nil ? 0 : 1)
    }
}

/// Maps Devin's model IDs (`<model>-<effort>[-fast|-priority]`, dashed versions) to list prices.
enum DevinModelPricing {
    static let customProviderID = "devin"

    struct Route: Equatable {
        let providerID: String
        let modelIDs: [String]
        let isPriority: Bool
        let isFast: Bool
    }

    private static let effortSuffix = #"-(max|xhigh|high|medium|low|minimal|none)$"#

    static func route(for raw: String) -> Route? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var isPriority = false
        var isFast = false
        if name.hasSuffix("-priority") {
            isPriority = true
            name.removeLast("-priority".count)
        } else if name.hasSuffix("-fast") {
            isFast = true
            name.removeLast("-fast".count)
        }
        let names = self.effortCandidates(name)
        guard let vendor = self.vendorRoutes.first(where: { vendor in
            names.allSatisfy { $0.hasPrefix(vendor.prefix) }
        }) else { return nil }
        let ids = names.flatMap { id -> [String] in
            guard let pattern = vendor.dashedVersion else { return [id] }
            let dotted = id.replacingOccurrences(of: pattern, with: "$1.$2", options: .regularExpression)
            return dotted == id ? [id] : [dotted, id]
        }
        return Route(providerID: vendor.providerID, modelIDs: ids, isPriority: isPriority, isFast: isFast)
    }

    /// Provider-specific by design: each vendor family Devin serves prices from that vendor's first-party catalog
    /// route. Devin dashes dotted minor versions (`gpt-6-2-astra` is `gpt-6.2-astra`, `glm-5-3-flash` is
    /// `glm-5.3-flash`, `kimi-k3-1-pro` is `kimi-k3.1-pro`), so both spellings are tried.
    private static let vendorRoutes: [(prefix: String, providerID: String, dashedVersion: String?)] = [
        ("claude-", "anthropic", nil),
        ("gpt-", "openai", #"^(gpt-\d+)-(\d+)(?=-|$)"#),
        ("kimi-", "moonshotai", #"^(kimi-k\d+)-(\d+)(?=-|$)"#),
        ("glm-", "zai", #"^(glm-\d+)-(\d+)(?=-|$)"#),
    ]

    /// Tries the full ID first, because some vendor models end in an effort-like word.
    private static func effortCandidates(_ name: String) -> [String] {
        guard let effort = name.range(of: self.effortSuffix, options: .regularExpression) else { return [name] }
        return [name, String(name[..<effort.lowerBound])]
    }

    private struct ListPrice {
        let input: Double
        let output: Double
        let cacheRead: Double
        let cacheWrite: Double?

        func costUSD(_ tokens: DevinLocalUsageReader.Tokens) -> Double? {
            var perMillion = Double(tokens.input) * self.input + Double(tokens.output) * self.output
                + Double(tokens.cacheRead) * self.cacheRead
            if tokens.cacheWrite > 0 {
                guard let cacheWrite = self.cacheWrite else { return nil }
                perMillion += Double(tokens.cacheWrite) * cacheWrite
            }
            return perMillion / 1_000_000
        }
    }

    /// Devin's own models have no catalog entry. These are Devin's published self-serve list prices in USD per 1M
    /// tokens (docs.devin.ai/desktop/models). Launch promotions and free periods are ignored, like every other
    /// list-price estimate here. Devin publishes no cache-write price, so a response with cache writes stays unpriced.
    private static let firstPartyListPrices: [String: ListPrice] = [
        "swe-2-1": ListPrice(input: 2, output: 10, cacheRead: 0.2, cacheWrite: nil),
        "swe-2": ListPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: nil),
    ]

    static func firstPartyListPriceCost(model raw: String, tokens: DevinLocalUsageReader.Tokens) -> Double? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Faster tiers (for example SWE-2.1 Ultrafast) cost more; never read them as the standard price.
        guard !name.hasSuffix("-fast"), !name.hasSuffix("-priority") else { return nil }
        for candidate in self.effortCandidates(name) {
            if let price = self.firstPartyListPrices[candidate] {
                return self.finite(price.costUSD(tokens))
            }
        }
        return nil
    }

    static func costUSD(
        model: String,
        tokens: DevinLocalUsageReader.Tokens,
        customPricing: CostUsageCustomPricing,
        pricing: CostUsagePricing.ClaudeResolver) -> Double?
    {
        if customPricing.rates(providerID: self.customProviderID, model: model) != nil {
            return self.finite(customPricing.costUSD(
                providerID: self.customProviderID,
                model: model,
                inputTokens: tokens.input,
                outputTokens: tokens.output,
                cacheReadTokens: tokens.cacheRead,
                cacheWriteTokens: tokens.cacheWrite))
        }
        if let cost = self.firstPartyListPriceCost(model: model, tokens: tokens) {
            return cost
        }
        guard let route = self.route(for: model) else { return nil }

        var multiplier = 1.0
        if route.isPriority || route.isFast {
            // A published speed-tier price wins.
            if let cost = self.tierCost(
                providerID: route.providerID,
                modelIDs: route.modelIDs.map { "\($0)-fast" },
                tokens: tokens,
                customPricing: customPricing,
                pricing: pricing)
            {
                return cost
            }
            // Provider-specific by design: OpenAI Priority falls back to its API Fast multiplier (2x unless known
            // otherwise). Anthropic's fast mode has no multiplier safe to assume, so it stays unpriced rather than
            // reading as Standard.
            guard route.providerID == "openai", let model = route.modelIDs.first else { return nil }
            multiplier = CostUsagePricing.codexAPIFastMultiplier(model: model) ?? 2
        }
        return self.tierCost(
            providerID: route.providerID,
            modelIDs: route.modelIDs,
            tokens: tokens,
            customPricing: customPricing,
            pricing: pricing)
            .map { $0 * multiplier }
    }

    private static func tierCost(
        providerID: String,
        modelIDs: [String],
        tokens: DevinLocalUsageReader.Tokens,
        customPricing: CostUsageCustomPricing,
        pricing: CostUsagePricing.ClaudeResolver) -> Double?
    {
        for modelID in modelIDs {
            if customPricing.rates(providerID: providerID, model: modelID) != nil {
                return self.finite(customPricing.costUSD(
                    providerID: providerID,
                    model: modelID,
                    inputTokens: tokens.input,
                    outputTokens: tokens.output,
                    cacheReadTokens: tokens.cacheRead,
                    cacheWriteTokens: tokens.cacheWrite))
            }
            // Devin reports independent token classes: input excludes cache reads and writes.
            if let cost = self.finite(pricing.costUSD(
                model: modelID,
                providerID: providerID,
                inputTokens: tokens.input,
                cacheReadInputTokens: tokens.cacheRead,
                cacheCreationInputTokens: tokens.cacheWrite,
                outputTokens: tokens.output)), cost > 0 || tokens.total == 0
            {
                return cost
            }
        }
        return nil
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }
}
