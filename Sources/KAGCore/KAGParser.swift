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
            tags[i].pm["index"] = String(i)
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

    public func parse(_ text: String, name: String = "") -> KAGScenario {
        warnings = []
        flagScript = false
        deepIf = 0

        var tags: [KAGTag] = []
        var labels: [String: Int] = [:]
        var flagComment = false
        let rows = text.components(separatedBy: "\n")

        for (lineNumber, row) in rows.enumerated() {
            var line = KAGText.trim(row)
            let first = line.unicodeScalars.first

            if line.contains("endscript") {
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
                var text = String.UnicodeScalarView()
                var tagStr = String.UnicodeScalarView()
                var flagTag = false
                var numKakko = 0

                for c in line.unicodeScalars {
                    if flagTag {
                        if c == "]" && !flagScript {
                            numKakko -= 1
                            if numKakko == 0 {
                                flagTag = false
                                tags.append(makeTag(String(tagStr), line: lineNumber))
                                tagStr = String.UnicodeScalarView()
                            } else {
                                tagStr.append(c)
                            }
                        } else if c == "[" && !flagScript {
                            numKakko += 1
                            tagStr.append(c)
                        } else {
                            tagStr.append(c)
                        }
                    } else if c == "[" && !flagScript {
                        numKakko += 1
                        if !text.isEmpty {
                            tags.append(KAGTag.text(String(text), line: lineNumber))
                            text = String.UnicodeScalarView()
                        }
                        flagTag = true
                    } else {
                        text.append(c)
                    }
                }
                if !text.isEmpty {
                    tags.append(KAGTag.text(String(text), line: lineNumber))
                }
            }
        }

        if deepIf != 0 {
            warnings.append("\(name): the amount of [if] and [endif] doesn't match")
            deepIf = 0
        }
        return KAGScenario(name: name, tags: tags, labels: labels, warnings: warnings)
    }

    /// Port of `makeTag`: builds a tag from the text between `[` and `]` (or after `@`).
    public func makeTag(_ source: String, line: Int) -> KAGTag {
        var tmp = ""
        var quoteChar: Unicode.Scalar?
        var escaped = false
        var quotedCount = 0

        for c in source.unicodeScalars {
            var piece = String(c)
            if quoteChar == nil && (c == "\"" || c == "'") {
                quoteChar = c
                quotedCount = 0
            } else if let q = quoteChar {
                if c == q && !escaped {
                    quoteChar = nil
                    if quotedCount == 0 {
                        tmp += "undefined"
                    } else {
                        quotedCount = 0
                    }
                } else if c == q && escaped {
                    if !tmp.isEmpty { tmp.removeLast() }
                    tmp += piece
                } else {
                    if c == "=" {
                        piece = "#e"
                    } else if c == " " {
                        piece = "#s"
                    }
                    tmp += piece
                    quotedCount += 1
                }
            } else {
                tmp += piece
            }
            escaped = (piece == "\\")
        }

        var array = tmp.components(separatedBy: " ")
        let name = KAGText.trim(array[0])

        var k = 1
        while k < array.count {
            if array[k].isEmpty {
                array.remove(at: k)
                k -= 1
            } else if array[k] == "=" && !array[k - 1].isEmpty && k + 1 < array.count && !array[k + 1].isEmpty {
                array[k - 1] += "=" + array[k + 1]
                array.removeSubrange(k...(k + 1))
                k -= 1
            } else if array[k].hasPrefix("=") && !array[k - 1].isEmpty {
                array[k - 1] += array[k]
                array.remove(at: k)
            } else if array[k].hasSuffix("=") && k + 1 < array.count && !array[k + 1].isEmpty {
                array[k] += array[k + 1]
                array.remove(at: k + 1)
            }
            k += 1
        }

        var pm = KAGParams()
        if array.count > 1 {
            for i in 1..<array.count {
                let pieces = KAGText.trim(array[i]).components(separatedBy: "=")
                let key = KAGText.trim(pieces[0])
                let val = pieces.count > 1 ? KAGText.trim(pieces[1]) : ""
                if key == "*" {
                    pm["*"] = ""
                }
                if !val.isEmpty {
                    let unescapedEquals = KAGText.replaceAll(val, "#e", "=")
                    let unescapedSpaces = KAGText.replaceAll(unescapedEquals, "#s", " ")
                    pm[key] = unescapedSpaces.trimmingCharacters(in: KAGText.jsWhitespace)
                }
                if val == "undefined" {
                    pm[key] = ""
                }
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
