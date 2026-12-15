import Foundation

/// Ordered tag parameter map.
///
/// TyranoScript stores tag parameters in plain JavaScript objects. Several engine features
/// (most notably `TyranoTranslate`'s `tagToString`, which builds dictionary keys) depend on
/// JavaScript property enumeration order: canonical array-index keys first in ascending
/// numeric order, then all other keys in insertion order. `KAGParams` reproduces that order.
public struct KAGParams: Equatable, Codable, Sequence {
    public typealias Element = (key: String, value: String)

    private var order: [String] = []
    private var storage: [String: String] = [:]

    public init() {}

    public init(_ pairs: [(String, String)]) {
        for (key, value) in pairs {
            self[key] = value
        }
    }

    public init(dictionary: [String: String]) {
        for key in dictionary.keys.sorted() {
            self[key] = dictionary[key]
        }
    }

    public subscript(key: String) -> String? {
        get { storage[key] }
        set {
            if let value = newValue {
                if storage[key] == nil {
                    order.append(key)
                }
                storage[key] = value
            } else if storage.removeValue(forKey: key) != nil {
                order.removeAll { $0 == key }
            }
        }
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    public func contains(_ key: String) -> Bool { storage[key] != nil }

    /// Keys in JavaScript `for...in` enumeration order.
    public var keys: [String] {
        // Ordinary KAG attributes already have the right order. Share the array
        // instead of allocating and sorting temporary arrays on every read.
        guard order.contains(where: KAGParams.isArrayIndex) else { return order }
        let indexKeys = order.filter(KAGParams.isArrayIndex).sorted { (UInt64($0) ?? 0) < (UInt64($1) ?? 0) }
        let otherKeys = order.filter { !KAGParams.isArrayIndex($0) }
        return indexKeys + otherKeys
    }

    public var pairs: [Element] {
        keys.map { (key: $0, value: storage[$0] ?? "") }
    }

    public var dictionary: [String: String] { storage }

    /// Most tags only contain literals. Avoid building ordered pairs for these tags.
    var containsEntity: Bool {
        storage.values.contains { value in
            guard let first = value.utf8.first else { return false }
            return first == 0x25 || first == 0x26 // %param or &expression
        }
    }

    public func makeIterator() -> IndexingIterator<[Element]> {
        pairs.makeIterator()
    }

    /// Returns the value, or `defaultValue` when the key is absent (an explicitly empty
    /// value is returned as-is, matching `$.extend(true, defaults, pm)` semantics).
    public func string(_ key: String, default defaultValue: String = "") -> String {
        storage[key] ?? defaultValue
    }

    /// Returns `nil` when the key is absent or empty.
    public func nonEmpty(_ key: String) -> String? {
        guard let value = storage[key], !value.isEmpty else { return nil }
        return value
    }

    public func bool(_ key: String, default defaultValue: Bool) -> Bool {
        guard let value = storage[key] else { return defaultValue }
        return value == "true"
    }

    public func int(_ key: String, default defaultValue: Int) -> Int {
        guard let value = storage[key], let parsed = JSNumber.parseInt(value) else { return defaultValue }
        return parsed
    }

    public func double(_ key: String, default defaultValue: Double) -> Double {
        guard let value = storage[key], let parsed = JSNumber.parseFloat(value) else { return defaultValue }
        return parsed
    }

    /// Returns a copy where keys present in `other` override the receiver (jQuery `$.extend`).
    public func merging(_ other: KAGParams) -> KAGParams {
        var result = self
        for (key, value) in other.pairs {
            result[key] = value
        }
        return result
    }

    public mutating func removeAll() {
        order.removeAll()
        storage.removeAll()
    }

    static func isArrayIndex(_ key: String) -> Bool {
        guard let first = key.utf8.first, (48...57).contains(first), key.utf8.count <= 10 else { return false }
        if first == 48 { return key.utf8.count == 1 }
        guard let value = UInt32(key) else { return false }
        return value != UInt32.max
    }

    public static func == (lhs: KAGParams, rhs: KAGParams) -> Bool {
        lhs.storage == rhs.storage && lhs.keys == rhs.keys
    }

    private enum CodingKeys: String, CodingKey {
        case order
        case storage
    }
}

/// JavaScript number parsing helpers (`parseInt` / `parseFloat` / `Number` semantics).
public enum JSNumber {
    /// `parseInt(str)` with radix auto-detection (`0x` prefix -> hexadecimal).
    public static func parseInt(_ string: String) -> Int? {
        if string.utf8.count <= 15, let number = Int(string) { return number }
        var scalars = Substring(string.trimmingCharacters(in: KAGText.jsWhitespace))
        var sign = 1
        if scalars.hasPrefix("-") {
            sign = -1
            scalars = scalars.dropFirst()
        } else if scalars.hasPrefix("+") {
            scalars = scalars.dropFirst()
        }
        var radix = 10
        if scalars.hasPrefix("0x") || scalars.hasPrefix("0X") {
            radix = 16
            scalars = scalars.dropFirst(2)
        }
        var digits = ""
        for ch in scalars {
            if ch.isASCII, ch.hexDigitValue != nil, (radix == 16 || ch.isNumber) {
                digits.append(ch)
            } else {
                break
            }
        }
        guard !digits.isEmpty, let value = Int(digits.prefix(18), radix: radix) else { return nil }
        return sign * value
    }

    /// `parseFloat(str)`: longest leading decimal literal.
    public static func parseFloat(_ string: String) -> Double? {
        // The common case is an integer coordinate or duration. This length
        // bound keeps the conversion exact, including the fallback for "-0".
        if string.utf8.count <= 15, let number = Int(string), number != 0 || !string.hasPrefix("-") {
            return Double(number)
        }
        let trimmed = string.trimmingCharacters(in: KAGText.jsWhitespace)
        var end = trimmed.startIndex
        var seenDigit = false
        var seenDot = false
        var seenExp = false
        var idx = trimmed.startIndex
        if idx < trimmed.endIndex, trimmed[idx] == "-" || trimmed[idx] == "+" {
            idx = trimmed.index(after: idx)
        }
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if ch.isASCII && ch.isNumber {
                seenDigit = true
                end = trimmed.index(after: idx)
            } else if ch == "." && !seenDot && !seenExp {
                seenDot = true
            } else if (ch == "e" || ch == "E") && seenDigit && !seenExp {
                seenExp = true
                let next = trimmed.index(after: idx)
                if next < trimmed.endIndex, trimmed[next] == "-" || trimmed[next] == "+" {
                    idx = next
                }
            } else {
                break
            }
            idx = trimmed.index(after: idx)
        }
        guard seenDigit else {
            if trimmed.hasPrefix("Infinity") { return .infinity }
            if trimmed.hasPrefix("-Infinity") { return -.infinity }
            return nil
        }
        return Double(trimmed[trimmed.startIndex..<end])
    }

    /// Formats a double the way JavaScript `String(n)` does for common values.
    public static func format(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }
}

/// Text helpers shared by the parser and the config reader.
public enum KAGText {
    /// JavaScript `\s` plus U+FEFF (jQuery `$.trim`).
    public static let jsWhitespace: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(charactersIn: "\u{FEFF}\u{00A0}\u{000B}\u{000C}")
        return set
    }()

    /// jQuery `$.trim`.
    public static func trim(_ string: String) -> String {
        string.trimmingCharacters(in: jsWhitespace)
    }

    /// `$.replaceAll(text, search, replace)` (split/join).
    public static func replaceAll(_ text: String, _ search: String, _ replacement: String) -> String {
        guard !search.isEmpty else { return text }
        return text.components(separatedBy: search).joined(separator: replacement)
    }
}
