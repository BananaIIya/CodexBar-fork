import Foundation

/// A strict, allocation-light reader for the flat JSON objects the cost store persists with `JSONEncoder`.
///
/// It accepts only a conservative subset of JSON: objects with plain keys, strings, integers, booleans, `null`
/// and arrays of strings. Any other shape (fractions, exponents, nested objects, invalid UTF-8, malformed escapes)
/// makes the reader fail, and callers then fall back to `JSONDecoder`. A successful read therefore always matches
/// what `JSONDecoder` would have produced, while the common case skips Codable's container machinery.
struct CostUsageFastJSONReader {
    enum Value {
        case string(String)
        case integer(Int64)
        case bool(Bool)
        case null
        case stringArray([String])
    }

    private let bytes: UnsafeBufferPointer<UInt8>
    private var index: Int

    private init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
        self.index = 0
    }

    /// Visits each key/value pair of a top-level object. Returns `false` when the payload is outside the
    /// supported subset or `visit` rejects a pair; the caller must then use `JSONDecoder`.
    static func readObject(_ data: Data, visit: (UnsafeBufferPointer<UInt8>, Value) -> Bool) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            let buffer = raw.bindMemory(to: UInt8.self)
            var reader = CostUsageFastJSONReader(bytes: buffer)
            return reader.readObject(visit: visit)
        }
    }

    private mutating func readObject(visit: (UnsafeBufferPointer<UInt8>, Value) -> Bool) -> Bool {
        self.skipWhitespace()
        guard self.consume(0x7B) else { return false } // {
        self.skipWhitespace()
        if self.consume(0x7D) { return self.isAtEndAfterWhitespace() }
        while true {
            self.skipWhitespace()
            guard let key = self.readPlainKey() else { return false }
            self.skipWhitespace()
            guard self.consume(0x3A) else { return false } // :
            self.skipWhitespace()
            guard let value = self.readValue(), visit(key, value) else { return false }
            self.skipWhitespace()
            if self.consume(0x2C) { continue } // ,
            guard self.consume(0x7D) else { return false } // }
            return self.isAtEndAfterWhitespace()
        }
    }

    private mutating func isAtEndAfterWhitespace() -> Bool {
        self.skipWhitespace()
        return self.index == self.bytes.count
    }

    private mutating func skipWhitespace() {
        while self.index < self.bytes.count {
            switch self.bytes[self.index] {
            case 0x20, 0x09, 0x0A, 0x0D: self.index += 1
            default: return
            }
        }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard self.index < self.bytes.count, self.bytes[self.index] == byte else { return false }
        self.index += 1
        return true
    }

    /// Keys written by `JSONEncoder` for Swift property names never need escapes.
    private mutating func readPlainKey() -> UnsafeBufferPointer<UInt8>? {
        guard self.consume(0x22) else { return nil }
        let start = self.index
        while self.index < self.bytes.count {
            let byte = self.bytes[self.index]
            if byte == 0x22 {
                let key = UnsafeBufferPointer(rebasing: self.bytes[start..<self.index])
                self.index += 1
                return key
            }
            if byte == 0x5C || byte < 0x20 || byte >= 0x80 { return nil }
            self.index += 1
        }
        return nil
    }

    private mutating func readValue() -> Value? {
        guard self.index < self.bytes.count else { return nil }
        switch self.bytes[self.index] {
        case 0x22:
            return self.readString().map(Value.string)
        case 0x74:
            return self.readLiteral([0x74, 0x72, 0x75, 0x65]) ? .bool(true) : nil
        case 0x66:
            return self.readLiteral([0x66, 0x61, 0x6C, 0x73, 0x65]) ? .bool(false) : nil
        case 0x6E:
            return self.readLiteral([0x6E, 0x75, 0x6C, 0x6C]) ? .null : nil
        case 0x5B:
            return self.readStringArray().map(Value.stringArray)
        case 0x2D, 0x30...0x39:
            return self.readInteger().map(Value.integer)
        default:
            return nil
        }
    }

    private mutating func readLiteral(_ literal: [UInt8]) -> Bool {
        guard self.bytes.count - self.index >= literal.count else { return false }
        for (offset, byte) in literal.enumerated() where self.bytes[self.index + offset] != byte {
            return false
        }
        self.index += literal.count
        // A literal must end at a structural boundary.
        guard self.index < self.bytes.count else { return true }
        switch self.bytes[self.index] {
        case 0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D: return true
        default: return false
        }
    }

    /// Integers only: `-?(0|[1-9][0-9]*)` that fits in `Int64`. Fractions and exponents are unsupported.
    private mutating func readInteger() -> Int64? {
        var negative = false
        if self.consume(0x2D) { negative = true }
        guard self.index < self.bytes.count else { return nil }
        let first = self.bytes[self.index]
        guard first >= 0x30, first <= 0x39 else { return nil }
        var magnitude: UInt64 = 0
        if first == 0x30 {
            self.index += 1
        } else {
            while self.index < self.bytes.count {
                let byte = self.bytes[self.index]
                guard byte >= 0x30, byte <= 0x39 else { break }
                let (multiplied, overflow1) = magnitude.multipliedReportingOverflow(by: 10)
                let (added, overflow2) = multiplied.addingReportingOverflow(UInt64(byte - 0x30))
                guard !overflow1, !overflow2 else { return nil }
                magnitude = added
                self.index += 1
            }
        }
        if self.index < self.bytes.count {
            switch self.bytes[self.index] {
            case 0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D: break
            default: return nil // ".", "e", "E" or a malformed token.
            }
        }
        if negative {
            guard magnitude <= UInt64(Int64.max) + 1 else { return nil }
            return magnitude == UInt64(Int64.max) + 1 ? Int64.min : -Int64(magnitude)
        }
        guard magnitude <= UInt64(Int64.max) else { return nil }
        return Int64(magnitude)
    }

    private mutating func readStringArray() -> [String]? {
        guard self.consume(0x5B) else { return nil }
        var values: [String] = []
        self.skipWhitespace()
        if self.consume(0x5D) { return values }
        while true {
            self.skipWhitespace()
            guard let value = self.readString() else { return nil }
            values.append(value)
            self.skipWhitespace()
            if self.consume(0x2C) { continue }
            guard self.consume(0x5D) else { return nil }
            return values
        }
    }

    private mutating func readString() -> String? {
        guard self.consume(0x22) else { return nil }
        let start = self.index
        var isASCII = true
        while self.index < self.bytes.count {
            let byte = self.bytes[self.index]
            if byte == 0x22 {
                let slice = UnsafeBufferPointer(rebasing: self.bytes[start..<self.index])
                self.index += 1
                return Self.makeString(slice, isASCII: isASCII)
            }
            if byte == 0x5C {
                self.index = start
                return self.readEscapedString()
            }
            if byte < 0x20 { return nil }
            if byte >= 0x80 { isASCII = false }
            self.index += 1
        }
        return nil
    }

    private static func makeString(_ bytes: UnsafeBufferPointer<UInt8>, isASCII: Bool) -> String? {
        let string = String(decoding: bytes, as: UTF8.self)
        // Decoding repairs invalid UTF-8; JSONDecoder rejects it, so only an exact round trip is accepted.
        if isASCII || string.utf8.elementsEqual(bytes) { return string }
        return nil
    }

    /// Slow path for strings containing escapes, starting just after the opening quote. `JSONEncoder` escapes
    /// every `/`, so paths and routed model names land here; unescaped runs are copied in bulk.
    private mutating func readEscapedString() -> String? {
        var output: [UInt8] = []
        output.reserveCapacity(64)
        var runStart = self.index
        while self.index < self.bytes.count {
            let byte = self.bytes[self.index]
            if byte != 0x22, byte != 0x5C {
                if byte < 0x20 { return nil }
                self.index += 1
                continue
            }
            if runStart < self.index {
                output.append(contentsOf: UnsafeBufferPointer(rebasing: self.bytes[runStart..<self.index]))
            }
            self.index += 1
            if byte == 0x22 {
                return output.withUnsafeBufferPointer { Self.makeString($0, isASCII: false) }
            }
            guard self.index < self.bytes.count else { return nil }
            let escape = self.bytes[self.index]
            self.index += 1
            switch escape {
            case 0x22: output.append(0x22)
            case 0x5C: output.append(0x5C)
            case 0x2F: output.append(0x2F)
            case 0x62: output.append(0x08)
            case 0x66: output.append(0x0C)
            case 0x6E: output.append(0x0A)
            case 0x72: output.append(0x0D)
            case 0x74: output.append(0x09)
            case 0x75:
                guard let scalar = self.readUnicodeEscape() else { return nil }
                Self.appendUTF8(scalar, to: &output)
            default:
                return nil
            }
            runStart = self.index
        }
        return nil
    }

    private static func appendUTF8(_ scalar: Unicode.Scalar, to output: inout [UInt8]) {
        let value = scalar.value
        switch value {
        case 0..<0x80:
            output.append(UInt8(value))
        case 0x80..<0x800:
            output.append(UInt8(0xC0 | (value >> 6)))
            output.append(UInt8(0x80 | (value & 0x3F)))
        case 0x800..<0x10000:
            output.append(UInt8(0xE0 | (value >> 12)))
            output.append(UInt8(0x80 | ((value >> 6) & 0x3F)))
            output.append(UInt8(0x80 | (value & 0x3F)))
        default:
            output.append(UInt8(0xF0 | (value >> 18)))
            output.append(UInt8(0x80 | ((value >> 12) & 0x3F)))
            output.append(UInt8(0x80 | ((value >> 6) & 0x3F)))
            output.append(UInt8(0x80 | (value & 0x3F)))
        }
    }

    /// Reads `XXXX` after `\u`, combining a following `\uXXXX` low surrogate when present.
    /// Unpaired surrogates are rejected so the caller falls back to `JSONDecoder`.
    private mutating func readUnicodeEscape() -> Unicode.Scalar? {
        guard let high = self.readHex4() else { return nil }
        if (0xD800...0xDBFF).contains(high) {
            guard self.bytes.count - self.index >= 6,
                  self.bytes[self.index] == 0x5C,
                  self.bytes[self.index + 1] == 0x75
            else { return nil }
            self.index += 2
            guard let low = self.readHex4(), (0xDC00...0xDFFF).contains(low) else { return nil }
            let value = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
            return Unicode.Scalar(value)
        }
        if (0xDC00...0xDFFF).contains(high) { return nil }
        return Unicode.Scalar(high)
    }

    private mutating func readHex4() -> UInt32? {
        guard self.bytes.count - self.index >= 4 else { return nil }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = self.bytes[self.index]
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
            case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
            default: return nil
            }
            value = value << 4 | digit
            self.index += 1
        }
        return value
    }
}

extension UnsafeBufferPointer<UInt8> {
    func equalsASCII(_ literal: StaticString) -> Bool {
        guard literal.utf8CodeUnitCount == self.count else { return false }
        return literal.withUTF8Buffer { literalBytes in
            for index in 0..<self.count where self[index] != literalBytes[index] {
                return false
            }
            return true
        }
    }
}
