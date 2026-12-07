import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct OverviewCardSpendTotalTests {
    private static let now = Date(timeIntervalSince1970: 1_787_011_200)

    private static func snapshot(cost: Double?, tokens: Int?) -> CostUsageTokenSnapshot {
        CostUsageTokenSnapshot(
            sessionTokens: nil,
            sessionCostUSD: nil,
            last30DaysTokens: tokens,
            last30DaysCostUSD: cost,
            daily: [],
            updatedAt: self.now)
    }

    @Test
    func `total adds every card's history cost`() throws {
        try CodexBarLocalizationOverride.$appLanguage.withValue("en") {
            let total = try #require(OverviewCardSpendTotal(
                snapshots: [
                    Self.snapshot(cost: 3066.83, tokens: 4_700_000_000),
                    Self.snapshot(cost: 1629.98, tokens: 2_000_000_000),
                    Self.snapshot(cost: 875.86, tokens: 1_900_000_000),
                    Self.snapshot(cost: nil, tokens: 1_000_000),
                    Self.snapshot(cost: 50.71, tokens: nil),
                ],
                preferredCurrencyCode: "auto"))
            #expect(total.costText == "$5,623.38")
            #expect(total.tokenText == "8.6B tokens")
        }
    }

    @Test
    func `no card cost leaves no total`() {
        #expect(OverviewCardSpendTotal(
            snapshots: [Self.snapshot(cost: nil, tokens: 10)],
            preferredCurrencyCode: "auto") == nil)
    }

    @Test
    func `mythos 5.2 is priced like fable 5.2`() {
        let catalog = ModelsDevCatalog(providers: [
            "anthropic": .init(id: "anthropic", name: "Anthropic", models: ["claude-fable-5-2": .init(
                id: "claude-fable-5-2",
                name: nil,
                cost: .init(input: 8, output: 40, cacheRead: 0.2, cacheWrite: 10),
                limit: nil)]),
        ])
        let resolver = CostUsagePricing.ClaudeResolver(catalog: catalog)
        func cost(_ model: String) -> Double? {
            resolver.costUSD(
                model: model,
                inputTokens: 1000,
                cacheReadInputTokens: 50000,
                cacheCreationInputTokens: 2000,
                outputTokens: 3000)
        }
        let fable = cost("claude-fable-5-2")
        #expect(fable != nil)
        #expect(cost("claude-mythos-5-2") == fable)
    }
}
