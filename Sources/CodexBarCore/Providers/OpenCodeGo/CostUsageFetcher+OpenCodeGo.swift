import Foundation

extension CostUsageFetcher {
    /// Reuses the app's device-local OpenCode Go reader and recorded-cost projection. OpenCode 2.x records `cost: 0`
    /// for Go turns, so those turns' tokens are priced instead of reporting $0.
    static func loadOpenCodeGoLocalSnapshot(
        environment: [String: String],
        now: Date,
        historyDays: Int,
        options: CostUsageScanner.Options) async throws -> CostUsageTokenSnapshot
    {
        let home = environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let calendar = options.calendar
        let cacheRoot = options.cacheRoot
        return try await CostUsageScanExecutor.run { _ in
            let pricing = OpenCodeGoLocalUsageReader.TokenPricing.live(
                environment: environment, now: now, cacheRoot: cacheRoot)
            let usage = try OpenCodeGoLocalUsageReader(homeDirectory: home).fetch(
                now: now, historyDays: historyDays, calendar: calendar, pricing: pricing)
            return usage.toCostUsageTokenSnapshot(historyDays: historyDays, calendar: calendar)
        }
    }
}
