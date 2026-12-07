import Foundation

extension CostUsageScanner.CodexUsageRow {
    /// Decodes a persisted row the way the synthesized `Decodable` conformance does, without Codable containers.
    /// Returns `nil` for anything outside the strict subset (unknown or duplicate keys, wrong types, unusual
    /// numbers or strings); callers then use `JSONDecoder`, so the decoded value is always identical.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func fastDecoded(from payload: Data) -> Self? {
        var day: String?
        var model: String?
        var rawModel: String?
        var turnID: String?
        var eventIndex: Int?
        var timestampUnixMs: Int64?
        var input: Int?
        var cached: Int?
        var output: Int?
        var reasoning: Int?
        var responseID: String?
        var requestMirrorKeys: [String]?
        var knownCostNanos: Int64?
        var unpricedTokens: Int?
        var pricingModel: String?
        var pricingMode: String?
        var isIncludedInPlan: Bool?
        var seen: UInt32 = 0

        func optionalString(_ value: CostUsageFastJSONReader.Value) -> (ok: Bool, value: String?) {
            switch value {
            case let .string(string): (true, string)
            case .null: (true, nil)
            default: (false, nil)
            }
        }

        func optionalInteger(_ value: CostUsageFastJSONReader.Value) -> (ok: Bool, value: Int64?) {
            switch value {
            case let .integer(integer): (true, integer)
            case .null: (true, nil)
            default: (false, nil)
            }
        }

        let accepted = CostUsageFastJSONReader.readObject(payload) { key, value in
            let bit: UInt32
            switch key.count {
            case 3:
                if key.equalsASCII("day") {
                    bit = 1 << 0
                    guard case let .string(string) = value else { return false }
                    day = string
                } else {
                    return false
                }
            case 5:
                if key.equalsASCII("model") {
                    bit = 1 << 1
                    guard case let .string(string) = value else { return false }
                    model = string
                } else if key.equalsASCII("input") {
                    bit = 1 << 6
                    guard case let .integer(integer) = value else { return false }
                    input = Int(integer)
                } else {
                    return false
                }
            case 6:
                if key.equalsASCII("turnID") {
                    bit = 1 << 3
                    let parsed = optionalString(value)
                    guard parsed.ok else { return false }
                    turnID = parsed.value
                } else if key.equalsASCII("cached") {
                    bit = 1 << 7
                    guard case let .integer(integer) = value else { return false }
                    cached = Int(integer)
                } else if key.equalsASCII("output") {
                    bit = 1 << 8
                    guard case let .integer(integer) = value else { return false }
                    output = Int(integer)
                } else {
                    return false
                }
            case 8:
                guard key.equalsASCII("rawModel") else { return false }
                bit = 1 << 2
                let parsed = optionalString(value)
                guard parsed.ok else { return false }
                rawModel = parsed.value
            case 9:
                guard key.equalsASCII("reasoning") else { return false }
                bit = 1 << 9
                let parsed = optionalInteger(value)
                guard parsed.ok else { return false }
                reasoning = parsed.value.map { Int($0) }
            case 10:
                if key.equalsASCII("eventIndex") {
                    bit = 1 << 4
                    let parsed = optionalInteger(value)
                    guard parsed.ok else { return false }
                    eventIndex = parsed.value.map { Int($0) }
                } else if key.equalsASCII("responseID") {
                    bit = 1 << 10
                    let parsed = optionalString(value)
                    guard parsed.ok else { return false }
                    responseID = parsed.value
                } else {
                    return false
                }
            case 11:
                guard key.equalsASCII("pricingMode") else { return false }
                bit = 1 << 15
                let parsed = optionalString(value)
                guard parsed.ok else { return false }
                pricingMode = parsed.value
            case 12:
                guard key.equalsASCII("pricingModel") else { return false }
                bit = 1 << 14
                let parsed = optionalString(value)
                guard parsed.ok else { return false }
                pricingModel = parsed.value
            case 14:
                if key.equalsASCII("knownCostNanos") {
                    bit = 1 << 12
                    let parsed = optionalInteger(value)
                    guard parsed.ok else { return false }
                    knownCostNanos = parsed.value
                } else if key.equalsASCII("unpricedTokens") {
                    bit = 1 << 13
                    let parsed = optionalInteger(value)
                    guard parsed.ok else { return false }
                    unpricedTokens = parsed.value.map { Int($0) }
                } else {
                    return false
                }
            case 15:
                guard key.equalsASCII("timestampUnixMs") else { return false }
                bit = 1 << 5
                let parsed = optionalInteger(value)
                guard parsed.ok else { return false }
                timestampUnixMs = parsed.value
            case 16:
                guard key.equalsASCII("isIncludedInPlan") else { return false }
                bit = 1 << 16
                switch value {
                case let .bool(flag): isIncludedInPlan = flag
                case .null: isIncludedInPlan = nil
                default: return false
                }
            case 17:
                guard key.equalsASCII("requestMirrorKeys") else { return false }
                bit = 1 << 11
                switch value {
                case let .stringArray(keys): requestMirrorKeys = keys
                case .null: requestMirrorKeys = nil
                default: return false
                }
            default:
                return false
            }
            // Duplicate keys take Foundation's path.
            guard seen & bit == 0 else { return false }
            seen |= bit
            return true
        }
        guard accepted, let day, let model, let input, let cached, let output else { return nil }
        return Self(
            decodedDay: day,
            model: model,
            rawModel: rawModel,
            turnID: turnID,
            eventIndex: eventIndex,
            timestampUnixMs: timestampUnixMs,
            input: input,
            cached: cached,
            output: output,
            reasoning: reasoning,
            responseID: responseID,
            requestMirrorKeys: requestMirrorKeys,
            knownCostNanos: knownCostNanos,
            unpricedTokens: unpricedTokens,
            pricingModel: pricingModel,
            pricingMode: pricingMode,
            isIncludedInPlan: isIncludedInPlan)
    }

    /// Assigns decoded storage verbatim, matching synthesized `init(from:)` (no reasoning clamp).
    private init(
        decodedDay day: String,
        model: String,
        rawModel: String?,
        turnID: String?,
        eventIndex: Int?,
        timestampUnixMs: Int64?,
        input: Int,
        cached: Int,
        output: Int,
        reasoning: Int?,
        responseID: String?,
        requestMirrorKeys: [String]?,
        knownCostNanos: Int64?,
        unpricedTokens: Int?,
        pricingModel: String?,
        pricingMode: String?,
        isIncludedInPlan: Bool?)
    {
        self.day = day
        self.model = model
        self.rawModel = rawModel
        self.turnID = turnID
        self.eventIndex = eventIndex
        self.timestampUnixMs = timestampUnixMs
        self.input = input
        self.cached = cached
        self.output = output
        self.reasoning = reasoning
        self.responseID = responseID
        self.requestMirrorKeys = requestMirrorKeys
        self.knownCostNanos = knownCostNanos
        self.unpricedTokens = unpricedTokens
        self.pricingModel = pricingModel
        self.pricingMode = pricingMode
        self.isIncludedInPlan = isIncludedInPlan
    }
}
