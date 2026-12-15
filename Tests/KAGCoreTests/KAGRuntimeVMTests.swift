#if canImport(JavaScriptCore)
import XCTest
@testable import KAGCore

final class KAGRuntimeVMTests: XCTestCase {
    private func makeVM(_ files: [String: String], images: [String: (Int, Int)] = [:]) -> KAGRuntimeVM {
        let assets = MemoryAssets(files)
        for (path, size) in images {
            assets.add(path, data: MemoryAssets.png(width: size.0, height: size.1))
        }
        return KAGRuntimeVM(assets: assets)
    }

    private func text(_ vm: KAGRuntimeVM, _ index: Int = 0) -> String {
        vm.stage.fore.messages[index].plainText
    }

    // MARK: Demo fixture end-to-end

    func testDemoGameEndToEndWithTyranoTranslate() throws {
        let vm = KAGRuntimeVM(assets: try Fixtures.demoAssets())
        var errors: [String] = []
        vm.onLog = { level, message in if level == .error { errors.append(message) } }
        vm.start()

        XCTAssertEqual(errors, [])
        XCTAssertNotNil(vm.translator, "[loadjs storage=translate/main.js] must enable TyranoTranslate")
        // The [p] wait runs inside the body of [p_], defined in ALL/pre/macro_bace.ks: like Tyrano's
        // nextOrderWithIndex(map_obj.index, map_obj.storage), the current scenario is the macro file
        // and the macro frame remembers the calling scene.
        XCTAssertEqual(vm.currentScenario, "ALL/pre/macro_bace.ks")
        XCTAssertEqual(vm.macroStack.last?.storage, "demo/scene1.ks")
        XCTAssertEqual(vm.waitState, .click)
        XCTAssertEqual(text(vm), "Hello, Viajero.")
        XCTAssertEqual(vm.backlog.entries.map { $0.text }, ["Hello, Viajero."])
        XCTAssertEqual(vm.engine.evaluateString("f.ks"), "demo/scene1.ks")
        XCTAssertEqual(vm.engine.evaluateString("sf.config.bgm"), "3")

        let chara = try XCTUnwrap(vm.stage.fore.layers[0].charas.first)
        XCTAssertTrue(vm.stage.fore.layers[0].visible)
        XCTAssertEqual(chara.name, "hero")
        XCTAssertEqual(chara.x, 50)
        XCTAssertEqual(chara.y, 0)
        XCTAssertEqual(chara.width, 1500)
        XCTAssertEqual(chara.height, 1600)
        XCTAssertEqual(chara.base.key, "fgimage/demo/base.png")
        XCTAssertEqual(chara.sortedParts.map { $0.part }, ["eyes", "mouth", "coat"])
        XCTAssertEqual(chara.sortedParts.map { $0.zIndex }, [10, 15, 20])

        let blend = try XCTUnwrap(vm.stage.layerModes.first)
        XCTAssertEqual(blend.mode, "overlay")
        XCTAssertEqual(blend.image?.key, "fgimage/demo/effect/evening_ovlay.png")

        let ptext = try XCTUnwrap(vm.stage.fore.layers[1].ptexts.first, "[tx_img] expands %tx1/%sz after mp mutation in [iscript]")
        XCTAssertEqual(ptext.text, "Demo Engine Ready")
        XCTAssertEqual(ptext.font.size, 30)
        XCTAssertEqual(ptext.x, 880)
        XCTAssertEqual(ptext.y, 120)
        XCTAssertFalse(vm.stage.fore.layers[1].visible, "[ptext] does not show a hidden layer (Tyrano parity)")

        vm.tap()
        XCTAssertTrue(vm.isStrongStop)
        XCTAssertEqual(text(vm), "")
        XCTAssertEqual(vm.stage.free.buttons.count, 1)
        let b1 = vm.stage.free.buttons[0]
        XCTAssertEqual(b1.names, ["b1"])
        XCTAssertEqual(b1.graphic?.key, "image/demo/btn_next.png")
        XCTAssertEqual(b1.enterImage?.key, "image/demo/btn_next_.png")
        XCTAssertNil(b1.tip, "cond=\"mp.pos=='static'\" is false outside a macro call with pos")

        vm.clickButton(id: b1.id)
        XCTAssertTrue(vm.isStrongStop)
        let edit = try XCTUnwrap(vm.stage.free.edits.first)
        XCTAssertEqual(edit.name, "f.player.name")
        XCTAssertEqual(edit.rect, KAGRect(x: 900, y: 649, width: 420, height: 42))
        let next = try XCTUnwrap(vm.stage.free.buttons.first)
        XCTAssertEqual(next.target, "*after_input")

        vm.updateEdit(id: edit.id, text: "Ana")
        vm.clickButton(id: next.id)
        XCTAssertEqual(vm.engine.evaluateString("f.player.name"), "Ana")
        XCTAssertTrue(vm.stage.layerModes.isEmpty)
        XCTAssertEqual(vm.currentScenario, "ALL/pre/macro_bace.ks", "waiting at [p] inside [p_]")
        XCTAssertEqual(vm.macroStack.last?.storage, "demo/scene2.ks")
        XCTAssertEqual(text(vm), "This is a secondary scene for Ana that must auto-translate to neutral Spanish.")
        XCTAssertEqual(vm.backlog.count, 2)

        vm.tap()
        XCTAssertEqual(vm.currentScenario, "demo/scene1.ks")
        XCTAssertTrue(vm.isStrongStop)
        XCTAssertEqual(vm.stage.free.buttons.count, 1)
    }

    func testDemoGameWithCP1252SpanishPatch() throws {
        let vm = KAGRuntimeVM(assets: try Fixtures.demoAssets(withPatch: true))
        vm.start()
        XCTAssertEqual(text(vm), "¡Hola, Viajero! ¿Qué tal funciona la codificación ANSI en español?")
        vm.tap()
        XCTAssertTrue(vm.isStrongStop)
        XCTAssertEqual(vm.stage.free.buttons.count, 1, "[jump/ tg=*menu] falls back to f.ks for the storage")
    }

    // MARK: Flow control

    func testIfElsifElseNesting() {
        let vm = makeVM(["scenario/first.ks": """
        [eval exp="f.a = 2"]
        [if exp="f.a == 1"]
        one
        [elsif exp="f.a == 2"]
        [if exp="false"]
        inner-false
        [else]
        two
        [endif]
        [else]
        other
        [endif]
        end[s]
        """])
        vm.start()
        XCTAssertEqual(text(vm), "twoend")
        XCTAssertTrue(vm.ifStack.isEmpty)
        XCTAssertTrue(vm.isStrongStop)
    }

    func testCallReturnClearstackAndEndOfFile() {
        let vm = makeVM([
            "scenario/first.ks": "[call storage=\"sub.ks\" target=\"*sub\"]\nafter-call\n[call target=*local]\n[s]\n*local\n[clearstack]\nlocal[s]",
            "scenario/sub.ks": "*sub\nin-sub\n[return]",
        ])
        vm.start()
        XCTAssertEqual(text(vm), "in-subafter-calllocal")
        XCTAssertTrue(vm.callStack.isEmpty)
        XCTAssertTrue(vm.isStrongStop)
    }

    func testMacroParamsIscriptMutationAndDefaults() {
        let vm = makeVM(["scenario/first.ks": """
        [macro name="calc"]
        [iscript]
        mp.expp = "f.result = " + (Number(mp.a) * 2);
        mp.gr = mp.label || "none";
        [endscript]
        [eval exp=%expp]
        [emb exp="'gr=' + mp.gr + ' non=' + (mp.non === undefined)"]
        [ptext layer=0 text=%missing|fallback x=1 y=2]
        [ptext layer=0 text=%a|zero x=1 y=2]
        [endmacro]
        [calc a=21]
        [s]
        """])
        vm.start()
        XCTAssertEqual(vm.engine.evaluateString("f.result"), "42")
        XCTAssertEqual(text(vm), "gr=none non=true")
        XCTAssertEqual(vm.stage.fore.layers[0].ptexts.map { $0.text }, ["fallback", "21"])
        XCTAssertTrue(vm.macroStack.isEmpty)
    }

    func testStarParameterInheritance() {
        let vm = makeVM(["scenario/first.ks": """
        [macro name="inner"][emb exp="mp.color + '/' + mp.size"][endmacro]
        [macro name="outer"][inner * size=12][endmacro]
        [outer color=red size=10]
        [s]
        """])
        vm.start()
        XCTAssertEqual(text(vm), "red/12")
    }

    func testPluginStillReceivesTagMetadata() {
        let vm = makeVM([
            "scenario/first.ks": "[plugin name=demo custom=42][s]",
            "others/plugin/demo/init.ks": "[eval exp=\"f.plugin = mp._tag + '/' + mp.custom\"][return]",
        ])
        vm.start()
        XCTAssertEqual(vm.engine.evaluateString("f.plugin"), "plugin/42")
    }

    func testAmpersandExpressionsAndCond() {
        let vm = makeVM(["scenario/first.ks": """
        [eval exp="f.vol = 3"]
        [ptext layer=0 text=&f.vol*20 x=0 y=0]
        [ptext layer=0 text="skipped" cond="f.vol == 0" x=0 y=0]
        [ptext layer=0 text="kept" cond="f.vol == 3" x=0 y=0]
        [ptext layer=0 text="loose" cond="f.vol" x=0 y=0]
        [s]
        """])
        vm.start()
        XCTAssertEqual(vm.stage.fore.layers[0].ptexts.map { $0.text }, ["60", "kept"], "cond uses `== true` (3 == true is false)")
    }

    func testFontStatsAndDynamicResize() {
        let vm = makeVM(["scenario/first.ks": """
        [font size=40 color=0xff0000]big[resetfont]normal[deffont size=20][resetfont]small
        [iscript]
        TG.stat.font.size = 50;
        [endscript]
        huge[s]
        """])
        vm.start()
        let runs = vm.stage.fore.messages[0].runs
        XCTAssertEqual(runs.map { $0.text }, ["big", "normal", "small", "huge"])
        XCTAssertEqual(runs.map { $0.font.size }, [40, 27, 20, 50])
        XCTAssertEqual(runs[0].font.color, KAGColor(rgb: 0xFF0000))
        XCTAssertEqual(vm.engine.evaluateString("TG.stat.default_font.size"), "20")
    }

    func testClearvarAndClearsysvar() {
        let vm = makeVM(["scenario/first.ks": """
        [eval exp="f.a = 1; f.b = 2; tf.c = 3; sf.d = 4"]
        [clearvar exp="f.a"]
        [l]
        [clearvar]
        [l]
        [eval exp="sf.e = 5"]
        [clearsysvar]
        [s]
        """])
        vm.start()
        XCTAssertEqual(vm.engine.gameVariablesJSON(), "{\"b\":2}")
        vm.tap()
        XCTAssertEqual(vm.engine.gameVariablesJSON(), "{}")
        XCTAssertEqual(vm.engine.evaluateString("typeof tf.c"), "undefined")
        XCTAssertEqual(vm.engine.evaluateString("typeof tf.system"), "object")
        vm.tap()
        XCTAssertEqual(vm.engine.systemVariablesJSON(), "{}")
    }

    func testActivateTranslationRetranslatesScenariosCachedBeforeThePlugin() throws {
        // first.ks is parsed and cached before [loadjs translate/main.js] activates the dictionary;
        // its macro body must not stay in the source language, and the longer translation
        // (2 tags -> 4) must not break the positions the interpreter holds in that file.
        let config = #"{"translate": {"file": "dict.json", "macro": [], "langs": ["es-419", "en-US"]}}"#
        let dictionary = #"""
        {"text": [{"key": "こんにちは[p]", "en-US": "Hello[p]", "es-419": "Hola,[r]amigo[p]"}],
         "chara": [], "hint": [], "graphic": [], "eval": [], "branch": [], "script": []}
        """#
        let first = """
        [macro name="greet"]
        こんにちは[p]
        [endmacro]
        [loadjs storage="translate/main.js"]
        [s]
        [greet]
        [s]
        """
        let vm = makeVM([
            "others/translate/assets/config.json": config,
            "others/translate/assets/dict.json": dictionary,
            "scenario/first.ks": first,
        ])
        vm.start()
        XCTAssertNotNil(vm.translator)
        let cached = try XCTUnwrap(vm.scenarioCache["first.ks"])
        XCTAssertFalse(cached.tags.contains { $0.name == "text" && $0.val == "こんにちは" }, "no untranslated copy stays cached")
        XCTAssertTrue(cached.tags.contains { $0.name == "text" && $0.val == "amigo" })
        XCTAssertTrue(text(vm).contains("Hola,"))
        XCTAssertTrue(text(vm).contains("amigo"))
        vm.tap()
        XCTAssertTrue(vm.isStrongStop, "the macro returned to the remapped [greet] and reached the final [s]")
        XCTAssertFalse(vm.halted)
        XCTAssertEqual(vm.currentScenario, "first.ks")
    }

    func testSystemVariablesAreSerialisedOncePerRun() {
        let vm = makeVM(["scenario/first.ks": "[eval exp=\"sf.a = 1\"][eval exp=\"sf.b = 2\"][eval exp=\"sf.c = 3\"][s]"])
        var payloads: [String] = []
        vm.onSystemVariablesChanged = { payloads.append($0) }
        vm.start()
        XCTAssertEqual(payloads.count, 1, "sf is serialised when the run loop goes idle, not after every [eval]")
        XCTAssertEqual(payloads.last, vm.engine.systemVariablesJSON())
        XCTAssertTrue(payloads.last?.contains("\"c\":3") ?? false)

        let perf = vm.performance
        XCTAssertGreaterThanOrEqual(perf.tags, 4)
        XCTAssertGreaterThanOrEqual(perf.scriptCalls, 3)
        XCTAssertEqual(perf.scenarioLoads, 1)
        vm.resetPerformanceCounters()
        XCTAssertEqual(vm.performance.tags, 0)
        XCTAssertEqual(vm.performance.scriptCalls, 0)
    }

    func testBacklogNologPushlogAndJoin() {
        let vm = makeVM(["scenario/first.ks": "[pushlog text=\"a\"][nolog]hidden[endnolog]shown[emb exp=\"'!'\"][p]next[s]"])
        vm.start()
        XCTAssertEqual(vm.backlog.entries.map { $0.text }, ["a", "shown!"])
        vm.tap()
        XCTAssertEqual(vm.backlog.entries.map { $0.text }, ["a", "shown!", "next"])
        XCTAssertEqual(text(vm), "next", "[p] clears the message layer on the next instruction")
        XCTAssertEqual(vm.engine.evaluateString("tf.system.backlog.length"), "3")
    }

    // MARK: Characters

    func testCompositeCharacterPartsAndAutoPosition() throws {
        let vm = makeVM(["scenario/first.ks": """
        [chara_new name="c" storage="base.png"]
        [chara_layer name="c" part="eyes" id="a" storage="eyes.png" zindex=5]
        [chara_layer name="c" part="eyes" id="b" storage="eyes2.png"]
        [chara_layer name="c" part="mouth" id="a" storage="mouth.png" zindex=3]
        [chara_show name="c" time=0]
        [chara_part name="c" eyes="b" mouth_zindex=9]
        [chara_part name="c" mouth="00.png" allow_storage=true]
        [s]
        """], images: ["fgimage/base.png": (300, 400), "fgimage/eyes.png": (300, 400), "fgimage/eyes2.png": (300, 400),
                       "fgimage/mouth.png": (300, 400), "fgimage/00.png": (1, 1)])
        vm.start()
        let chara = try XCTUnwrap(vm.stage.fore.layers[0].charas.first)
        XCTAssertEqual(chara.x, 650)
        XCTAssertEqual(chara.y, 500)
        let parts = Dictionary(uniqueKeysWithValues: chara.parts.map { ($0.part, $0) })
        XCTAssertEqual(parts["eyes"]?.image?.key, "fgimage/eyes2.png")
        XCTAssertEqual(parts["eyes"]?.zIndex, 5)
        XCTAssertEqual(parts["mouth"]?.image?.key, "fgimage/00.png")
        XCTAssertEqual(parts["mouth"]?.zIndex, 3)
        XCTAssertEqual(chara.sortedParts.map { $0.part }, ["mouth", "eyes"])
    }

    // MARK: sleepgame / awakegame

    func testSleepgameAwakegameRestoresFullState() {
        let vm = makeVM([
            "scenario/first.ks": """
            [eval exp="f.v = 1; tf.t = 'before'"]
            [bg storage="a.png" time=0]
            before[l]
            [sleepgame storage="menu.ks"]
            after-awake[s]
            """,
            "scenario/menu.ks": """
            [eval exp="f.v = 2; tf.t = 'menu'"]
            [bg storage="b.png" time=0]
            in-menu
            [awakegame]
            """,
        ], images: ["bgimage/a.png": (16, 9), "bgimage/b.png": (16, 9)])
        vm.start()
        XCTAssertEqual(text(vm), "before")
        vm.tap()
        XCTAssertEqual(vm.currentScenario, "first.ks")
        XCTAssertEqual(text(vm), "beforeafter-awake")
        XCTAssertEqual(vm.stage.fore.background.image?.key, "bgimage/a.png", "layers come back from the snapshot")
        XCTAssertEqual(vm.engine.evaluateString("f.v"), "2", "variable_over=true keeps f changes")
        XCTAssertEqual(vm.engine.evaluateString("tf.t"), "before", "tf is restored from before the sleep")
        XCTAssertTrue(vm.isStrongStop)
    }

    // MARK: Save / load

    func testSaveLoadRoundTripThroughSaveStore() throws {
        let files = [
            "scenario/first.ks": """
            [eval exp="f.score = 10"]
            [chara_new name="a" storage="a.png"]
            [chara_show name="a" left=100 top=0 time=0]
            [macro name="hi"]Hello[p][endmacro]
            [hi]
            World[s]
            """,
        ]
        let images = ["fgimage/a.png": (200, 400)]
        let vm = makeVM(files, images: images)
        vm.start()
        XCTAssertEqual(text(vm), "Hello")
        XCTAssertEqual(vm.waitState, .click)

        let dir = try Fixtures.temporaryDirectory()
        let store = try SaveStore(directory: dir)
        try store.save(vm.makeSnapshot(), slot: 7, thumbnailPNG: MemoryAssets.png(width: 4, height: 4))
        XCTAssertEqual(store.slots[7].title, "Hello")

        let restored = makeVM(files, images: images)
        restored.restore(try store.load(slot: 7))
        XCTAssertEqual(text(restored), "Hello")
        XCTAssertEqual(restored.waitState, .click)
        XCTAssertEqual(restored.engine.evaluateString("f.score"), "10")
        XCTAssertEqual(restored.stage.fore.layers[0].charas.first?.x, 100)
        XCTAssertEqual(restored.macroStack.count, 1, "the macro call frame (and its mp) survives the save")
        restored.tap()
        XCTAssertEqual(text(restored), "World")
        XCTAssertTrue(restored.isStrongStop)
    }

    func testSaveAtStrongStopResumesStopped() throws {
        let files = ["scenario/first.ks": "[button graphic=\"b.png\" target=\"*go\" x=1 y=2]\n[s]\n*go\nwent[s]"]
        let images = ["image/b.png": (10, 10)]
        let vm = makeVM(files, images: images)
        vm.start()
        let snapshot = vm.makeSnapshot()
        XCTAssertEqual(snapshot.runtime.resumeMode, "stop")
        let restored = makeVM(files, images: images)
        restored.restore(snapshot)
        XCTAssertTrue(restored.isStrongStop)
        let button = try XCTUnwrap(restored.stage.free.buttons.first)
        restored.clickButton(id: button.id)
        XCTAssertEqual(text(restored), "went")
    }

    // MARK: Buttons

    func testStageBatchingKeepsMenuContentsAndOnlyRefreshesEachLayerOnce() {
        let script = (0..<500).map { "[button name=b\($0) x=\($0)]" }.joined(separator: "\n")
            + "\n[button fix=true][clickable width=100 height=80][button_ex name=b3 disable=true][s]"
        let assets = MemoryAssets(["scenario/first.ks": script])
        let immediate = KAGRuntimeVM(assets: assets)
        var options = KAGRuntimeVM.Options()
        options.coalesceStageUpdates = true
        let batched = KAGRuntimeVM(assets: assets, options: options)
        var before = 0
        immediate.stageDriver = { event, done in
            if case .freeLayer = event { before += 1 }
            done()
        }
        var events: [StageEvent] = []
        batched.stageDriver = { event, done in events.append(event); done() }
        immediate.start()
        batched.start()
        XCTAssertEqual(before, 502)
        XCTAssertEqual(events, [.rebuild, .freeLayer, .fixLayer])
        XCTAssertEqual(batched.stage, immediate.stage)
        XCTAssertEqual(batched.stage.free.buttons.count, 500)
        XCTAssertEqual(batched.stage.free.buttons[3].disableExp, "true")
        XCTAssertEqual(batched.performance.coalescedUpdates, 502)
        XCTAssertTrue(batched.isStrongStop)
        batched.resetPerformanceCounters()
        XCTAssertEqual(batched.performance.coalescedUpdates, 0)
        batched.startTag("clearfix", KAGParams())
        XCTAssertEqual(events.last, .fixLayer)
        XCTAssertEqual(events.count, 4, "outside run(), refreshes are immediate")
    }

    func testStageBatchingPreservesAnimationStartAndFlushesBeforeSaveAndWait() {
        var options = KAGRuntimeVM.Options()
        options.coalesceStageUpdates = true
        let vm = KAGRuntimeVM(assets: MemoryAssets(["scenario/first.ks": """
        [button name=b x=7][button x=1][anim name=b left=33 time=125][wa]
        [button fix=true][showsave][button fix=true][wait time=42]
        [clickable width=5 height=5][s]
        """]), options: options)
        var startX: Double?
        var fixed = 0
        var clicks = 0
        var resume: (() -> Void)?
        vm.stageDriver = { [unowned vm] event, done in
            switch event {
            case .freeLayer:
                startX = vm.stage.free.buttons.first?.x
                clicks = vm.stage.free.clickables.count
            case .fixLayer:
                fixed = vm.stage.fix.buttons.count
            case .animate(let request):
                XCTAssertEqual(startX, 7)
                XCTAssertEqual(request.targets.first?.to.x, 33)
                XCTAssertEqual(request.duration, 125)
                resume = done
                return
            default: break
            }
            done()
        }
        var savedCount: Int?
        vm.uiDriver = { request, done in
            if case .showSave = request { savedCount = fixed }
            done(.done)
        }
        vm.timerDriver = { ms, done in
            XCTAssertEqual(ms, 42)
            XCTAssertEqual(fixed, 2)
            resume = done
        }
        vm.start()
        XCTAssertEqual(vm.waitState, .animation)
        resume?()
        XCTAssertEqual(savedCount, 1)
        XCTAssertEqual(vm.waitState, .timer)
        XCTAssertEqual(fixed, 2)
        XCTAssertEqual(clicks, 0)
        resume?()
        XCTAssertEqual(clicks, 1)
        XCTAssertTrue(vm.isStrongStop)
    }

    func testStageBatchingPreservesFadeAndTransitionSources() {
        let assets = MemoryAssets(["scenario/first.ks": """
        [image storage=a.png layer=0][image storage=a.png layer=0]
        [image storage=b.png layer=0 time=200 wait=false]
        [freeimage layer=0][image storage=b.png layer=0][trans time=150][s]
        """])
        for file in ["a.png", "b.png"] {
            assets.add("fgimage/" + file, data: MemoryAssets.png(width: 10, height: 8))
        }
        var options = KAGRuntimeVM.Options()
        options.coalesceStageUpdates = true
        let vm = KAGRuntimeVM(assets: assets, options: options)
        var frames: [[String]] = []
        var durations: [Double] = []
        vm.stageDriver = { [unowned vm] event, done in
            if case .layer(let name, let duration) = event {
                frames.append(vm.stage.fore.layers.first { $0.name == name }?.images.map { $0.image.key } ?? [])
                durations.append(duration)
            } else if case .transition = event {
                XCTAssertEqual(frames.count, 3)
            }
            done()
        }
        vm.start()
        let a = "fgimage/a.png", b = "fgimage/b.png"
        XCTAssertEqual(frames, [[a, a], [a, a, b], [b]])
        XCTAssertEqual(durations, [0, 200, 0])
        XCTAssertTrue(vm.isStrongStop)
    }

    func testBatchedInstantTextAndTypewriterStaySeparate() {
        var options = KAGRuntimeVM.Options()
        options.coalesceStageUpdates = true
        let vm = KAGRuntimeVM(assets: MemoryAssets(["scenario/first.ks": """
        [nowait]one[l][er]two[r]three[endnowait]four[s]
        """]), options: options)
        var rendered: [String] = []
        var finish: (() -> Void)?
        vm.stageDriver = { [unowned vm] event, done in
            if case .messageText(let i) = event {
                let m = vm.stage.fore.messages[i]
                rendered.append(String(m.plainText.prefix(m.revealed)))
            } else if case .typeText(_, let from, let to, _) = event {
                XCTAssertEqual(from, 9)
                XCTAssertEqual(to, 13)
                finish = done
                return
            }
            done()
        }
        vm.start()
        XCTAssertEqual(rendered, ["one"])
        vm.tap()
        XCTAssertEqual(rendered, ["one", "two\nthree"])
        XCTAssertEqual(vm.waitState, .text)
        finish?()
        XCTAssertTrue(vm.isStrongStop)
    }

    func testScriptTagDrainPreservesFIFOIncludingReentrantEnqueues() {
        let vm = makeVM(["scenario/first.ks": """
        [iscript]
        var ftag = TYRANO.kag.ftag;
        ftag.startTag('eval', { exp: "TYRANO.kag.ftag.startTag('locate', {x:'3'})" });
        ftag.startTag('locate', {x:'2', y:'4'});
        [endscript]
        [s]
        """])
        vm.start()
        XCTAssertEqual(vm.locateX, 3)
        XCTAssertEqual(vm.locateY, 4)
        XCTAssertTrue(vm.pendingScriptTags.isEmpty)
        XCTAssertTrue(vm.isStrongStop)
    }

    func testButtonExTipFixRoleAndClick() throws {
        let vm = makeVM(["scenario/first.ks": """
        [button name="b1" graphic="btn.png" target="*go" x=10 y=20]
        [button_ex name="b1" tip="tip.png" tip_pos="static" tip_x=900 tip_y=240]
        [button name="menu" graphic="btn.png" role="backlog" x=0 y=0]
        [s]
        *go
        went[s]
        """], images: ["image/btn.png": (220, 56), "image/tip.png": (260, 44)])
        var requests: [UIRequest] = []
        vm.uiDriver = { request, done in
            requests.append(request)
            done(.done)
        }
        vm.start()
        let b1 = try XCTUnwrap(vm.stage.free.buttons.first)
        XCTAssertEqual(b1.tip?.x, 900)
        XCTAssertEqual(b1.tip?.y, 240)
        XCTAssertEqual(b1.tip?.position, "static")
        XCTAssertEqual(b1.frame, KAGRect(x: 10, y: 20, width: 220, height: 56))
        let fix = try XCTUnwrap(vm.stage.fix.buttons.first)
        XCTAssertTrue(fix.fix)

        vm.setButtonHighlighted(id: b1.id, highlighted: true)
        XCTAssertEqual(vm.stage.activeTipButton, b1.id)
        vm.setButtonHighlighted(id: b1.id, highlighted: false)
        XCTAssertNil(vm.stage.activeTipButton)

        vm.clickButton(id: fix.id)
        XCTAssertTrue(requests.contains(.showBacklog))
        XCTAssertTrue(vm.isStrongStop, "role buttons do not move the scenario")

        vm.clickButton(id: b1.id)
        XCTAssertEqual(text(vm), "went")
    }

    func testTypewriterWaitsForRendererAndTapCompletes() {
        let vm = makeVM(["scenario/first.ks": "slow text[l]done[s]"])
        var pending: (() -> Void)?
        var events: [StageEvent] = []
        vm.stageDriver = { event, done in
            events.append(event)
            if case .typeText = event {
                pending = done
            } else if case .completeTyping = event {
                let finish = pending
                pending = nil
                finish?()
            } else {
                done()
            }
        }
        vm.start()
        XCTAssertEqual(vm.waitState, .text)
        XCTAssertTrue(events.contains(.typeText(index: 0, from: 0, to: 9, msPerChar: 30)))
        vm.tap()
        XCTAssertEqual(vm.waitState, .click, "the first tap completes the typewriter, then [l] waits")
        vm.tap()
        XCTAssertEqual(vm.waitState, .text)
        vm.tap()
        XCTAssertEqual(text(vm), "slow textdone")
        XCTAssertTrue(vm.isStrongStop)
    }

    func testDialogConfirmCancelBranch() {
        let vm = makeVM(["scenario/first.ks": """
        [dialog type="confirm" text="Sure?" target="*ok" target_cancel="*cancel"]
        *ok
        ok[s]
        *cancel
        cancel[s]
        """])
        vm.uiDriver = { request, done in
            if case .dialog(let dialog) = request {
                XCTAssertEqual(dialog.text, "Sure?")
                done(.confirmed(false))
            } else {
                done(.done)
            }
        }
        vm.start()
        XCTAssertEqual(text(vm), "cancel")
    }
}
#endif
