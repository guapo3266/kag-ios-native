import Foundation

/// `data/system/Config.tjs` reader (port of `kag.parser.js` `compileConfig`).
///
/// Only lines starting with `;` are settings. `//` starts a trailing comment, every `;` and
/// `"` is removed and the line is split on `=`. Values are kept as strings exactly like the
/// JavaScript engine; typed accessors apply `parseInt` / boolean semantics.
public struct TJSConfig: Equatable, Codable {
    public private(set) var values: [String: String]

    public init(values: [String: String] = [:]) {
        self.values = values
    }

    public static func parse(_ text: String) -> TJSConfig {
        var values: [String: String] = [:]
        for raw in text.components(separatedBy: "\n") {
            var line = KAGText.trim(raw)
            guard !line.isEmpty, line.hasPrefix(";") else { continue }
            let commentSplit = line.components(separatedBy: "//")
            if commentSplit.count > 1 {
                line = KAGText.trim(commentSplit[0])
            }
            line = KAGText.replaceAll(line, ";", "")
            line = KAGText.replaceAll(line, "\"", "")
            let pieces = line.components(separatedBy: "=")
            let key = KAGText.trim(pieces[0])
            let value = pieces.count > 1 ? KAGText.trim(pieces[1]) : ""
            values[key] = value
        }
        return TJSConfig(values: values)
    }

    public subscript(key: String) -> String? {
        get { values[key] }
        set { values[key] = newValue }
    }

    public func string(_ key: String, default defaultValue: String) -> String {
        values[key] ?? defaultValue
    }

    public func int(_ key: String, default defaultValue: Int) -> Int {
        guard let raw = values[key], let value = JSNumber.parseInt(raw) else { return defaultValue }
        return value
    }

    public func double(_ key: String, default defaultValue: Double) -> Double {
        guard let raw = values[key], let value = JSNumber.parseFloat(raw) else { return defaultValue }
        return value
    }

    public func bool(_ key: String, default defaultValue: Bool) -> Bool {
        guard let raw = values[key]?.lowercased() else { return defaultValue }
        if raw == "true" { return true }
        if raw == "false" { return false }
        return defaultValue
    }

    /// Evaluates simple integer arithmetic such as `960-32` (used by `ml/mt/mw/mh`).
    public func arithmetic(_ key: String, default defaultValue: Double) -> Double {
        guard let raw = values[key] else { return defaultValue }
        return TJSConfig.evaluateArithmetic(raw) ?? defaultValue
    }

    // MARK: Typed accessors used by the engine

    public var scWidth: Int { int("scWidth", default: 1600) }
    public var scHeight: Int { int("scHeight", default: 900) }
    public var title: String { string("System.title", default: "KAG") }
    public var projectID: String { string("projectID", default: "tyranoproject") }
    public var configSaveSlotNum: Int { int("configSaveSlotNum", default: 100) }
    public var maxBackLogNum: Int { int("maxBackLogNum", default: 150) }
    public var defaultFontSize: Int { int("defaultFontSize", default: 27) }
    public var defaultLineSpacing: Int { int("defaultLineSpacing", default: 7) }
    public var defaultPitch: Int { int("defaultPitch", default: 0) }
    public var defaultChColor: String { string("defaultChColor", default: "0xffffff") }
    public var defaultBold: Bool { bool("defaultBold", default: false) }
    public var defaultShadow: Bool { bool("defaultShadow", default: false) }
    public var defaultShadowColor: String { string("defaultShadowColor", default: "0x000000") }
    public var defaultEdge: Bool { bool("defaultEdge", default: false) }
    public var defaultEdgeColor: String { string("defaultEdgeColor", default: "0x000000") }
    public var userFace: String { string("userFace", default: "") }
    public var chSpeed: Int { int("chSpeed", default: 30) }
    public var autoSpeed: Int { int("autoSpeed", default: 1300) }
    public var autoSpeedWithText: Int { int("autoSpeedWithText", default: 0) }
    public var autoClickStop: Bool { bool("autoClickStop", default: true) }
    public var skipSpeed: Int { int("skipSpeed", default: 30) }
    public var numCharacterLayers: Int { int("numCharacterLayers", default: 6) }
    public var numMessageLayers: Int { int("numMessageLayers", default: 3) }
    public var initialMessageLayerVisible: Bool { bool("initialMessageLayerVisible", default: true) }
    public var frameColor: String { string("frameColor", default: "0x000000") }
    public var frameOpacity: Int { int("frameOpacity", default: 128) }
    public var marginL: Int { int("marginL", default: 8) }
    public var marginT: Int { int("marginT", default: 8) }
    public var marginR: Int { int("marginR", default: 8) }
    public var marginB: Int { int("marginB", default: 8) }
    public var messageLeft: Double { arithmetic("ml", default: 16) }
    public var messageTop: Double { arithmetic("mt", default: 16) }
    public var messageWidth: Double { arithmetic("mw", default: 928) }
    public var messageHeight: Double { arithmetic("mh", default: 608) }
    public var defaultBgmVolume: Int { int("defaultBgmVolume", default: 100) }
    public var defaultSeVolume: Int { int("defaultSeVolume", default: 100) }
    public var defaultMovieVolume: Int { int("defaultMovieVolume", default: 100) }
    public var defaultSoundSlotNum: Int { int("defaultSoundSlotNum", default: 3) }
    public var autoRecordLabel: Bool { bool("autoRecordLabel", default: false) }
    public var vertical: Bool { bool("vertical", default: false) }
    public var configThumbnail: Bool { bool("configThumbnail", default: true) }

    // MARK: Arithmetic evaluation

    /// Recursive-descent evaluator for `+ - * / ( )` expressions over decimal numbers.
    public static func evaluateArithmetic(_ expression: String) -> Double? {
        var parser = ArithmeticParser(Array(expression.unicodeScalars))
        guard let value = parser.parseExpression() else { return nil }
        parser.skipSpaces()
        return parser.atEnd ? value : nil
    }

    private struct ArithmeticParser {
        let scalars: [Unicode.Scalar]
        var pos = 0

        init(_ scalars: [Unicode.Scalar]) {
            self.scalars = scalars
        }

        var atEnd: Bool { pos >= scalars.count }

        mutating func skipSpaces() {
            while pos < scalars.count, scalars[pos] == " " || scalars[pos] == "\t" {
                pos += 1
            }
        }

        mutating func parseExpression() -> Double? {
            guard var value = parseTerm() else { return nil }
            while true {
                skipSpaces()
                guard pos < scalars.count else { return value }
                let op = scalars[pos]
                guard op == "+" || op == "-" else { return value }
                pos += 1
                guard let rhs = parseTerm() else { return nil }
                value = op == "+" ? value + rhs : value - rhs
            }
        }

        mutating func parseTerm() -> Double? {
            guard var value = parseFactor() else { return nil }
            while true {
                skipSpaces()
                guard pos < scalars.count else { return value }
                let op = scalars[pos]
                guard op == "*" || op == "/" else { return value }
                pos += 1
                guard let rhs = parseFactor() else { return nil }
                if op == "*" {
                    value *= rhs
                } else {
                    guard rhs != 0 else { return nil }
                    value /= rhs
                }
            }
        }

        mutating func parseFactor() -> Double? {
            skipSpaces()
            guard pos < scalars.count else { return nil }
            if scalars[pos] == "-" {
                pos += 1
                return parseFactor().map { -$0 }
            }
            if scalars[pos] == "+" {
                pos += 1
                return parseFactor()
            }
            if scalars[pos] == "(" {
                pos += 1
                let value = parseExpression()
                skipSpaces()
                guard pos < scalars.count, scalars[pos] == ")" else { return nil }
                pos += 1
                return value
            }
            var literal = ""
            while pos < scalars.count, (scalars[pos] >= "0" && scalars[pos] <= "9") || scalars[pos] == "." {
                literal.unicodeScalars.append(scalars[pos])
                pos += 1
            }
            return Double(literal)
        }
    }
}
