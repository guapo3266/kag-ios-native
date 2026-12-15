import XCTest
@testable import KAGCore

final class ScenarioTranslatorTests: XCTestCase {
    private let dictionaryJSON = """
    {
      "chara": [{ "key": "システム", "en-US": "System", "es-419": "Sistema" }],
      "text": [
        { "key": "こんにちは、[name]。[p_]", "en-US": "Hello, [name].[p_]", "es-419": "Hola, [name].[p_]" },
        { "key": "テストメッセージです。[p_]", "en-US": "This is a secondary scene for [name].[p_]" },
        { "key": "二行目[r]です[l]", "en-US": "Second line[r]here[l]" }
      ],
      "graphic": [{ "key": "btn_start.png", "en-US": "Start" }],
      "hint": [{ "key": "開始", "en-US": "Begin" }],
      "eval": [{ "key": "f.player.name='未設定'", "en-US": "f.player.name='Name not set'" }],
      "branch": [{ "key": "tf.item=='赤ポプリ'", "en-US": "tf.item=='red potpourri'" }],
      "script": []
    }
    """

    private func makeTranslator(priority: [String] = ["es-419", "en-US"]) throws -> ScenarioTranslator {
        let memory = try TranslationMemory(data: Data(dictionaryJSON.utf8), priority: priority)
        return ScenarioTranslator(memory: memory, macros: ["name", "p_", "lr_", "button", "tx_img"])
    }

    func testTagToStringMatchesReduceJS() {
        let tag = KAGParser().makeTag("button name=\"b1\" target=*x", line: 0)
        XCTAssertEqual(ScenarioTranslator.tagToString(tag), "[button name='b1'  target='*x' ]")
        XCTAssertEqual(ScenarioTranslator.tagToString(KAGTag(name: "p_")), "[p_]")
    }

    func testUnitsGroupConsecutiveUnitTagsPerLine() throws {
        let translator = try makeTranslator()
        let scenario = KAGParser().parse("*start\nこんにちは、[name]。[p_]\n[bg storage=a.png]\n二行目[r]です[l]")
        let units = translator.parseScene(scenario.tags)
        XCTAssertEqual(units.text.map { $0.source }, ["こんにちは、[name]。[p_]"],
                       "the last unit is only flushed by a following non-unit tag (reduce.js behaviour)")
        let scenario2 = KAGParser().parse("二行目[r]です[l]\n[s]")
        XCTAssertEqual(translator.parseScene(scenario2.tags).text.map { $0.source }, ["二行目[r]です[l]"])
    }

    func testTranslateReplacesUnitsAndReindexesLabels() throws {
        let translator = try makeTranslator()
        let original = KAGParser().parse("*start\nこんにちは、[name]。[p_]\n*next\nテストメッセージです。[p_]\n[s]", name: "t.ks")
        let translated = translator.translate(original)
        let texts = translated.tags.filter { $0.name == "text" }.map { $0.val }
        XCTAssertEqual(texts, ["Hola, ", ".", "This is a secondary scene for ", "."])
        XCTAssertEqual(translated.labels["start"], 0)
        let nextIndex = try XCTUnwrap(translated.labels["next"])
        XCTAssertEqual(translated.tags[nextIndex].name, "label")
        XCTAssertEqual(translated.tags[nextIndex].pm["index"], String(nextIndex))
        XCTAssertEqual(translated.tags.first { $0.name == "name" }?.line, 1)
    }

    func testTranslateSkipsScriptHTMLAndUnflushedFinalUnit() {
        let memory = TranslationMemory(json: ["text": [["key": "字", "es-419": "Hola[r]mundo"]]], priority: ["es-419"])
        let translator = ScenarioTranslator(memory: memory)
        let original = KAGParser().parse("[iscript]\n字\n[endscript]\n[html]\n字\n[endhtml]\n字\n[s]\n字")
        let units = translator.parseScene(original.tags)
        XCTAssertEqual(units.script.map { $0.source }, ["字"])
        XCTAssertEqual(units.html.map { $0.source }, ["字"])
        XCTAssertEqual(units.text.map { $0.source }, ["字"])
        let result = translator.translateWithReplacements(original)
        XCTAssertEqual(result.replacements, [.init(start: 6, oldLength: 1, newLength: 3)])
        XCTAssertEqual(result.scenario.tags.filter { $0.name == "text" }.map { $0.val }, ["字", "字", "Hola", "mundo", "字"])
    }

    func testNoTextDictionaryStillReindexesLabels() {
        let translator = ScenarioTranslator(memory: TranslationMemory(json: [:], priority: []))
        var original = KAGParser().parse("*label\nHola[p]\n[s]")
        original.tags.insert(.text("Intro", line: 0), at: 0)
        let result = translator.translateWithReplacements(original)
        XCTAssertTrue(result.replacements.isEmpty)
        XCTAssertEqual(result.scenario.labels, ["label": 1])
        XCTAssertEqual(result.scenario.tags[1].pm["index"], "1")
    }

    func testTranslateSplicesUnitsOfDifferentLengthsInOrder() throws {
        let json = """
        {
          "chara": [],
          "text": [
            { "key": "あ[p_]", "es-419": "Uno[r]dos[p_]" },
            { "key": "い[p_]", "es-419": "Tres[p_]" }
          ],
          "graphic": [], "hint": [], "eval": [], "branch": [], "script": []
        }
        """
        let memory = try TranslationMemory(data: Data(json.utf8), priority: ["es-419", "en-US"])
        let translator = ScenarioTranslator(memory: memory, macros: ["p_"])
        let original = KAGParser().parse("*a\nあ[p_]\n*b\nい[p_]\n[s]", name: "t.ks")
        let translated = translator.translate(original)
        XCTAssertEqual(translated.tags.filter { $0.name == "text" }.map { $0.val }, ["Uno", "dos", "Tres"])
        XCTAssertEqual(translated.tags.count, original.tags.count + 2, "the first unit grew by [r] and a text tag")
        let b = try XCTUnwrap(translated.labels["b"])
        XCTAssertEqual(translated.tags[b].name, "label")
        XCTAssertEqual(translated.tags[b].pm["index"], String(b))
        XCTAssertEqual(translated.tags.last?.name, "s")
    }

    func testTranslatedIndexFollowsReplacements() {
        let replacements = [
            ScenarioTranslator.Replacement(start: 1, oldLength: 2, newLength: 4),
            ScenarioTranslator.Replacement(start: 5, oldLength: 3, newLength: 1),
        ]
        XCTAssertEqual(ScenarioTranslator.translatedIndex(-1, through: replacements), -1)
        XCTAssertEqual(ScenarioTranslator.translatedIndex(0, through: replacements), 0)
        XCTAssertEqual(ScenarioTranslator.translatedIndex(2, through: replacements), 2, "inside a unit the offset is kept")
        XCTAssertEqual(ScenarioTranslator.translatedIndex(4, through: replacements), 6)
        XCTAssertEqual(ScenarioTranslator.translatedIndex(7, through: replacements), 7, "past a shorter unit: its last tag")
        XCTAssertEqual(ScenarioTranslator.translatedIndex(9, through: replacements), 9)
    }

    func testFallsBackToEnglishWhenSpanishMissing() throws {
        let translator = try makeTranslator()
        XCTAssertEqual(translator.memory.lookup("text", "テストメッセージです。[p_]"), "This is a secondary scene for [name].[p_]")
        XCTAssertEqual(translator.memory.lookup("text", "こんにちは、[name]。[p_]"), "Hola, [name].[p_]")
        let english = try makeTranslator(priority: ["en-US"])
        XCTAssertEqual(english.memory.lookup("text", "こんにちは、[name]。[p_]"), "Hello, [name].[p_]")
        XCTAssertNil(translator.memory.lookup("text", "missing"))
    }

    func testTagHooks() throws {
        let translator = try makeTranslator()
        var chara = KAGParams([("name", "システム")])
        translator.applyTagHooks(name: "chara_ptext", pm: &chara)
        XCTAssertEqual(chara["name"], "Sistema")

        var eval = KAGParams([("exp", "f.player.name='未設定'")])
        translator.applyTagHooks(name: "eval", pm: &eval)
        XCTAssertEqual(eval["exp"], "f.player.name='Name not set'")

        var branch = KAGParams([("exp", "tf.item=='赤ポプリ'"), ("deep_if", "1")])
        translator.applyTagHooks(name: "if", pm: &branch)
        XCTAssertEqual(branch["exp"], "tf.item=='red potpourri'")

        var button = KAGParams([("graphic", "btn_start.png"), ("hint", "")])
        translator.applyTagHooks(name: "button", pm: &button)
        XCTAssertEqual(button["hint"], "Start")

        var hinted = KAGParams([("graphic", "x.png"), ("hint", "開始")])
        translator.applyTagHooks(name: "button", pm: &hinted)
        XCTAssertEqual(hinted["hint"], "Begin")
    }

    func testLoadFromFixtureAssets() throws {
        let assets = try Fixtures.demoAssets()
        let translator = try XCTUnwrap(ScenarioTranslator.load(from: assets))
        XCTAssertEqual(translator.memory.priority, ["es-419", "en-US"])
        XCTAssertTrue(translator.unitTags.isSuperset(of: ["name", "p_", "lr_", "button", "tx_img", "text", "emb"]))
        XCTAssertEqual(translator.memory.lookup("text", "こんにちは、[name]。[p_]"), "Hello, [name].[p_]")
        XCTAssertEqual(translator.memory.lookup("branch", "tf.item=='赤ポプリ'"), "tf.item=='red potpourri'")
    }
}
