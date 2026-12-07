import Foundation

extension String {
    /// Same result as `trimmingCharacters(in: .whitespacesAndNewlines)`. When both edge bytes are ASCII and not
    /// whitespace, no edge scalar can be trimmed (UTF-8 lead and continuation bytes are never ASCII), so the
    /// Foundation bridge is skipped. Identifier-like values such as model names take this path on every usage row.
    func trimmingWhitespaceAndNewlinesFast() -> String {
        if StringFastTrim.edgesAreUntrimmable(first: self.utf8.first, last: self.utf8.last) { return self }
        return self.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Substring {
    /// Same result as `trimmingCharacters(in: .whitespacesAndNewlines)`; see the `String` overload.
    func trimmingWhitespaceAndNewlinesFast() -> String {
        if StringFastTrim.edgesAreUntrimmable(first: self.utf8.first, last: self.utf8.last) { return String(self) }
        return self.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private enum StringFastTrim {
    static func edgesAreUntrimmable(first: UInt8?, last: UInt8?) -> Bool {
        guard let first, let last else { return false }
        return first < 0x80 && last < 0x80 && !self.isASCIIWhitespace(first) && !self.isASCIIWhitespace(last)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }
}
