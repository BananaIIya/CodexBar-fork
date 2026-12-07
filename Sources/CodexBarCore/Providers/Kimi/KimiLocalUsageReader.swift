import Foundation

/// Reads the current Kimi Code client's per-request ledger. Context/message copies of usage and
/// token-counting measurements are deliberately ignored: only `usage.record` owns billed tokens.
enum KimiLocalUsageReader {
    /// Kimi documents `kimi-for-coding` as K2.8 Preview. It has no first-party token tariff;
    /// use the explicitly disclosed B.AI reference tariff, never another Kimi model's rate.
    /// https://docs-develop.b.ai/llmservice/models/kimi-k2.8-preview/ (2026-11-02, USD / MTok).
    private static let k28ReferenceRates = CostUsageCustomPricing.Rates(
        input: 1, output: 4, cacheRead: 0.25, cacheWrite: 1)

    struct Result {
        let report: CostUsageDailyReport
        let isAvailable: Bool
        let isComplete: Bool
    }

    struct Limits {
        var files = 10000
        var fileBytes = 32 * 1024 * 1024
        var totalBytes = 256 * 1024 * 1024
        var duration: TimeInterval = 10
    }

    private struct Record: Decodable {
        let type: String
        let time: Double?
        let model: String?
        let usageScope: String?
        let usage: Tokens?
    }

    private struct Tokens: Decodable {
        let inputOther: Int
        let output: Int
        let inputCacheRead: Int
        let inputCacheCreation: Int

        var total: Int? {
            let counts = [self.inputOther, self.output, self.inputCacheRead, self.inputCacheCreation]
            guard counts.allSatisfy({ $0 >= 0 }) else { return nil }
            return CheckedSum.integers(counts)
        }
    }

    // swiftlint:disable:next function_parameter_count
    static func read(
        environment: [String: String],
        now: Date,
        historyDays: Int,
        calendar: Calendar,
        customPricing: CostUsageCustomPricing,
        pricing: CostUsagePricing.ClaudeResolver,
        limits: Limits = Limits(),
        checkCancellation: @escaping () throws -> Void = {}) throws -> Result
    {
        let home = environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let codeHome = SettingsValue.cleaned(environment[KimiSettingsReader.codeHomeEnvironmentKey])
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".kimi-code", isDirectory: true)
        let root = codeHome.appendingPathComponent("sessions", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var complete = true
        guard root.resolvingSymlinksInPath().standardizedFileURL == root.standardizedFileURL,
              let enumerator = FileManager.default.enumerator(
                  at: root,
                  includingPropertiesForKeys: Array(keys),
                  options: [.skipsHiddenFiles],
                  errorHandler: { _, _ in complete = false; return true })
        else { return Result(report: .init(data: [], summary: nil), isAvailable: false, isComplete: false) }

        let since = calendar.date(
            byAdding: .day, value: -(max(1, historyDays) - 1), to: calendar.startOfDay(for: now)) ?? now
        let started = ProcessInfo.processInfo.systemUptime
        let decoder = JSONDecoder()
        var files = 0
        var bytes = 0
        var entries: [CostUsageDailyReport.Entry] = []
        for case let url as URL in enumerator {
            try checkCancellation()
            guard ProcessInfo.processInfo.systemUptime - started < limits.duration else {
                complete = false
                break
            }
            guard let values = try? url.resourceValues(forKeys: keys) else {
                complete = false
                continue
            }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                complete = false
                continue
            }
            guard url.lastPathComponent == "wire.jsonl", values.isRegularFile == true else { continue }
            files += 1
            let size = values.fileSize ?? limits.fileBytes + 1
            guard files <= limits.files, size <= limits.totalBytes - bytes else {
                complete = false
                break
            }
            guard size <= limits.fileBytes else { complete = false; continue }
            bytes += size
            do {
                try CostUsageJsonl.scan(
                    fileURL: url,
                    maxLineBytes: 64 * 1024,
                    prefixBytes: 64 * 1024,
                    maxBytesToRead: Int64(size),
                    checkCancellation: checkCancellation)
                { line in
                    // Prompts/tool output can be huge. They are not accounting evidence.
                    guard line.bytes.range(of: Data("\"usage.record\"".utf8)) != nil else { return }
                    guard !line.wasTruncated, let record = try? decoder.decode(Record.self, from: line.bytes) else {
                        complete = false
                        return
                    }
                    guard record.type == "usage.record", record.usageScope == "turn" else { return }
                    // The client can also run third-party models. Their records do not belong to Kimi.
                    guard let model = record.model.flatMap(Self.kimiModel) else { return }
                    guard let timestamp = record.time, timestamp.isFinite,
                          let tokens = record.usage, let total = tokens.total
                    else {
                        complete = false
                        return
                    }
                    let date = Date(timeIntervalSince1970: timestamp / 1000)
                    guard date >= since, date <= now, total > 0 else { return }
                    entries.append(Self.entry(
                        model: model,
                        tokens: tokens,
                        total: total,
                        date: date,
                        calendar: calendar,
                        customPricing: customPricing,
                        pricing: pricing))
                }
                let after = try? url.resourceValues(forKeys: [.fileSizeKey])
                if after?.fileSize != size { complete = false }
            } catch {
                try checkCancellation()
                complete = false
            }
        }
        return Result(
            report: .merged([.init(data: entries, summary: nil)], calendar: calendar),
            isAvailable: files > 0,
            isComplete: complete)
    }

    private static func kimiModel(_ raw: String) -> String? {
        let model = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["kimi-code/", "kimi-for-coding/"] where model.hasPrefix(prefix) {
            let bare = String(model.dropFirst(prefix.count))
            return bare.isEmpty || bare.contains("/") ? nil : bare
        }
        guard !model.contains("/"), model.hasPrefix("kimi-") || model == "k3" || model.hasPrefix("k3-")
        else { return nil }
        return model
    }

    // swiftlint:disable:next function_parameter_count
    private static func entry(
        model: String,
        tokens: Tokens,
        total: Int,
        date: Date,
        calendar: Calendar,
        customPricing: CostUsageCustomPricing,
        pricing: CostUsagePricing.ClaudeResolver) -> CostUsageDailyReport.Entry
    {
        let providerID = "kimi-for-coding"
        let cost: Double?
        if customPricing.rates(providerID: providerID, model: model) != nil {
            cost = customPricing.costUSD(
                providerID: providerID,
                model: model,
                inputTokens: tokens.inputOther,
                outputTokens: tokens.output,
                cacheReadTokens: tokens.inputCacheRead,
                cacheWriteTokens: tokens.inputCacheCreation)
        } else {
            let estimate = pricing.costUSD(
                model: model,
                providerID: providerID,
                inputTokens: tokens.inputOther,
                cacheReadInputTokens: tokens.inputCacheRead,
                cacheCreationInputTokens: tokens.inputCacheCreation,
                outputTokens: tokens.output)
            // Catalogs often list subscription-included models at $0. That is not a token price.
            if let estimate, estimate > 0, estimate.isFinite {
                cost = estimate
            } else if model == "kimi-for-coding" || model == "kimi-k2.8-preview" {
                cost = CostUsageCustomPricing.costUSD(
                    rates: Self.k28ReferenceRates,
                    inputTokens: tokens.inputOther,
                    outputTokens: tokens.output,
                    cacheReadTokens: tokens.inputCacheRead,
                    cacheWriteTokens: tokens.inputCacheCreation)
            } else {
                cost = nil
            }
        }
        let input = total - tokens.output
        return .init(
            date: CostUsageLocalDay.key(from: date, calendar: calendar),
            inputTokens: input,
            outputTokens: tokens.output,
            cacheReadTokens: tokens.inputCacheRead,
            cacheCreationTokens: tokens.inputCacheCreation,
            totalTokens: total,
            requestCount: 1,
            costUSD: cost,
            modelsUsed: [model],
            modelBreakdowns: [.init(
                modelName: model,
                costUSD: cost,
                totalTokens: total,
                requestCount: 1,
                inputTokens: input,
                outputTokens: tokens.output,
                cacheReadTokens: tokens.inputCacheRead,
                cacheCreationTokens: tokens.inputCacheCreation)],
            unpricedRequestCount: cost == nil ? 1 : 0,
            estimatedRequestCount: cost == nil ? 0 : 1)
    }
}
