import Foundation

/// Port of TyranoTranslate `memory.js`: dictionary lookup with language priority.
public final class TranslationMemory {
    /// prop (`text`, `chara`, `eval`, ...) -> key -> language -> translation.
    public private(set) var dictionary: [String: [String: [String: String]]] = [:]
    public var priority: [String]

    public init(json: [String: Any], priority: [String]) {
        self.priority = priority
        for (prop, value) in json {
            guard let list = value as? [Any] else { continue }
            var map: [String: [String: String]] = [:]
            for item in list {
                guard let entry = item as? [String: Any], let key = entry["key"] as? String else { continue }
                var langs: [String: String] = [:]
                for (lang, text) in entry where lang != "key" {
                    if let s = text as? String {
                        langs[lang] = s
                    }
                }
                map[key] = langs
            }
            dictionary[prop] = map
        }
    }

    public convenience init(data: Data, priority: [String]) throws {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        self.init(json: object as? [String: Any] ?? [:], priority: priority)
    }

    /// `memory.lookup(prop, key)`: first non-empty translation in priority order.
    public func lookup(_ prop: String, _ key: String?) -> String? {
        guard let key = key, let entry = dictionary[prop]?[key] else { return nil }
        for lang in priority {
            if let text = entry[lang], !text.isEmpty {
                return text
            }
        }
        return nil
    }
}

/// `data/others/translate/assets/config.json`.
public struct TranslateConfig: Equatable {
    public var file: String
    public var macros: [String]
    public var langs: [String]

    public init(file: String, macros: [String], langs: [String]) {
        self.file = file
        self.macros = macros
        self.langs = langs
    }

    public init?(data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let translate = object["translate"] as? [String: Any] else { return nil }
        file = translate["file"] as? String ?? ""
        macros = translate["macro"] as? [String] ?? []
        langs = translate["langs"] as? [String] ?? []
    }
}

/// Native port of TyranoTranslate (`reduce.js` + `translate.js` + `memory.js`).
///
/// * `translate(_:)` is the `parseScenario` hook: consecutive unit tags on the same line
///   (text, `emb`, `p`, `l`, `r`, `lr` plus `config.translate.macro`) are grouped into units,
///   looked up in the `text` dictionary and replaced by the parsed translation.
/// * `applyTagHooks(name:pm:)` mirrors the `button` / `chara_ptext` / `eval` / `if` / `elsif`
///   start hooks (`graphic`, `hint`, `chara`, `eval`, `branch` dictionaries).
public final class ScenarioTranslator {
    public static let defaultUnitTags: Set<String> = ["text", "emb", "p", "l", "r", "lr"]
    public static let blockTags: [String: String] = ["html": "endhtml", "iscript": "endscript"]
    public static let assetsDirectory = "others/translate/assets/"

    public struct Unit: Equatable {
        public var start: Int
        public var end: Int
        public var tags: [KAGTag]
        public var source: String

        public var length: Int { end - start }
    }

    public struct Units: Equatable {
        public var text: [Unit] = []
        public var script: [Unit] = []
        public var html: [Unit] = []
    }

    public let memory: TranslationMemory
    public private(set) var unitTags: Set<String>
    public let config: TranslateConfig?
    private let parser = KAGParser()

    public init(memory: TranslationMemory, macros: [String] = [], config: TranslateConfig? = nil) {
        self.memory = memory
        self.unitTags = ScenarioTranslator.defaultUnitTags.union(macros)
        self.config = config
    }

    /// Loads `config.json` + the configured dictionary from the assets.
    /// Priority: `preferredLanguages` (default `es-419`, `en-US`) followed by `config.langs`.
    public static func load(from assets: AssetProvider, preferredLanguages: [String] = ["es-419", "en-US"]) -> ScenarioTranslator? {
        guard let configData = assets.data(for: assetsDirectory + "config.json"),
              let config = TranslateConfig(data: configData), !config.file.isEmpty,
              let dictData = assets.data(for: assetsDirectory + config.file) else { return nil }
        var priority: [String] = []
        for lang in preferredLanguages + config.langs where !priority.contains(lang) {
            priority.append(lang)
        }
        guard let memory = try? TranslationMemory(data: dictData, priority: priority) else { return nil }
        return ScenarioTranslator(memory: memory, macros: config.macros, config: config)
    }

    public func addUnitTags(_ names: [String]) {
        unitTags.formUnion(names)
    }

    // MARK: reduce.js

    public func isUnitTag(_ tag: KAGTag) -> Bool {
        unitTags.contains(tag.name)
    }

    public func parseScene(_ tags: [KAGTag]) -> Units {
        var units = Units()
        forEachUnit(in: tags) { range, block in
            let slice = tags[range]
            let unit = Unit(start: range.lowerBound, end: range.upperBound, tags: Array(slice),
                            source: ScenarioTranslator.unitSource(slice))
            switch block {
            case nil: units.text.append(unit)
            case "endscript": units.script.append(unit)
            case "endhtml": units.html.append(unit)
            default: break
            }
        }
        return units
    }

    /// Emit ranges in source order so runtime translation can skip script/HTML blocks and
    /// consume one unit at a time. As in reduce.js, the final open unit isn't flushed at EOF.
    private func forEachUnit(in tags: [KAGTag], _ visit: (Range<Int>, String?) -> Void) {
        var start: Int?
        var blocks: [String] = []
        for (i, tag) in tags.enumerated() {
            if isUnitTag(tag) {
                if start == nil {
                    start = i
                } else if tag.line != tags[i - 1].line, let s = start {
                    visit(s..<i, blocks.last)
                    start = i
                }
            } else if let s = start {
                visit(s..<i, blocks.last)
                start = nil
            }
            if let close = ScenarioTranslator.blockTags[tag.name] {
                blocks.append(close)
            } else if let last = blocks.last, last == tag.name {
                blocks.removeLast()
            }
        }
    }

    public static func unitToString(_ tags: [KAGTag]) -> String {
        unitSource(tags[...])
    }

    private static func unitSource(_ tags: ArraySlice<KAGTag>) -> String {
        tags.reduce(into: "") { result, tag in
            result += tag.name == "text" ? tag.val : tagToString(tag)
        }
    }

    /// `reduce.tagToString`: `[name key='value'  key2='value2' ]`.
    public static func tagToString(_ tag: KAGTag) -> String {
        if tag.pm.isEmpty { return "[" + tag.name + "]" }
        var params = ""
        for (key, value) in tag.pm.pairs {
            params += " " + key + "='" + value + "' "
        }
        return "[" + tag.name + params + "]"
    }

    // MARK: translate.js

    /// `parseScenarioHook`: replaces translated text units and re-indexes labels.
    public func translate(_ scenario: KAGScenario) -> KAGScenario {
        translateWithReplacements(scenario).scenario
    }

    /// A translated unit: `oldLength` source tags starting at `start` became `newLength` tags.
    public struct Replacement: Equatable {
        public var start: Int
        public var oldLength: Int
        public var newLength: Int
    }

    /// Same as `translate`, also reporting where tag indices moved (needed when a scenario that
    /// was already running is translated after the fact).
    public func translateWithReplacements(_ scenario: KAGScenario) -> (scenario: KAGScenario, replacements: [Replacement]) {
        var result = scenario
        var replacements: [Replacement] = []
        let source = scenario.tags
        guard memory.dictionary["text"]?.isEmpty == false else {
            result.reindexLabels()
            return (result, [])
        }
        // Units are ordered and disjoint: the translated scenario is assembled in one pass
        // (splicing each unit into the array shifted the whole tail, quadratic on big files).
        var rebuilt: [KAGTag] = []
        var cursor = 0
        var changed = false
        forEachUnit(in: source) { range, block in
            guard block == nil,
                  let text = memory.lookup("text", ScenarioTranslator.unitSource(source[range])) else { return }
            let replacement = parser.parse(text, name: scenario.name).tags
            let line = source[range.lowerBound].line
            if !changed {
                changed = true
                rebuilt.reserveCapacity(source.count + 64)
            }
            rebuilt.append(contentsOf: source[cursor..<range.lowerBound])
            for tag in replacement {
                var copy = tag
                copy.line = line + tag.line
                rebuilt.append(copy)
            }
            replacements.append(Replacement(start: range.lowerBound, oldLength: range.count, newLength: replacement.count))
            cursor = range.upperBound
        }
        if changed {
            rebuilt.append(contentsOf: source[cursor...])
            result.tags = rebuilt
        }
        result.reindexLabels()
        return (result, replacements)
    }

    /// Index in the translated scenario of the tag that was at `index` in the source. An index
    /// inside a replaced unit keeps its offset when the translation is long enough, otherwise it
    /// moves to the unit's last tag (where a `[p]` / `[l]` wait usually sits).
    public static func translatedIndex(_ index: Int, through replacements: [Replacement]) -> Int {
        var offset = 0
        for replacement in replacements {
            if index < replacement.start {
                break
            }
            let end = replacement.start + replacement.oldLength
            if index >= end {
                offset += replacement.newLength - replacement.oldLength
                continue
            }
            let newStart = replacement.start + offset
            if replacement.newLength == 0 {
                return newStart - 1
            }
            return newStart + min(index - replacement.start, replacement.newLength - 1)
        }
        return index + offset
    }

    /// Tag start hooks registered by `translate.registerHooks`.
    public func applyTagHooks(name: String, pm: inout KAGParams) {
        switch name {
        case "button":
            if pm.nonEmpty("hint") == nil, let hint = memory.lookup("graphic", pm["graphic"]) {
                pm["hint"] = hint
            }
            if let hint = memory.lookup("hint", pm["hint"]) {
                pm["hint"] = hint
            }
        case "chara_ptext":
            if let translated = memory.lookup("chara", pm["name"]) {
                pm["name"] = translated
            }
        case "eval":
            if let exp = memory.lookup("eval", pm["exp"]) {
                pm["exp"] = exp
            }
            if let cond = memory.lookup("eval", pm["cond"]) {
                pm["cond"] = cond
            }
        case "if", "elsif":
            if let exp = memory.lookup("branch", pm["exp"]) {
                pm["exp"] = exp
            }
        default:
            break
        }
    }
}
