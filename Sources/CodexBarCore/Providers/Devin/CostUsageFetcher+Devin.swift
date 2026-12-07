import Foundation

extension CostUsageFetcher {
    static func loadDevinLocalSnapshot(
        environment: [String: String],
        now: Date,
        historyDays: Int,
        options: CostUsageScanner.Options) async throws -> CostUsageTokenSnapshot
    {
        let result = try await CostUsageScanExecutor.run { cancellation in
            try DevinLocalUsageReader.read(
                environment: environment,
                now: now,
                historyDays: historyDays,
                calendar: options.calendar,
                customPricing: CostUsageCustomPricing.load(environment: environment),
                pricing: CostUsagePricing.ClaudeResolver(now: now, cacheRoot: options.cacheRoot),
                checkCancellation: cancellation)
        }
        return Self.tokenSnapshot(
            from: result.report,
            now: now,
            historyDays: historyDays,
            calendar: options.calendar,
            historyCoverageIsEstablished: result.isAvailable && result.isComplete,
            historyScanIsPartial: result.isAvailable && !result.isComplete,
            monetaryValuesAreAvailable: result.report.data.contains { $0.costUSD != nil },
            costProvenance: .listPriceEstimate)
    }
}
