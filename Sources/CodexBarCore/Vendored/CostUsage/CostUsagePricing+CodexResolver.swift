import Foundation

extension CostUsagePricing {
    /// One synchronous report collection owns one immutable catalog and bounded exact-input memos.
    /// Dates, token thresholds, custom overlays and priority multipliers stay in the scalar pricing path.
    final class CodexResolver {
        static let memoEntryLimit = 1024
        static let memoKeyByteLimit = 512

        private struct LookupResult {
            let value: ModelsDevPricingLookup?
        }

        /// Everything `resolvedCodexPricing` derives from a model, except the date comparison. Current pricing is
        /// filled on first use so a historical-only model never consults the catalog, exactly as before.
        private struct PricingEntry {
            let normalizedModel: String
            let historical: (cutoff: Date, pricing: CodexPricing)?
            var current: CodexPricing??
        }

        private let catalog: ModelsDevCatalog
        // Swift String equality folds canonically equivalent spellings; keep serialized model bytes exact.
        private var normalizedModels: [[UInt8]: String] = [:]
        private var lookups: [[UInt8]: LookupResult] = [:]
        // ASCII strings compare byte for byte, so they can key a String dictionary without allocating; any other
        // spelling keeps the exact byte key.
        private var asciiPricingEntries: [String: PricingEntry] = [:]
        private var bytePricingEntries: [[UInt8]: PricingEntry] = [:]

        #if DEBUG
        var memoizedKeyByteCountForTesting: Int {
            self.normalizedModels.keys.reduce(0) { $0 + $1.count }
                + self.lookups.keys.reduce(0) { $0 + $1.count }
                + self.asciiPricingEntries.keys.reduce(0) { $0 + $1.utf8.count }
                + self.bytePricingEntries.keys.reduce(0) { $0 + $1.count }
        }
        #endif

        init(catalog: ModelsDevCatalog) {
            self.catalog = catalog
        }

        func normalize(_ model: String) -> String {
            let key = Self.memoKey(model)
            if let key, let value = self.normalizedModels[key] { return value }
            let value = CostUsagePricing.normalizeCodexModel(model)
            if let key, self.normalizedModels.count < Self.memoEntryLimit {
                self.normalizedModels[key] = value
            }
            return value
        }

        func lookup(_ model: String) -> ModelsDevPricingLookup? {
            let key = Self.memoKey(model)
            if let key, let result = self.lookups[key] { return result.value }
            let value = CostUsagePricing.codexModelsDevLookup(model: model, catalog: self.catalog, cacheRoot: nil)
            if let key, self.lookups.count < Self.memoEntryLimit {
                self.lookups[key] = LookupResult(value: value)
            }
            return value
        }

        /// Same result as `resolvedCodexPricing(model:pricingDate:...)` with this resolver. Every usage row is
        /// priced several times per report build, so the per-model work is done once.
        func resolvedPricing(model: String, pricingDate: Date?) -> CodexPricing? {
            let isASCII = model.utf8.count <= Self.memoKeyByteLimit && model.utf8.allSatisfy { $0 < 0x80 }
            let byteKey = isASCII ? nil : Self.memoKey(model)
            let cached = isASCII ? self.asciiPricingEntries[model] : byteKey.flatMap { self.bytePricingEntries[$0] }
            var entry = cached ?? self.makePricingEntry(model)
            var changed = cached == nil
            defer {
                if changed { self.storePricingEntry(entry, model: model, isASCII: isASCII, byteKey: byteKey) }
            }
            guard entry.normalizedModel != CostUsagePricing.codexUnattributedModel else { return nil }
            if let pricingDate, let historical = entry.historical, pricingDate < historical.cutoff {
                return historical.pricing
            }
            if case let .some(current) = entry.current { return current }
            let current = CostUsagePricing.currentCodexPricing(
                key: entry.normalizedModel,
                modelsDevLookup: self.lookup(model))
            entry.current = .some(current)
            changed = true
            return current
        }

        private func makePricingEntry(_ model: String) -> PricingEntry {
            let normalized = self.normalize(model)
            return PricingEntry(
                normalizedModel: normalized,
                historical: CostUsagePricing.historicalCodexPricing(forNormalizedModel: normalized),
                current: nil)
        }

        private func storePricingEntry(_ entry: PricingEntry, model: String, isASCII: Bool, byteKey: [UInt8]?) {
            let count = self.asciiPricingEntries.count + self.bytePricingEntries.count
            if isASCII {
                guard count < Self.memoEntryLimit || self.asciiPricingEntries[model] != nil else { return }
                self.asciiPricingEntries[model] = entry
            } else if let byteKey {
                guard count < Self.memoEntryLimit || self.bytePricingEntries[byteKey] != nil else { return }
                self.bytePricingEntries[byteKey] = entry
            }
        }

        private static func memoKey(_ model: String) -> [UInt8]? {
            // Count before allocating: transcript-controlled identifiers can be much larger than real model IDs.
            guard model.utf8.count <= self.memoKeyByteLimit else { return nil }
            return Array(model.utf8)
        }
    }

    #if DEBUG
    @TaskLocal static var codexPricingWorkRecorder: CodexPricingWorkRecorder?

    final class CodexPricingWorkRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var lookups = 0

        var catalogLookups: Int {
            self.lock.withLock { self.lookups }
        }

        func recordCatalogLookup() {
            self.lock.withLock { self.lookups += 1 }
        }
    }
    #endif
}
