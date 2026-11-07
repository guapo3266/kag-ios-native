import Foundation

/// Scenario / config text decoding with the same heuristics as `tools/pack_assets.py`.
///
/// Order: UTF-8 (with or without BOM) -> UTF-16 with BOM -> CP1252 vs CP932 scoring.
/// CP1252 is decoded with a built-in table that maps the five undefined bytes to their
/// Latin-1 code points, so decoding never produces U+FFFD replacement characters.
public enum KAGTextDecoder {
    public enum Encoding: String, Codable {
        case utf8 = "utf-8"
        case utf8BOM = "utf-8-sig"
        case utf16 = "utf-16"
        case cp1252 = "cp1252"
        case cp932 = "cp932"
    }

    public static func decode(_ data: Data) -> (text: String, encoding: Encoding) {
        let bytes = [UInt8](data)
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            if let text = String(bytes: bytes[3...], encoding: .utf8) {
                return (text, .utf8BOM)
            }
        }
        if bytes.count >= 2, (bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF) {
            if let text = String(data: data, encoding: .utf16) {
                return (text, .utf16)
            }
        }
        if let text = String(bytes: bytes, encoding: .utf8) {
            return (text, .utf8)
        }
        let body = (bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? Array(bytes[3...]) : bytes
        let cp1252 = decodeCP1252(body)
        guard let sjis = decodeCP932(body) else {
            return (cp1252.text, .cp1252)
        }
        if !cp1252.strict {
            return (sjis, .cp932)  // only CP932 decodes strictly
        }
        if scoreCP932(sjis) > scoreCP1252(cp1252.text) {
            return (sjis, .cp932)
        }
        return (cp1252.text, .cp1252)
    }

    /// Decodes and normalises (no BOM, LF line endings).
    public static func decodeNormalized(_ data: Data) -> String {
        normalize(decode(data).text)
    }

    public static func normalize(_ text: String) -> String {
        var result = text
        if result.hasPrefix("\u{FEFF}") {
            result.removeFirst()
        }
        result = result.replacingOccurrences(of: "\r\n", with: "\n")
        result = result.replacingOccurrences(of: "\r", with: "\n")
        return result
    }

    // MARK: CP1252

    private static let cp1252High: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    /// Returns the decoded text and whether every byte was defined in CP1252.
    public static func decodeCP1252(_ bytes: [UInt8]) -> (text: String, strict: Bool) {
        var scalars = String.UnicodeScalarView()
        var strict = true
        for b in bytes {
            let code: UInt32
            if b >= 0x80 && b <= 0x9F {
                code = cp1252High[Int(b) - 0x80]
                if b == 0x81 || b == 0x8D || b == 0x8F || b == 0x90 || b == 0x9D {
                    strict = false
                }
            } else {
                code = UInt32(b)
            }
            if let scalar = Unicode.Scalar(code) {
                scalars.append(scalar)
            }
        }
        return (String(scalars), strict)
    }

    // MARK: CP932

    public static func decodeCP932(_ bytes: [UInt8]) -> String? {
        String(bytes: bytes, encoding: .shiftJIS)
    }

    // MARK: Scoring

    private static let spanishLetters = Set("áéíóúüñÁÉÍÓÚÜÑ¿¡".unicodeScalars)
    private static let latinLetters = Set("àèìòùâêîôûçãõäëïöÿÀÈÌÒÙÂÊÎÔÛÇÃÕÄËÏÖœŒæÆøØåÅßªº«»°".unicodeScalars)
    private static let cp1252Punctuation = Set("‘’“”–—…€•™".unicodeScalars)
    private static let cp1252Suspicious = Set("‚ƒ„†‡ˆ‰Š‹ŒŽ˜š›žŸ¤¦¨¯´¸¹²³¼½¾×÷þÞðÐ¬±µ¶·¥£¢§©®".unicodeScalars)

    static func scoreCP1252(_ text: String) -> Int {
        var score = 0
        var prevAlpha = false
        for s in text.unicodeScalars {
            let v = s.value
            if v < 0x80 {
                prevAlpha = s.properties.isAlphabetic
                continue
            }
            if spanishLetters.contains(s) {
                score += (prevAlpha || s == "¿" || s == "¡") ? 3 : 2
            } else if latinLetters.contains(s) {
                score += prevAlpha ? 2 : 1
            } else if cp1252Punctuation.contains(s) {
                score += 1
            } else if cp1252Suspicious.contains(s) {
                score -= 3
            } else if v >= 0x80 && v <= 0x9F {
                score -= 4
            } else {
                score -= 1
            }
            prevAlpha = s.properties.isAlphabetic
        }
        return score
    }

    static func scoreCP932(_ text: String) -> Int {
        var score = 0
        for s in text.unicodeScalars {
            let v = s.value
            if v < 0x80 { continue }
            switch v {
            case 0x3040...0x30FF:
                score += 3
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                score += 2
            case 0x3000...0x303F, 0xFF01...0xFF5E:
                score += 2
            case 0xFF61...0xFF9F:
                score -= 3
            case 0xE000...0xF8FF:
                score -= 4
            default:
                score -= 1
            }
        }
        return score
    }
}
