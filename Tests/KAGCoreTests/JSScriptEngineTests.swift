#if canImport(JavaScriptCore)
import XCTest
import JavaScriptCore
@testable import KAGCore

final class JSScriptEngineTests: XCTestCase {
    func testFontStatsFromConfig() throws {
        let assets = try Fixtures.demoAssets()
        let config = TJSConfig.parse(try XCTUnwrap(assets.text(for: "system/Config.tjs")))
        let engine = JSScriptEngine(config: config)
        XCTAssertEqual(engine.evaluateString("TG.stat.default_font.size"), "27")
        XCTAssertEqual(engine.evaluateString("TG.stat.font.size"), "27")
        XCTAssertEqual(engine.evaluateString("(+TG.stat.default_font.size / 27)"), "1")
        XCTAssertEqual(engine.evaluateString("TYRANO.kag.config.scWidth"), "1600")
        XCTAssertEqual(engine.evaluateString("TG.stat.default_font.color"), "#ffffff")
    }

    func testScopesAndPersistence() {
        let engine = JSScriptEngine()
        engine.execute("f.count = 1; sf.seen = true; tf.tmp = 'x'; const local = 5; var v = 2;")
        engine.execute("const local = 6; f.count += local;")
        XCTAssertEqual(engine.evaluateString("f.count"), "7")
        XCTAssertEqual(engine.evaluateString("typeof v"), "undefined", "var declarations stay local like kag.evalScript")
        XCTAssertTrue(engine.truthy("sf.seen"))
        XCTAssertEqual(engine.evaluateString("tf.tmp"), "x")
        XCTAssertEqual(engine.gameVariablesJSON(), "{\"count\":7}")
    }

    func testEmbScriptReturnsUndefinedOnError() {
        let engine = JSScriptEngine()
        XCTAssertTrue(engine.evaluate("nope.missing.value").isUndefined)
        XCTAssertNil(engine.evaluateString("undefined"))
        XCTAssertFalse(engine.truthy("mp.pos=='static'"))
    }

    func testCondUsesLooseEqualityWithTrue() {
        let engine = JSScriptEngine()
        XCTAssertTrue(engine.conditionPasses("1"))
        XCTAssertTrue(engine.conditionPasses("true"))
        XCTAssertTrue(engine.conditionPasses("'1'"))
        XCTAssertFalse(engine.conditionPasses("2"))
        XCTAssertFalse(engine.conditionPasses("'yes'"))
        XCTAssertFalse(engine.conditionPasses("undefined_variable.x"))
    }

    func testMacroParamsAreRealObjects() {
        let engine = JSScriptEngine()
        let mp = engine.makeObject(from: KAGParams([("st", "demo/scene1"), ("tg", "*start")]))
        engine.setMacroParams(mp)
        XCTAssertTrue(engine.truthy("mp.non === undefined"))
        XCTAssertTrue(engine.truthy("mp.st != mp.non"))
        engine.execute("if(!mp.st){mp.str=f.ks;} else {mp.str=mp.st+'.ks'; f.ks=mp.str;}")
        XCTAssertEqual(engine.string(engine.property(mp, "str")), "demo/scene1.ks")
        XCTAssertEqual(engine.evaluateString("f.ks"), "demo/scene1.ks")
        XCTAssertEqual(engine.params(from: mp).keys, ["st", "tg", "str"])
    }

    func testCommitAssignmentEscaping() {
        let engine = JSScriptEngine()
        engine.execute("f.player = {}")
        engine.assign("f.player.name", string: "O'Neil \\ Ñandú")
        XCTAssertEqual(engine.evaluateString("f.player.name"), "O'Neil \\ Ñandú")
    }

    func testNoDesktopCodeExecutionSurface() {
        let engine = JSScriptEngine()
        XCTAssertEqual(engine.evaluateString("typeof require"), "undefined")
        XCTAssertEqual(engine.evaluateString("typeof process"), "undefined")
        XCTAssertEqual(engine.evaluateString("typeof module"), "undefined")
    }

    func testDOMCallsAreHarmless() {
        let engine = JSScriptEngine()
        XCTAssertTrue(engine.execute("$('.layer').find('img').css({opacity: 0}).show().attr('src'); document.getElementById('x').style.color = 'red';"))
        engine.execute("sf.cfg = {}; $.extend(true, sf.cfg, {a: {b: 1}}, {a: {c: 2}});")
        XCTAssertEqual(engine.evaluateString("JSON.stringify(sf.cfg)"), "{\"a\":{\"b\":1,\"c\":2}}")
        XCTAssertEqual(engine.evaluateString("$.trim('  hola　')"), "hola")
    }

    func testStartTagBridge() {
        let engine = JSScriptEngine()
        var received: [(String, KAGParams)] = []
        engine.onStartTag = { name, pm in received.append((name, pm)) }
        engine.execute("TYRANO.kag.ftag.startTag('jump', {target: '*end', storage: 'b.ks'})")
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.0, "jump")
        XCTAssertEqual(received.first?.1["target"], "*end")
        XCTAssertEqual(received.first?.1["storage"], "b.ks")
    }

    func testErrorsAreReportedNotThrown() {
        let engine = JSScriptEngine()
        var errors: [String] = []
        engine.onError = { errors.append($0) }
        XCTAssertFalse(engine.execute("this is not javascript"))
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(engine.execute("f.ok = 1"))
    }
}
#endif
