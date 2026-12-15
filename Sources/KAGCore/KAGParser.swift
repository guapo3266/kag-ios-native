import Foundation

/// One scenario instruction (`text`, `label`, `chara_ptext` or a tag / macro invocation).
public struct KAGTag: Equatable, Codable {
    public var name: String
    public var pm: KAGParams
    /// Zero-based source line.
    public var line: Int

    public init(name: String, pm: KAGParams = KAGParams(), line: Int = 0) {
        self.name = name
        self.pm = pm
        self.line = line
    }

    /// `val` of `text` / `label` instructions.
    public var val: String { pm["val"] ?? "" }

    public static func text(_ value: String, line: Int) -> KAGTag {
        KAGTag(name: "text", pm: KAGParams([("val", value)]), line: line)
    }
}

/// A parsed scenario file.
public struct KAGScenario: Equatable, Codable {
    public var name: String
    public var tags: [KAGTag]
    /// Label name -> index of the `label` instruction inside `tags`.
    public var labels: [String: Int]
    public var warnings: [String]

    public init(name: String, tags: [KAGTag], labels: [String: Int], warnings: [String] = []) {
        self.name = name
        self.tags = tags
        self.labels = labels
        self.warnings = warnings
    }

    /// Rebuilds `labels` and the `index` parameter of every label (detour.js `updateLabelIndex`).
    public mutating func reindexLabels() {
        var map: [String: Int] = [:]
        for i in tags.indices where tags[i].name == "label" {
            // Leave shared tag storage intact when translation didn't move this label.
            let index = String(i)
            if tags[i].pm["index"] != index {
                tags[i].pm["index"] = index
            }
            let labelName = tags[i].pm["label_name"] ?? ""
            if map[labelName] == nil {
                map[labelName] = i
            }
        }
        labels = map
    }
}

/// KAG3 / TyranoScript v5 scenario parser: a faithful port of `kag.parser.js`.
///
/// Supported dialect details:
/// * `[tag ...]` inline syntax and `@tag ...` line syntax, `;` comments, `/* ... */` blocks,
///   `*label|title` labels, `#name:face` speaker lines, leading `_` to keep leading spaces.
/// * Identifiers containing `/` and `_` (`[jump/]`, `[btn/fix]`, `[p_]`, `[_]`, ...).
/// * Permissive attributes: unclosed trailing quotes before `]`, bare flag attributes
///   (`[if eval exp="..."]`), unquoted values with `/`, `*`, `.`, arithmetic.
/// * `[iscript]` ... `[endscript]` bodies are kept as raw text lines.
public final class KAGParser {
    public private(set) var warnings: [String] = []
    private var flagScript = false
    private var deepIf = 0

    public init() {}

    static func droppingFirstScalar(_ string: String) -> String {
        String(String.UnicodeScalarView(string.unicodeScalars.dropFirst()))
    }

    /// Most tag names, keys and values are already trimmed.
    private static func trimmed(_ string: String) -> String {
        let scalars = string.unicodeScalars
        guard let first = scalars.first, let last = scalars.last,
              KAGText.jsWhitespace.contains(first) || KAGText.jsWhitespace.contains(last) else { return string }
        return KAGText.trim(string)
    }

    /// Most tags and parameters use ASCII. Preserve Foundation's treatment of combining
    /// characters next to a separator when non-ASCII text is present.
    private static func split(_ string: String, on separator: Unicode.Scalar) -> [String] {
        let bytes = string.utf8
        guard bytes.allSatisfy({ $0 < 128 }) else {
            return string.components(separatedBy: String(separator))
        }
        let delimiter = UInt8(separator.value)
        guard bytes.contains(delimiter) else { return [string] }
        return bytes.split(separator: delimiter, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    public func parse(_ text: String, name: String = "") -> KAGScenario {
        warnings = []
        flagScript = false
        deepIf = 0

        var tags: [KAGTag] = []
        var labels: [String: Int] = [:]
        var flagComment = false
        let rows = text.components(separatedBy: "\n")

        for (lineNumber, row) in rows.enumerated() {
            var line = KAGParser.trimmed(row)
            let first = line.unicodeScalars.first

            if flagScript && line.contains("endscript") {
                flagScript = false
            }

            if flagComment && line == "*/" {
                flagComment = false
            } else if line == "/*" {
                flagComment = true
            } else if flagComment || first == ";" {
                continue
            } else if first == "#" {
                let body = KAGText.trim(KAGParser.droppingFirstScalar(line))
                let pieces = body.components(separatedBy: ":")
                var charaName = body
                var charaFace = ""
                if pieces.count > 1 {
                    charaName = pieces[0]
                    charaFace = pieces[1]
                }
                tags.append(KAGTag(name: "chara_ptext", pm: KAGParams([("name", charaName), ("face", charaFace)]), line: lineNumber))
            } else if first == "*" {
                let pieces = KAGParser.droppingFirstScalar(line).components(separatedBy: "|")
                let labelKey = KAGText.trim(pieces[0])
                let labelVal = pieces.count > 1 ? KAGText.trim(pieces[1]) : ""
                let pm = KAGParams([
                    ("line", String(lineNumber)),
                    ("index", String(tags.count)),
                    ("label_name", labelKey),
                    ("val", labelVal),
                ])
                if labels[labelKey] != nil {
                    warnings.append("\(name) line \(lineNumber): label '\(labelKey)' is duplicated in the same scenario file")
                } else {
                    labels[labelKey] = tags.count
                }
                tags.append(KAGTag(name: "label", pm: pm, line: lineNumber))
            } else if first == "@" {
                tags.append(makeTag(KAGParser.droppingFirstScalar(line), line: lineNumber))
            } else {
                if first == "_" {
                    line = KAGParser.droppingFirstScalar(line)
                }
                // Slice at ASCII delimiters instead of rebuilding the line one scalar at a time.
                let scalars = line.unicodeScalars
                var start = scalars.startIndex
                var depth = 0
                for i in scalars.indices {
                    if flagScript { break } // [iscript] turns the rest of this line into raw text.
                    let c = scalars[i]
                    if c == "[" {
                        if depth == 0 {
                            if start < i {
                                tags.append(.text(String(scalars[start..<i]), line: lineNumber))
                            }
                            start = scalars.index(after: i)
                        }
                        depth += 1
                    } else if c == "]" && depth > 0 {
                        depth -= 1
                        if depth == 0 {
                            tags.append(makeTag(String(scalars[start..<i]), line: lineNumber))
                            start = scalars.index(after: i)
                        }
                    }
                }
                if depth == 0 && start < scalars.endIndex {
                    tags.append(.text(String(scalars[start...]), line: lineNumber))
                }
            }
        }

        if deepIf != 0 {
            warnings.append("\(name): the amount of [if] and [endif] doesn't match")
            deepIf = 0
        }
        return KAGScenario(name: name, tags: tags, labels: labels, warnings: warnings)
    }

    /// Protect quoted '=' and ' ' as in kag.parser.js before splitting on spaces.
    private static func tokens(_ source: String) -> [String] {
        if !source.unicodeScalars.contains(where: { $0 == "\"" || $0 == "'" }) {
            return split(source, on: " ")
        }
        var token = ""
        token.reserveCapacity(source.utf8.count)
        var quoteChar: Unicode.Scalar?
        var escaped = false
        var quotedCount = 0

        for c in source.unicodeScalars {
            if quoteChar == nil && (c == "\"" || c == "'") {
                quoteChar = c
                quotedCount = 0
            } else if let q = quoteChar {
                if c == q && !escaped {
                    quoteChar = nil
                    if quotedCount == 0 {
                        token += "undefined"
                    }
                } else if c == q && escaped {
                    if !token.isEmpty { token.removeLast() }
                    token.unicodeScalars.append(c)
                } else {
                    if c == "=" {
                        token += "#e"
                    } else if c == " " {
                        token += "#s"
                    } else {
                        token.unicodeScalars.append(c)
                    }
                    quotedCount += 1
                }
            } else {
                token.unicodeScalars.append(c)
            }
            escaped = c == "\\"
        }
        return split(token, on: " ")
    }

    /// Port of `makeTag`: builds a tag from the text between `[` and `]` (or after `@`).
    public func makeTag(_ source: String, line: Int) -> KAGTag {
        var array = KAGParser.tokens(source)
        let name = KAGParser.trimmed(array[0])

        // Compact in place without shifting the rest of the array at every extra space.
        var read = 1
        var write = 1
        while read < array.count {
            let word = array[read]
            read += 1
            if word.isEmpty { continue }
            let hasNext = read < array.count && !array[read].isEmpty
            if word == "=" && !array[write - 1].isEmpty && hasNext {
                array[write - 1] += "=" + array[read]
                read += 1
            } else if word.hasPrefix("=") && !array[write - 1].isEmpty {
                array[write - 1] += word
                // The reference loop advances past the next token after merging "=value".
                if read < array.count {
                    array[write] = array[read]
                    write += 1
                    read += 1
                }
            } else {
                if word.hasSuffix("=") && hasNext {
                    array[write] = word + array[read]
                    read += 1
                } else if write != read - 1 {
                    array[write] = word
                }
                write += 1
            }
        }

        var pm = KAGParams()
        for i in 1..<write {
            let pieces = KAGParser.split(KAGParser.trimmed(array[i]), on: "=")
            let key = KAGParser.trimmed(pieces[0])
            if key == "*" { pm["*"] = "" }
            guard pieces.count > 1 else { continue }
            let val = KAGParser.trimmed(pieces[1])
            guard !val.isEmpty else { continue }
            if val == "undefined" {
                pm[key] = ""
            } else if val.unicodeScalars.contains("#") {
                let unescapedEquals = KAGText.replaceAll(val, "#e", "=")
                pm[key] = KAGText.trim(KAGText.replaceAll(unescapedEquals, "#s", " "))
            } else {
                pm[key] = val
            }
        }

        switch name {
        case "iscript":
            flagScript = true
        case "endscript":
            flagScript = false
        case "if":
            deepIf += 1
            pm["deep_if"] = String(deepIf)
        case "elsif", "else":
            pm["deep_if"] = String(deepIf)
        case "endif":
            pm["deep_if"] = String(deepIf)
            deepIf -= 1
        default:
            break
        }
        return KAGTag(name: name, pm: pm, line: line)
    }
}
