import Foundation
import Testing
@testable import CodexBarCore

struct CostUsageFastPathTests {
    @Test
    func `fast row decoding matches JSONDecoder for encoded rows`() throws {
        let rows = [
            CostUsageScanner.CodexUsageRow(
                day: "2026-01-02", model: "gpt-5.4", turnID: nil, eventIndex: nil,
                input: 10, cached: 2, output: 3),
            CostUsageScanner.CodexUsageRow(
                day: "2026-01-02", model: "openai/gpt-5.4", rawModel: "openai/gpt-5.4 ", turnID: "turn/1",
                eventIndex: 7, timestampUnixMs: 1_767_312_000_123, input: Int(Int32.max), cached: 0,
                output: 9, reasoning: 4, knownCostNanos: Int64.max, unpricedTokens: 0,
                pricingModel: "gpt-5.4", pricingMode: "priority", responseID: "resp_\u{1F600}",
                requestMirrorKeys: ["a\"b", "c\\d", "line\nbreak\ttab", "caf\u{E9}", "cafe\u{301}", ""]),
            CostUsageScanner.CodexUsageRow(
                day: "2026-01-02", model: "\u{212A}elvin", turnID: "", eventIndex: -1,
                timestampUnixMs: -5, input: -1, cached: -2, output: 0, reasoning: 0,
                knownCostNanos: Int64.min, requestMirrorKeys: []),
        ]
        let encoder = JSONEncoder()
        for row in rows {
            let data = try encoder.encode(row)
            let fast = try #require(CostUsageScanner.CodexUsageRow.fastDecoded(from: data))
            let decoded = try JSONDecoder().decode(CostUsageScanner.CodexUsageRow.self, from: data)
            #expect(fast == decoded)
            #expect(Array(fast.model.utf8) == Array(decoded.model.utf8))
            #expect(fast.requestMirrorKeys?.map { Array($0.utf8) } == decoded.requestMirrorKeys?.map { Array($0.utf8) })
        }
    }

    @Test
    func `fast row decoding keeps stored values the synthesized decoder keeps`() throws {
        // The memberwise initializer clamps reasoning; decoding must not.
        let payload = Data(#"""
        { "day" : "2026-01-02", "model":"m\u00e9\ud83d\ude00\/x", "input":1, "cached":0, "output":10,
          "reasoning":50, "rawModel":null, "turnID":null, "requestMirrorKeys":null, "isIncludedInPlan":true }
        """#.utf8)
        let fast = try #require(CostUsageScanner.CodexUsageRow.fastDecoded(from: payload))
        let decoded = try JSONDecoder().decode(CostUsageScanner.CodexUsageRow.self, from: payload)
        #expect(fast == decoded)
        #expect(fast.reasoning == 50)
        #expect(fast.model == "m\u{E9}\u{1F600}/x")
        #expect(fast.isIncludedInPlan == true)
    }

    @Test
    func `payloads outside the fast subset fall back to JSONDecoder`() throws {
        let base = #""day":"2026-01-02","model":"m","input":1,"cached":0,"output":1"#
        let payloads = [
            "{\(base),\"unexpected\":1}",
            "{\(base),\"input\":2}",
            "{\(base),\"reasoning\":1.0}",
            "{\(base),\"reasoning\":1e2}",
            "{\(base),\"reasoning\":01}",
            "{\(base),\"reasoning\":9223372036854775808}",
            "{\(base),\"rawModel\":\"\\ud800\"}",
            "{\(base),\"rawModel\":\"\\x\"}",
            "{\(base),\"rawModel\":{}}",
            "{\(base),\"requestMirrorKeys\":[1]}",
            "{\(base),\"isIncludedInPlan\":truex}",
            "{\(base)} trailing",
            "{\"day\":\"2026-01-02\",\"model\":\"m\",\"input\":1,\"cached\":0}",
            "[\(base)]",
        ]
        for payload in payloads {
            let data = Data(payload.utf8)
            #expect(CostUsageScanner.CodexUsageRow.fastDecoded(from: data) == nil, "\(payload)")
            #expect(CostUsageStore.decodeCodexUsageRow(data, decoder: JSONDecoder())
                == (try? JSONDecoder().decode(CostUsageScanner.CodexUsageRow.self, from: data)))
        }
        var invalidUTF8 = Data(#"{"day":"2026-01-02","model":""#.utf8)
        invalidUTF8.append(contentsOf: [0xC3, 0x28])
        invalidUTF8.append(contentsOf: Data(#"","input":1,"cached":0,"output":1}"#.utf8))
        #expect(CostUsageScanner.CodexUsageRow.fastDecoded(from: invalidUTF8) == nil)
        #expect(CostUsageStore.decodeCodexUsageRow(invalidUTF8, decoder: JSONDecoder())
            == (try? JSONDecoder().decode(CostUsageScanner.CodexUsageRow.self, from: invalidUTF8)))
    }

    @Test
    func `fast trimming matches Foundation trimming`() {
        let samples = [
            "", " ", "\n\t", "gpt-5", " gpt-5", "gpt-5 ", "\tgpt-5\r\n", "a b", "\u{A0}gpt", "gpt\u{A0}",
            "\u{2003}x", "x\u{2029}", "\u{85}x", "x\u{85}", "x\u{301}", "\u{301}x", "\u{E9}", " \u{E9} ",
            "\u{FEFF}x", "\u{1F600}", "openai/gpt-5.4", "\u{212A}",
        ]
        for sample in samples {
            let expected = Array(sample.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
            #expect(Array(sample.trimmingWhitespaceAndNewlinesFast().utf8) == expected, "\(sample.debugDescription)")
            // Slice on scalar boundaries: a leading combining mark would otherwise join the bracket's Character.
            let wrapped = "[\(sample)]"
            let start = wrapped.unicodeScalars.index(after: wrapped.startIndex)
            let end = wrapped.unicodeScalars.index(before: wrapped.endIndex)
            let substring = wrapped[start..<end]
            #expect(Array(substring.utf8) == Array(sample.utf8))
            #expect(Array(substring.trimmingWhitespaceAndNewlinesFast().utf8)
                == Array(substring.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        }
    }

    @Test
    func `memoized resolver pricing keeps canonically equivalent spellings apart`() throws {
        let catalog = try JSONDecoder().decode(ModelsDevCatalog.self, from: Data("""
        {
          "openai": { "id": "openai", "models": {
            "gpt-5.4K": { "id": "gpt-5.4K", "cost": { "input": 3, "output": 9 } }
          } }
        }
        """.utf8))
        let resolver = CostUsagePricing.CodexResolver(catalog: catalog)
        let cutoff = CostUsagePricing.codexGPT56PricingCutoff
        let dates: [Date?] = [nil, cutoff.addingTimeInterval(-1), cutoff, cutoff.addingTimeInterval(1)]
        // U+212A KELVIN SIGN is canonically equivalent to "K", so Swift String keys would collide.
        let models = ["gpt-5.4K", "gpt-5.4\u{212A}", "gpt-5.6-terra", "unknown", "openai/gpt-5.4K", "gpt-5.4"]
        for _ in 0..<2 {
            for model in models {
                for date in dates {
                    let memoized = CostUsagePricing.resolvedCodexPricing(
                        model: model, pricingDate: date, modelsDevCatalog: catalog, modelsDevCacheRoot: nil,
                        pricingResolver: resolver)
                    let uncached = CostUsagePricing.resolvedCodexPricing(
                        model: model, pricingDate: date, modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
                    #expect(memoized?.inputCostPerToken == uncached?.inputCostPerToken, "\(model)")
                    #expect(memoized?.outputCostPerToken == uncached?.outputCostPerToken, "\(model)")
                    #expect(memoized?.thresholdTokens == uncached?.thresholdTokens, "\(model)")
                }
            }
        }
    }
}
