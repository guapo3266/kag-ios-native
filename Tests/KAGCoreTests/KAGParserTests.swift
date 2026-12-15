import XCTest
@testable import KAGCore

/// Expected values were produced by running the reference `kag.parser.js` on the same input.
final class KAGParserTests: XCTestCase {
    private func summary(_ source: String) -> [String] {
        KAGParser().parse(source).tags.map { tag in
            let params = tag.pm.pairs.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            return "\(tag.name)(\(params))"
        }
    }

    func testUnclosedTrailingQuoteBeforeBracket() {
        let tags = KAGParser().parse("[button_ex name=\"b1\" tip=\"demo/tip_box.png\" tip_pos=\"static\" tip_x=900 tip_y=240 cond=\"mp.pos=='static']").tags
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(tags[0].name, "button_ex")
        XCTAssertEqual(tags[0].pm["cond"], "mp.pos=='static'")
        XCTAssertEqual(tags[0].pm["tip"], "demo/tip_box.png")
        XCTAssertEqual(tags[0].pm["tip_x"], "900")
    }

    func testBareFlagAttributeIsTolerated() {
        let tags = KAGParser().parse("[if eval exp=\"sf.config.bgm>=1\"]\n[endif]").tags
        XCTAssertEqual(tags[0].name, "if")
        XCTAssertEqual(tags[0].pm["exp"], "sf.config.bgm>=1")
        XCTAssertNil(tags[0].pm["eval"])
        XCTAssertEqual(tags[0].pm["deep_if"], "1")
        XCTAssertEqual(tags[1].pm["deep_if"], "1")
    }

    func testAtLineSyntaxWithUnquotedPathsAndArithmetic() {
        XCTAssertEqual(summary("@call storage=ALL/pre/macro_bace.ks target=*button mw=960-32"),
                       ["call(storage=ALL/pre/macro_bace.ks,target=*button,mw=960-32)"])
    }

    func testSlashAndUnderscoreIdentifiers() {
        XCTAssertEqual(summary("[jump/ st=\"demo/scene1\" tg=\"*start\"][btn/fix_n x=1][p_][lr_][_][f/st][bgm/stop][jump/b]"),
                       ["jump/(st=demo/scene1,tg=*start)", "btn/fix_n(x=1)", "p_()", "lr_()", "_()", "f/st()", "bgm/stop()", "jump/b()"])
    }

    func testQuotedSpacesEqualsAndEmptyValues() {
        XCTAssertEqual(summary("[eval exp=\"f.a = 'x y=z'\"][ptext text=\"\" name = foo  size= 30]"),
                       ["eval(exp=f.a = 'x y=z')", "ptext(text=,name=foo,size=30)"])
    }

    func testSpaceCompactionPreservesKAGAttributeRules() {
        let padding = String(repeating: " ", count: 10_000)
        XCTAssertEqual(summary("[button\(padding)* name = 'b1'  x= 5 y =10  text=\"a \\\"b\\\" = c\" path=a=b]"),
                       ["button(*=,name=b1,x=5,y=10,text=a \"b\" = c,path=a)"])
        // kag.parser.js skips the next token after joining a leading equals sign.
        XCTAssertEqual(summary("[test a =1 b= 2 c=3]"), ["test(a=1,c=3)"])
    }

    func testInlineScriptAndUnclosedTagBoundaries() {
        let source = "字👋[emb exp=\"a[0]\"]e\u{301}][iscript]a[1]=3\n[endscript]終[unclosed"
        XCTAssertEqual(summary(source), ["text(val=字👋)", "emb(exp=a[0])", "text(val=e\u{301}])",
                                         "iscript()", "text(val=a[1]=3)", "endscript()", "text(val=終)"])
    }

    func testCommentsLabelsSpeakerAndLeadingUnderscore() {
        let source = "#yuko:smile\n_  leading spaces[r]\n;comment\n*lbl|Title\n/*\nhidden\n*/\nshown"
        XCTAssertEqual(summary(source), [
            "chara_ptext(name=yuko,face=smile)",
            "text(val=  leading spaces)",
            "r()",
            "label(line=3,index=3,label_name=lbl,val=Title)",
            "text(val=shown)",
        ])
        let scenario = KAGParser().parse(source)
        XCTAssertEqual(scenario.labels["lbl"], 3)
    }

    func testIscriptBodyIsRawText() {
        XCTAssertEqual(summary("[iscript]\nvar a = [1,2]; f.x = a[0];\n[endscript]"),
                       ["iscript()", "text(val=var a = [1,2]; f.x = a[0];)", "endscript()"])
    }

    func testNestedBracketsInsideTag() {
        XCTAssertEqual(summary("[emb exp=\"f.arr[0]\"]text"), ["emb(exp=f.arr[0])", "text(val=text)"])
    }

    func testNestedIfDepth() {
        let tags = KAGParser().parse("[if exp=a]\n[if exp=b]\n[else]\n[endif]\n[elsif exp=c]\n[endif]").tags
        XCTAssertEqual(tags.map { $0.pm["deep_if"] ?? "" }, ["1", "2", "2", "2", "1", "1"])
    }

    func testFixtureMacroFile() throws {
        let assets = try Fixtures.demoAssets()
        let text = try XCTUnwrap(assets.text(for: "scenario/ALL/pre/macro_bace.ks"))
        let scenario = KAGParser().parse(text, name: "ALL/pre/macro_bace.ks")
        let names = scenario.tags.map { $0.name }
        XCTAssertEqual(Array(names.prefix(12)), ["macro", "p", "cm", "endmacro", "macro", "l", "r", "endmacro", "macro", "font", "chara_ptext", "endmacro"])
        let jump = try XCTUnwrap(scenario.tags.first { $0.name == "jump" })
        XCTAssertEqual(jump.pm["storage"], "%str")
        XCTAssertEqual(jump.pm["target"], "%tg")
        XCTAssertEqual(jump.line, 8)
        let script = scenario.tags.filter { $0.name == "text" }.map { $0.val }
        XCTAssertEqual(script.first, "if(!mp.st){mp.str=f.ks;} else {mp.str=mp.st+'.ks'; f.ks=mp.str;}")
        let ptext = try XCTUnwrap(scenario.tags.first { $0.name == "ptext" })
        XCTAssertEqual(ptext.pm.keys, ["layer", "text", "size", "x", "y", "color"])
        let layer = scenario.tags.filter { $0.name == "chara_layer" }
        XCTAssertEqual(layer.map { $0.pm["zindex"] ?? "" }, ["10", "15", "20"])
    }

    func testFixtureScene1LabelsAndUnits() throws {
        let assets = try Fixtures.demoAssets()
        let text = try XCTUnwrap(assets.text(for: "scenario/demo/scene1.ks"))
        let scenario = KAGParser().parse(text, name: "demo/scene1.ks")
        XCTAssertEqual(scenario.labels, ["start": 0, "menu": 11, "input_test": 15, "after_input": 20])
        let line7 = scenario.tags.filter { $0.line == 7 }.map { $0.name }
        XCTAssertEqual(line7, ["text", "name", "text", "p_"])
        XCTAssertEqual(scenario.tags[7].val, "こんにちは、")
    }

    func testJavaScriptPropertyOrder() {
        var pm = KAGParams()
        pm["b"] = "1"
        pm["10"] = "x"
        pm["a"] = "2"
        pm["2"] = "y"
        XCTAssertEqual(pm.keys, ["2", "10", "b", "a"])
        pm["b"] = nil
        XCTAssertEqual(pm.keys, ["2", "10", "a"])
        let edge = KAGParams([("a", ""), ("+1", ""), ("01", ""), ("4294967295", ""),
                              ("4294967294", ""), ("0", ""), ("２", "")])
        XCTAssertEqual(edge.keys, ["0", "4294967294", "a", "+1", "01", "4294967295", "２"])
    }

    func testLiteralAndDynamicParameters() {
        var pm = KAGParams([("a", "20%"), ("b", "x&y"), ("c", "")])
        XCTAssertFalse(pm.containsEntity)
        pm["a"] = "&f.a"
        XCTAssertTrue(pm.containsEntity)
        pm["a"] = nil
        pm["b"] = "%part|fallback"
        XCTAssertTrue(pm.containsEntity)
    }

    func testJSNumberParsing() {
        XCTAssertEqual(JSNumber.parseInt("0xff"), 255)
        XCTAssertEqual(JSNumber.parseInt("12px"), 12)
        XCTAssertEqual(JSNumber.parseInt(" -7 "), -7)
        XCTAssertNil(JSNumber.parseInt("abc"))
        XCTAssertEqual(JSNumber.parseFloat("0.5s"), 0.5)
        XCTAssertEqual(JSNumber.parseFloat("1e3"), 1000)
        XCTAssertEqual(JSNumber.parseFloat("-0")?.sign, .minus)
        XCTAssertEqual(JSNumber.parseFloat("+0020"), 20)
        XCTAssertEqual(JSNumber.parseFloat("0xff"), 0)
        XCTAssertEqual(JSNumber.parseInt("-0042"), -42)
    }
}
