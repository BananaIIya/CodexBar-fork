#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// User overlay for list-price estimates. Values are USD per million tokens.
/// Exact key match only; `0` is free; a missing field stays unknown and is not
/// filled from models.dev or bundled tables.
public struct CostUsageCustomPricing: Sendable, Equatable {
    public struct Rates: Sendable, Equatable {
        public var input: Double?
        public var output: Double?
        public var cacheRead: Double?
        public var cacheWrite: Double?

        public init(input: Double? = nil, output: Double? = nil, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite
        }

        public var hasAnyRate: Bool {
            self.input != nil || self.output != nil || self.cacheRead != nil || self.cacheWrite != nil
        }
    }

    public let entries: [String: Rates]
    public let fingerprint: String

    public init(entries: [String: Rates], fingerprint: String) {
        self.entries = entries
        self.fingerprint = fingerprint
    }

    public static let empty = CostUsageCustomPricing(entries: [:], fingerprint: "none")

    public static let fileName = "custom-pricing.json"

    public static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        AppGroupSupport.localFallbackDirectory(fileManager: fileManager)
            .appendingPathComponent(self.fileName, isDirectory: false)
    }

    public static func load(
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment) -> CostUsageCustomPricing
    {
        if fileURL == nil,
           TestProcessSafety.isRunning || TestProcessSafety.isRunningUnderTests(environment: environment)
        {
            return .empty
        }
        let url = fileURL ?? self.defaultFileURL(fileManager: fileManager)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url)
        else { return .empty }
        return self.parse(data)
    }

    public static func parse(_ data: Data) -> CostUsageCustomPricing {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .empty
        }
        var entries: [String: Rates] = [:]
        for (rawKey, rawValue) in object {
            let key = self.normalizeKey(rawKey)
            guard !key.isEmpty, let rates = self.rates(from: rawValue) else { continue }
            entries[key] = rates
        }
        let fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return CostUsageCustomPricing(entries: entries, fingerprint: fingerprint)
    }

    public func rates(providerID: String? = nil, model: String) -> Rates? {
        // Most installs have no overlay; report builds ask once per usage row.
        guard !self.entries.isEmpty else { return nil }
        let modelKey = Self.normalizeKey(model)
        guard !modelKey.isEmpty else { return nil }
        if let exact = self.entries[modelKey] {
            return exact
        }
        if let providerID {
            let combined = Self.normalizeKey("\(providerID)/\(model)")
            if let match = self.entries[combined] {
                return match
            }
        }
        return nil
    }

    public func costUSD(
        providerID: String? = nil,
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0) -> Double?
    {
        guard let rates = self.rates(providerID: providerID, model: model) else { return nil }
        return Self.costUSD(
            rates: rates,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens)
    }

    func estimatedCodexCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        cacheWriteInputTokens: Int) -> Double?
    {
        let cached = max(0, cachedInputTokens)
        let written = max(0, cacheWriteInputTokens)
        let uncachedInput = max(0, inputTokens - cached - written)
        return self.costUSD(
            providerID: CostUsagePricing.codexModelsDevProviderID,
            model: model,
            inputTokens: uncachedInput,
            outputTokens: outputTokens,
            cacheReadTokens: cached,
            cacheWriteTokens: written)
    }

    static func costUSD(
        rates: Rates,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int) -> Double?
    {
        var total = 0.0
        if inputTokens > 0 {
            guard let rate = rates.input else { return nil }
            total += Double(inputTokens) * Self.perToken(rate)
        }
        if outputTokens > 0 {
            guard let rate = rates.output else { return nil }
            total += Double(outputTokens) * Self.perToken(rate)
        }
        if cacheReadTokens > 0 {
            guard let rate = rates.cacheRead else { return nil }
            total += Double(cacheReadTokens) * Self.perToken(rate)
        }
        if cacheWriteTokens > 0 {
            guard let rate = rates.cacheWrite else { return nil }
            total += Double(cacheWriteTokens) * Self.perToken(rate)
        }
        return total
    }

    public static func perToken(_ perMillion: Double) -> Double {
        perMillion / 1_000_000
    }

    static func normalizeKey(_ raw: String) -> String {
        if Self.isNormalizedASCIIKey(raw) { return raw }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// ASCII keys without uppercase letters or edge whitespace are already normalized. Any non-ASCII byte
    /// (including Unicode whitespace such as U+00A0) takes the Foundation path.
    private static func isNormalizedASCIIKey(_ raw: String) -> Bool {
        var utf8 = raw.utf8.makeIterator()
        guard var previous = utf8.next() else { return true }
        if Self.isASCIIWhitespace(previous) { return false }
        repeat {
            if previous >= 0x80 || (previous >= 0x41 && previous <= 0x5A) { return false }
            guard let next = utf8.next() else { break }
            previous = next
        } while true
        return !Self.isASCIIWhitespace(previous)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func rates(from value: Any) -> Rates? {
        guard let object = value as? [String: Any] else { return nil }
        let rates = Rates(
            input: self.rate(object["input"]),
            output: self.rate(object["output"]),
            cacheRead: self.rate(object["cacheRead"]) ?? self.rate(object["cache_read"]),
            cacheWrite: self.rate(object["cacheWrite"])
                ?? self.rate(object["cache_write"])
                ?? self.rate(object["cacheCreation"])
                ?? self.rate(object["cache_creation"]))
        return rates.hasAnyRate ? rates : nil
    }

    /// `0` is a valid free rate. Non-finite and negative values are unknown.
    private static func rate(_ value: Any?) -> Double? {
        guard let value else { return nil }
        let number: Double
        if let parsed = value as? Double {
            number = parsed
        } else if let parsed = value as? Int {
            number = Double(parsed)
        } else if let parsed = value as? NSNumber {
            number = parsed.doubleValue
        } else {
            return nil
        }
        guard number.isFinite, number >= 0 else { return nil }
        return number
    }
}

/// Process-wide memo for the custom-pricing overlay. Report builds resolve the overlay once per projection, and
/// an uncached load copies the environment, creates the Application Support directory and reads the file. The
/// memo revalidates against the file's device, inode, size and modification time on every call, so edits apply
/// to the next report exactly as before.
final class CostUsageCustomPricingOverlayCache: @unchecked Sendable {
    static let shared = CostUsageCustomPricingOverlayCache()

    private struct Stamp: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
    }

    private struct Entry {
        let stamp: Stamp?
        let value: CostUsageCustomPricing
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var defaultURL: URL?

    func overlay(fileURL: URL?) -> CostUsageCustomPricing {
        let url: URL
        if let fileURL {
            url = fileURL
        } else {
            // Matches `CostUsageCustomPricing.load(fileURL: nil)`: test runners never read the user's overlay.
            if TestProcessSafety.isRunning { return .empty }
            url = self.resolvedDefaultURL()
        }
        let path = url.path
        let stamp = Self.stamp(atPath: path)
        self.lock.lock()
        if let entry = self.entries[path], entry.stamp == stamp {
            self.lock.unlock()
            return entry.value
        }
        self.lock.unlock()
        let value = stamp == nil ? .empty : CostUsageCustomPricing.load(fileURL: url)
        self.lock.lock()
        self.entries[path] = Entry(stamp: stamp, value: value)
        self.lock.unlock()
        return value
    }

    private func resolvedDefaultURL() -> URL {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let defaultURL { return defaultURL }
        let resolved = CostUsageCustomPricing.defaultFileURL()
        self.defaultURL = resolved
        return resolved
    }

    private static func stamp(atPath path: String) -> Stamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        return Stamp(
            device: UInt64(truncatingIfNeeded: info.st_dev),
            inode: UInt64(truncatingIfNeeded: info.st_ino),
            size: Int64(info.st_size),
            modifiedSeconds: Int64(modified.tv_sec),
            modifiedNanoseconds: Int64(modified.tv_nsec))
    }
}
