import Foundation

/// Account-wide Codex token totals per UTC day, read from `codex app-server` (`account/usage/read`).
/// They cover every surface of the ChatGPT account: this Mac, Codex cloud sessions, and other devices.
public struct CodexAccountDailyTokens: Codable, Sendable, Equatable {
    public struct Bucket: Codable, Sendable, Equatable {
        /// UTC day, `yyyy-MM-dd`.
        public let day: String
        /// Input (including cached) plus output tokens, the same unit as local `totalTokens`.
        public let tokens: Int

        public init(day: String, tokens: Int) {
            self.day = day
            self.tokens = tokens
        }
    }

    public let fetchedAt: Date
    public let buckets: [Bucket]

    public init(fetchedAt: Date, buckets: [Bucket]) {
        self.fetchedAt = fetchedAt
        self.buckets = buckets
    }
}

/// Account tokens that this Mac's session logs do not contain (Codex cloud sessions and other
/// devices), priced at the local gpt-6.2-astra Standard rate.
public struct CodexOffDeviceUsage: Sendable, Equatable {
    public let tokens: Int
    public let costUSD: Double?

    public init(tokens: Int, costUSD: Double?) {
        self.tokens = tokens
        self.costUSD = costUSD
    }

    /// Model whose Standard rate prices off-device tokens.
    static let pricingModel = "gpt-6.2-astra"

    /// Compares account and local tokens per UTC day over the local window of `days` days.
    /// UTC days that start before the local window are skipped, because local data covers them only in part.
    public static func estimate(
        account: CodexAccountDailyTokens,
        local: CostUsageTokenSnapshot,
        days: Int,
        now: Date,
        calendar: Calendar = .current) -> CodexOffDeviceUsage?
    {
        let utc = Self.utcCalendar
        guard let localStart = calendar.date(
            byAdding: .day,
            value: -(max(1, days) - 1),
            to: calendar.startOfDay(for: now))
        else { return nil }
        var firstUTCDay = utc.startOfDay(for: localStart)
        if firstUTCDay < localStart {
            guard let next = utc.date(byAdding: .day, value: 1, to: firstUTCDay) else { return nil }
            firstUTCDay = next
        }
        let firstDay = Self.utcDayKey(firstUTCDay)
        let lastDay = Self.utcDayKey(now)

        // Hourly rows re-bucket local usage onto UTC days; a day without hourly rows uses its local daily total.
        var localByDay: [String: Int] = [:]
        for entry in local.hourly {
            guard let tokens = entry.totalTokens else { continue }
            localByDay[Self.utcDayKey(entry.hour), default: 0] += tokens
        }
        for entry in local.daily where localByDay[entry.date] == nil {
            guard let tokens = entry.totalTokens else { continue }
            localByDay[entry.date] = tokens
        }

        var tokens = 0
        for bucket in account.buckets where bucket.day >= firstDay && bucket.day <= lastDay {
            tokens += max(0, bucket.tokens - (localByDay[bucket.day] ?? 0))
        }
        guard tokens > 0 else { return nil }
        return CodexOffDeviceUsage(
            tokens: tokens,
            costUSD: Self.standardRate(local).map { Double(tokens) * $0 })
    }

    /// Standard-tier dollars per token of local gpt-6.2-astra requests; all models when it has none.
    static func standardRate(_ snapshot: CostUsageTokenSnapshot) -> Double? {
        var model = (cost: 0.0, tokens: 0)
        var all = (cost: 0.0, tokens: 0)
        for entry in snapshot.daily {
            for breakdown in entry.modelBreakdowns ?? [] {
                guard let cost = breakdown.standardCostUSD, let tokens = breakdown.standardTokens, tokens > 0
                else { continue }
                all.cost += cost
                all.tokens += tokens
                if CostUsagePricing.normalizeCodexModel(breakdown.modelName) == Self.pricingModel {
                    model.cost += cost
                    model.tokens += tokens
                }
            }
        }
        let picked = model.tokens > 0 ? model : all
        return picked.tokens > 0 ? picked.cost / Double(picked.tokens) : nil
    }

    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    static func utcDayKey(_ date: Date) -> String {
        let parts = Self.utcCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

extension CostUsageTokenSnapshot {
    /// Adds off-device usage to the history window totals and keeps it visible on its own.
    public func addingOffDeviceUsage(_ usage: CodexOffDeviceUsage) -> CostUsageTokenSnapshot {
        var copy = CostUsageTokenSnapshot(
            sessionTokens: self.sessionTokens,
            sessionCostUSD: self.sessionCostUSD,
            sessionRequests: self.sessionRequests,
            last30DaysTokens: (self.last30DaysTokens ?? 0) + usage.tokens,
            last30DaysCostUSD: usage.costUSD.map { (self.last30DaysCostUSD ?? 0) + $0 } ?? self.last30DaysCostUSD,
            last30DaysRequests: self.last30DaysRequests,
            currencyCode: self.currencyCode,
            historyDays: self.historyDays,
            historyCoverageIsEstablished: self.historyCoverageIsEstablished,
            historyScanIsPartial: self.historyScanIsPartial,
            historyLabel: self.historyLabel,
            meteredCostUSD: self.meteredCostUSD,
            costProvenance: self.costProvenance,
            credentialScopeFingerprint: self.credentialScopeFingerprint,
            daily: self.daily,
            projects: self.projects,
            sessions: self.sessions,
            detailsAreComplete: self.detailsAreComplete,
            hourly: self.hourly,
            quotaSlices: self.quotaSlices,
            updatedAt: self.updatedAt)
        copy.reportingPeriod = self.reportingPeriod
        copy.offDeviceUsage = usage
        return copy
    }
}
