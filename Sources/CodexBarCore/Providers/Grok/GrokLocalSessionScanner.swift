import Foundation

/// One model's share of a local Grok day, from per-turn `usage.json` records.
public struct GrokLocalModelUsage: Sendable, Equatable {
    public let model: String
    public let totalTokens: Int
    public let costUSD: Double?

    public init(model: String, totalTokens: Int, costUSD: Double?) {
        self.model = model
        self.totalTokens = totalTokens
        self.costUSD = costUSD
    }
}

/// One local-calendar day of Grok session-token activity.
public struct GrokLocalDailyBucket: Sendable, Equatable {
    public let date: String
    public let totalTokens: Int
    public let sessionCount: Int
    public let models: [String]
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cacheReadTokens: Int?
    public let cacheCreationTokens: Int?
    public let reasoningTokens: Int?
    /// Grok's own recorded per-turn cost (`costUsdTicks`); a lower bound when `unmeteredTurnCount` is nonzero.
    /// Nil when the day has no recorded cost at all.
    public let costUSD: Double?
    /// Token-bearing turns, or signals-only sessions, without a recorded cost; their tokens count but add no dollars.
    public let unmeteredTurnCount: Int
    public let modelUsage: [GrokLocalModelUsage]

    public init(
        date: String,
        totalTokens: Int,
        sessionCount: Int,
        models: [String],
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cacheReadTokens: Int? = nil,
        cacheCreationTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        costUSD: Double? = nil,
        unmeteredTurnCount: Int = 0,
        modelUsage: [GrokLocalModelUsage] = [])
    {
        self.date = date
        self.totalTokens = totalTokens
        self.sessionCount = sessionCount
        self.models = models
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.reasoningTokens = reasoningTokens
        self.costUSD = costUSD
        self.unmeteredTurnCount = unmeteredTurnCount
        self.modelUsage = modelUsage
    }
}

/// Aggregated stats from local `~/.grok/sessions/<encoded_cwd>/<session_id>/signals.json` files.
/// Used as a local fallback view when the JSON-RPC billing call is unavailable.
public struct GrokLocalSessionSummary: Sendable {
    public let sessionCount: Int
    public let totalTokens: Int
    public let lastSessionAt: Date?
    public let primaryModel: String?
    public let models: [String]
    public let daily: [GrokLocalDailyBucket]
    public let scannedAt: Date

    public init(
        sessionCount: Int,
        totalTokens: Int,
        lastSessionAt: Date?,
        primaryModel: String?,
        models: [String],
        daily: [GrokLocalDailyBucket] = [],
        scannedAt: Date = .init())
    {
        self.sessionCount = sessionCount
        self.totalTokens = totalTokens
        self.lastSessionAt = lastSessionAt
        self.primaryModel = primaryModel
        self.models = models
        self.daily = daily
        self.scannedAt = scannedAt
    }

    /// Local session tokens, plus Grok's own recorded per-turn cost where `usage.json` carries it.
    /// SuperGrok credits are a quota, not dollars; cost comes only from recorded `costUsdTicks`, never list prices.
    public func toCostUsageTokenSnapshot(historyDays: Int) -> CostUsageTokenSnapshot? {
        let entries = self.daily.map { bucket in
            CostUsageDailyReport.Entry(
                date: bucket.date,
                inputTokens: bucket.inputTokens,
                outputTokens: bucket.outputTokens,
                cacheReadTokens: bucket.cacheReadTokens,
                cacheCreationTokens: bucket.cacheCreationTokens,
                reasoningTokens: bucket.reasoningTokens,
                totalTokens: bucket.totalTokens,
                requestCount: bucket.sessionCount,
                costUSD: bucket.costUSD,
                modelsUsed: bucket.models.isEmpty ? nil : bucket.models,
                modelBreakdowns: bucket.modelUsage.isEmpty ? nil : bucket.modelUsage.map {
                    CostUsageDailyReport.ModelBreakdown(
                        modelName: $0.model,
                        costUSD: $0.costUSD,
                        totalTokens: $0.totalTokens)
                },
                unmeteredRequestCount: bucket.unmeteredTurnCount > 0 ? bucket.unmeteredTurnCount : nil)
        }
        guard !entries.isEmpty else { return nil }
        let todayKey = GrokLocalSessionScanner.dayKey(for: self.scannedAt, calendar: .current)
        let today = todayKey.flatMap { key in self.daily.first { $0.date == key } }
        let costs = self.daily.compactMap(\.costUSD)
        let totalCost = costs.isEmpty ? nil : costs.reduce(0, +)
        return CostUsageTokenSnapshot(
            sessionTokens: today?.totalTokens,
            sessionCostUSD: today?.costUSD,
            last30DaysTokens: self.totalTokens,
            last30DaysCostUSD: totalCost,
            historyDays: historyDays,
            historyCoverageIsEstablished: true,
            meteredCostUSD: totalCost,
            costProvenance: totalCost == nil ? .unknown : .vendorMetered,
            daily: entries,
            updatedAt: self.scannedAt)
    }
}

public enum GrokLocalSessionScanner {
    public static let defaultLookbackDays = 30
    /// `costUsdTicks` are 1e-10 USD (verified against xAI list prices in steipete/CodexBar#3345).
    static let costUsdTicksPerDollar = 10_000_000_000.0

    /// Grok's usage refresh awaits this bounded session walk. Sharing the cost-scan queue parked it behind
    /// multi-minute corpus scans, which held the whole refresh (and its Refresh button) open.
    private static let summaryQueue = DispatchQueue(label: "com.steipete.codexbar.grok-local-sessions", qos: .utility)

    /// Walk `~/.grok/sessions/<encoded_cwd>/<session_id>/` and aggregate stats. A session's per-turn
    /// `usage.json` is preferred; sessions without one fall back to the token-only `signals.json`.
    public static func summarize(
        env: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        lookbackDays: Int = defaultLookbackDays,
        now: Date = .init()) -> GrokLocalSessionSummary
    {
        let root = GrokCredentialsStore.grokHomeURL(env: env, fileManager: fileManager)
            .appendingPathComponent("sessions", isDirectory: true)
        let rootEnum = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let lookbackCutoff = calendar.date(byAdding: .day, value: -(max(1, lookbackDays) - 1), to: today) ?? today
        let lookbackEnd = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        var accumulator = Accumulator()

        while let rootEnum, let sessionURL = rootEnum.nextObject() as? URL {
            guard rootEnum.level == 2 else { continue }
            // Session artifacts can be large; only the session's own usage files describe its usage.
            rootEnum.skipDescendants()
            guard (try? sessionURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if let turns = Self.recordedTurns(in: sessionURL, notBefore: lookbackCutoff) {
                accumulator.add(turns: turns, from: lookbackCutoff, to: lookbackEnd, calendar: calendar)
            } else {
                accumulator.addSignals(
                    at: sessionURL.appendingPathComponent("signals.json"),
                    from: lookbackCutoff,
                    to: lookbackEnd,
                    calendar: calendar)
            }
        }
        return accumulator.summary(scannedAt: now)
    }

    public static func summarizeOffMainThread(
        env: [String: String],
        lookbackDays: Int = defaultLookbackDays,
        now: Date = .init()) async throws -> GrokLocalSessionSummary
    {
        try await CostUsageScanExecutor.run(on: self.summaryQueue) { checkCancellation in
            try checkCancellation()
            let summary = Self.summarize(env: env, lookbackDays: lookbackDays, now: now)
            try checkCancellation()
            return summary
        }
    }

    package static func dayKey(for date: Date, calendar: Calendar) -> String? {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }
        return CostUsageLocalDay.key(year: year, month: month, day: day)
    }

    // MARK: - Per-turn usage records

    struct RecordedTurn {
        struct ModelShare {
            let model: String
            let totalTokens: Int
            let costTicks: Int64?
        }

        let endedAt: Date
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheCreationTokens: Int
        let reasoningTokens: Int
        let totalTokens: Int
        let costTicks: Int64?
        let models: [ModelShare]
    }

    private struct UsageFile: Decodable {
        struct Turn: Decodable {
            struct Model: Decodable {
                let totalTokens: Int?
                let costUsdTicks: Int64?
            }

            let endedAt: String?
            let inputTokens: Int?
            let outputTokens: Int?
            let cachedReadTokens: Int?
            let cacheCreationTokens: Int?
            let reasoningTokens: Int?
            let totalTokens: Int?
            let costUsdTicks: Int64?
            let primaryModelId: String?
            let modelUsage: [String: Model]?
        }

        let turns: [Turn]?
    }

    /// Turns from the session's `usage.json`, or nil when the file is absent or unreadable so the
    /// caller can fall back to `signals.json`. A file last written before the window holds no turn in it.
    static func recordedTurns(in sessionURL: URL, notBefore cutoff: Date) -> [RecordedTurn]? {
        let url = sessionURL.appendingPathComponent("usage.json")
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let mtime else { return nil }
        guard mtime >= cutoff else { return [] }
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(UsageFile.self, from: data),
              let turns = file.turns
        else { return nil }
        return turns.compactMap { turn in
            guard let endedAt = turn.endedAt.flatMap(Self.parseTimestamp) else { return nil }
            let total = max(0, turn.totalTokens ?? 0)
            let ticks = turn.costUsdTicks.flatMap { $0 >= 0 ? $0 : nil }
            var models = (turn.modelUsage ?? [:])
                .compactMap { name, usage -> RecordedTurn.ModelShare? in
                    let model = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !model.isEmpty else { return nil }
                    return RecordedTurn.ModelShare(
                        model: model,
                        totalTokens: max(0, usage.totalTokens ?? 0),
                        costTicks: usage.costUsdTicks.flatMap { $0 >= 0 ? $0 : nil })
                }
                .sorted { $0.model < $1.model }
            if models.isEmpty,
               let primary = turn.primaryModelId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !primary.isEmpty
            {
                models = [RecordedTurn.ModelShare(model: primary, totalTokens: total, costTicks: ticks)]
            }
            return RecordedTurn(
                endedAt: endedAt,
                inputTokens: max(0, turn.inputTokens ?? 0),
                outputTokens: max(0, turn.outputTokens ?? 0),
                cacheReadTokens: max(0, turn.cachedReadTokens ?? 0),
                cacheCreationTokens: max(0, turn.cacheCreationTokens ?? 0),
                reasoningTokens: max(0, turn.reasoningTokens ?? 0),
                totalTokens: total,
                costTicks: ticks,
                models: models)
        }
    }

    /// Grok writes `2026-10-20T10:10:04.547412+00:00`; Foundation's ISO 8601 parser accepts at most
    /// millisecond precision on some systems, so longer fractions are trimmed before parsing.
    static func parseTimestamp(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        if let dot = raw.firstIndex(of: ".") {
            let digits = raw[raw.index(after: dot)...].prefix { $0.isNumber }
            if digits.count > 3 {
                let trimmed = raw[..<raw.index(after: dot)] + digits.prefix(3) + raw[digits.endIndex...]
                if let date = fractional.date(from: String(trimmed)) { return date }
            }
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    // MARK: - Aggregation

    private struct DayTotals {
        var tokens = 0
        var sessions = 0
        var modelCounts: [String: Int] = [:]
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheCreation = 0
        var reasoning = 0
        var hasRecordedTurns = false
        var costTicks: Int64?
        var unmeteredTurns = 0
        var modelTokens: [String: Int] = [:]
        var modelTicks: [String: Int64] = [:]
    }

    private struct Accumulator {
        var sessionCount = 0
        var totalTokens = 0
        var lastSessionAt: Date?
        var modelCounts: [String: Int] = [:]
        var days: [String: DayTotals] = [:]

        mutating func add(turns: [RecordedTurn], from start: Date, to end: Date, calendar: Calendar) {
            var sessionDays = Set<String>()
            var sessionModels = Set<String>()
            var sessionDayModels = Set<String>()
            for turn in turns where turn.endedAt >= start && turn.endedAt < end {
                guard let key = GrokLocalSessionScanner.dayKey(for: turn.endedAt, calendar: calendar) else { continue }
                var day = self.days[key, default: DayTotals()]
                day.hasRecordedTurns = true
                day.tokens += turn.totalTokens
                day.input += turn.inputTokens
                day.output += turn.outputTokens
                day.cacheRead += turn.cacheReadTokens
                day.cacheCreation += turn.cacheCreationTokens
                day.reasoning += turn.reasoningTokens
                if let ticks = turn.costTicks {
                    day.costTicks = (day.costTicks ?? 0) &+ ticks
                } else if turn.totalTokens > 0 {
                    day.unmeteredTurns += 1
                }
                for share in turn.models {
                    day.modelTokens[share.model, default: 0] += share.totalTokens
                    if let ticks = share.costTicks {
                        day.modelTicks[share.model, default: 0] &+= ticks
                    }
                    // Like signals, a model counts once per session and day, however many turns used it.
                    if sessionDayModels.insert("\(key)\u{0}\(share.model)").inserted {
                        day.modelCounts[share.model, default: 0] += 1
                    }
                    sessionModels.insert(share.model)
                }
                if sessionDays.insert(key).inserted {
                    day.sessions += 1
                }
                self.days[key] = day
                self.totalTokens += turn.totalTokens
                if turn.endedAt > (self.lastSessionAt ?? .distantPast) {
                    self.lastSessionAt = turn.endedAt
                }
            }
            guard !sessionDays.isEmpty else { return }
            self.sessionCount += 1
            for model in sessionModels {
                self.modelCounts[model, default: 0] += 1
            }
        }

        mutating func addSignals(at url: URL, from start: Date, to end: Date, calendar: Calendar) {
            let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            let mtime = attrs?.contentModificationDate ?? Date.distantPast
            guard mtime >= start, mtime < end else { return }

            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }

            self.sessionCount += 1
            let beforeCompaction = (json["totalTokensBeforeCompaction"] as? Int) ?? 0
            let contextUsed = (json["contextTokensUsed"] as? Int) ?? 0
            let sessionTokens = beforeCompaction + contextUsed
            self.totalTokens += sessionTokens

            if mtime > (self.lastSessionAt ?? Date.distantPast) {
                self.lastSessionAt = mtime
            }

            var sessionModels: [String] = []
            if let primary = (json["primaryModelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !primary.isEmpty
            {
                self.modelCounts[primary, default: 0] += 1
                sessionModels.append(primary)
            }
            if let models = json["modelsUsed"] as? [String] {
                for model in models {
                    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        self.modelCounts[trimmed, default: 0] += 1
                        sessionModels.append(trimmed)
                    }
                }
            }

            if let key = GrokLocalSessionScanner.dayKey(for: mtime, calendar: calendar) {
                var day = self.days[key, default: DayTotals()]
                day.tokens += sessionTokens
                if sessionTokens > 0 {
                    day.unmeteredTurns += 1
                }
                day.sessions += 1
                for model in sessionModels {
                    day.modelCounts[model, default: 0] += 1
                }
                self.days[key] = day
            }
        }

        func summary(scannedAt: Date) -> GrokLocalSessionSummary {
            let sortedModels = self.modelCounts.sorted { $0.value > $1.value }.map(\.key)
            let daily = self.days.keys.sorted().map { key in
                let day = self.days[key] ?? DayTotals()
                let models = day.modelCounts.sorted { $0.value > $1.value }.map(\.key)
                let ticksPerDollar = GrokLocalSessionScanner.costUsdTicksPerDollar
                let modelUsage = day.modelTokens.keys.sorted().map { model in
                    GrokLocalModelUsage(
                        model: model,
                        totalTokens: day.modelTokens[model] ?? 0,
                        costUSD: day.modelTicks[model].map { Double($0) / ticksPerDollar })
                }
                let recorded = day.hasRecordedTurns
                // Recorded cost is a lower bound when some usage has no record (signals-only sessions or turns
                // without `costUsdTicks`); those are counted as unmetered. A recorded day with nothing unmetered
                // costs exactly its recorded total, which is $0 when every turn was zero-token.
                let recordedCost = day.costTicks.map { Double($0) / ticksPerDollar }
                let cost = recordedCost ?? (recorded && day.unmeteredTurns == 0 ? 0 : nil)
                return GrokLocalDailyBucket(
                    date: key,
                    totalTokens: day.tokens,
                    sessionCount: day.sessions,
                    models: models,
                    inputTokens: recorded ? day.input : nil,
                    outputTokens: recorded ? day.output : nil,
                    cacheReadTokens: recorded ? day.cacheRead : nil,
                    cacheCreationTokens: recorded ? day.cacheCreation : nil,
                    reasoningTokens: recorded ? day.reasoning : nil,
                    costUSD: cost,
                    unmeteredTurnCount: day.unmeteredTurns,
                    modelUsage: modelUsage)
            }
            return GrokLocalSessionSummary(
                sessionCount: self.sessionCount,
                totalTokens: self.totalTokens,
                lastSessionAt: self.lastSessionAt,
                primaryModel: sortedModels.first,
                models: sortedModels,
                daily: daily,
                scannedAt: scannedAt)
        }
    }
}
