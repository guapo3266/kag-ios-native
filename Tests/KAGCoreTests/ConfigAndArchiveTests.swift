import XCTest
@testable import KAGCore

final class TJSConfigTests: XCTestCase {
    func testFixtureConfig() throws {
        let assets = try Fixtures.demoAssets()
        let config = TJSConfig.parse(try XCTUnwrap(assets.text(for: "system/Config.tjs")))
        XCTAssertEqual(config.scWidth, 1600)
        XCTAssertEqual(config.scHeight, 900)
        XCTAssertEqual(config.configSaveSlotNum, 100)
        XCTAssertEqual(config.maxBackLogNum, 150)
        XCTAssertEqual(config.defaultFontSize, 27)
        XCTAssertEqual(config.title, "KAGSampleApp")
        XCTAssertEqual(config.projectID, "KAGSampleApp")
        XCTAssertEqual(config["ScreenRatio"], "fix")
        XCTAssertEqual(config["configLeft"], "-1")
        XCTAssertEqual(config["mw"], "960-32")
        XCTAssertEqual(config.messageWidth, 928)
        XCTAssertEqual(config.messageHeight, 608)
        XCTAssertEqual(config["defaultChEffectSpeed"], "0.2s")
        XCTAssertEqual(config["unReadTextSkip"], "false")
        XCTAssertTrue(config.userFace.hasPrefix("YuMincho, YuKyokasho Yoko"))
        XCTAssertFalse(config.userFace.contains("\""))
        XCTAssertEqual(config["scPositionX.l"], "scPositionX.left")
    }

    func testSyntheticConfigMatchesFixture() throws {
        let synthetic = TJSConfig.parse(Fixtures.syntheticConfig)
        XCTAssertEqual(synthetic.scWidth, 1600)
        XCTAssertEqual(synthetic.defaultFontSize, 27)
        // The typed accessors fall back to 1600/27, so also check the values were really parsed.
        XCTAssertEqual(synthetic["scWidth"], "1600")
        XCTAssertEqual(synthetic["defaultFontSize"], "27")
        XCTAssertEqual(synthetic.scHeight, 900)
        XCTAssertEqual(synthetic["ScreenRatio"], "fix")
        XCTAssertEqual(synthetic.userFace, "Test Serif, Test Sans")
        XCTAssertEqual(synthetic.chSpeed, 25)
        XCTAssertEqual(synthetic["mw"], "960-32")
        XCTAssertEqual(synthetic.messageWidth, 928)
        XCTAssertEqual(synthetic.messageHeight, 608)
        XCTAssertEqual(synthetic.title, "Synthetic Test Game")
        XCTAssertEqual(synthetic.maxBackLogNum, 120)
        // Header and `//` comment lines are not settings.
        XCTAssertNil(synthetic["[Screen]"])
        XCTAssertFalse(synthetic.values.keys.contains { $0.hasPrefix("//") || $0.hasPrefix("[") })
    }

    func testArithmetic() {
        XCTAssertEqual(TJSConfig.evaluateArithmetic("960-32"), 928)
        XCTAssertEqual(TJSConfig.evaluateArithmetic("(640 - 32) * 2 / 4"), 304)
        XCTAssertNil(TJSConfig.evaluateArithmetic("abc"))
    }
}

final class TextDecodingTests: XCTestCase {
    func testCP1252Spanish() {
        let bytes: [UInt8] = [0xA1, 0x48, 0x6F, 0x6C, 0x61, 0x21, 0x20, 0xBF, 0x51, 0x75, 0xE9, 0x3F, 0x20, 0x65, 0x73, 0x70, 0x61, 0xF1, 0x6F, 0x6C]
        let result = KAGTextDecoder.decode(Data(bytes))
        XCTAssertEqual(result.encoding, .cp1252)
        XCTAssertEqual(result.text, "¡Hola! ¿Qué? español")
        XCTAssertFalse(result.text.contains("\u{FFFD}"))
    }

    func testUTF8WithBOM() {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("こんにちは\r\n[p]".utf8))
        XCTAssertEqual(KAGTextDecoder.decodeNormalized(data), "こんにちは\n[p]")
    }

    func testShiftJISJapanese() throws {
        let original = "こんにちは、世界。[p]テストです。"
        let sjis = try XCTUnwrap(original.data(using: .shiftJIS))
        let result = KAGTextDecoder.decode(sjis)
        XCTAssertEqual(result.encoding, .cp932)
        XCTAssertEqual(result.text, original)
    }

    func testUndefinedCP1252BytesNeverProduceReplacementCharacters() {
        let result = KAGTextDecoder.decodeCP1252([0x63, 0x61, 0x66, 0xE9, 0x81, 0x8D])
        XCTAssertFalse(result.strict)
        XCTAssertFalse(result.text.contains("\u{FFFD}"))
        XCTAssertTrue(result.text.hasPrefix("café"))
    }
}

final class PAKArchiveTests: XCTestCase {
    func testNormalizedAssetKeyAndFallbackPaths() {
        let canonical = "fgimage/demo/hero.face-01.png"
        for path in [canonical, "data/" + canonical, "/" + canonical, canonical + "/",
                     "  ./DaTa/FGIMAGE\\Demo//./hero.face-01.PNG  ",
                     "fgimage/demo/extra/../hero.face-01.png"] {
            XCTAssertEqual(AssetPath.normalize(path), canonical)
        }
        XCTAssertEqual(AssetPath.normalize("DATA/シーン/ÁRBOL.PNG"), "シーン/árbol.png")
        let assets = MemoryAssets(["bgm/theme.ogg": "source", "bgm/theme.m4a": "converted",
                                   "scenario/demo.ks": "scenario"])
        XCTAssertEqual(assets.text(for: "bgm/theme.ogg"), "source")
        XCTAssertEqual(assets.text(for: "bgm/theme"), "converted")
        XCTAssertEqual(assets.text(for: "scenario/demo"), "scenario")
    }

    func testWriteReadRoundTripWithNormalisationAndRemapping() throws {
        let dir = try Fixtures.temporaryDirectory()
        let url = dir.appendingPathComponent("test.pak")
        let png = MemoryAssets.png(width: 500, height: 1300)
        try PAKWriter.write([
            PAKWriter.Item(key: "scenario/first.ks", data: Data("[s]".utf8), kind: "scenario", realPath: "scenario/first.ks"),
            PAKWriter.Item(key: "fgimage/demo/Eyes.PNG", data: png, kind: "image", realPath: "fgimage/demo/Eyes.PNG",
                           geometry: ImageGeometry(origW: 1500, origH: 1600, cropX: 500, cropY: 200, cropW: 500, cropH: 1300)),
            PAKWriter.Item(key: "bgm/theme.m4a", data: Data(repeating: 7, count: 100), kind: "audio", realPath: "bgm/theme.m4a",
                           sourcePath: "bgm/theme.ogg"),
            PAKWriter.Item(key: "video/op.mp4", data: Data(repeating: 9, count: 300), kind: "video", realPath: "video/op.mp4"),
        ], to: url)

        let pak = try PAKArchive(url: url)
        XCTAssertEqual(pak.header.version, 1)
        XCTAssertEqual(pak.header.entryCount, 4)
        XCTAssertEqual(pak.count, 4)

        let eyes = try XCTUnwrap(pak.entry(for: "./data/FGIMAGE\\demo/eyes.png"))
        XCTAssertEqual(eyes.offset % 64, 0)
        XCTAssertEqual(eyes.geometry, ImageGeometry(origW: 1500, origH: 1600, cropX: 500, cropY: 200, cropW: 500, cropH: 1300))
        XCTAssertEqual(try pak.readData(eyes), png)

        let bgm = try XCTUnwrap(pak.entry(for: "bgm/theme.ogg"), ".ogg must resolve to the transcoded .m4a")
        XCTAssertEqual(bgm.key, "bgm/theme.m4a")
        XCTAssertEqual(bgm.sourcePath, "bgm/theme.ogg")
        let video = try XCTUnwrap(pak.resolve(storage: "op.webm", folder: "video"))
        XCTAssertEqual(video.key, "video/op.mp4")
        XCTAssertEqual(try pak.readData(video, range: 10..<20), Data(repeating: 9, count: 10))
        XCTAssertEqual(pak.text(for: "scenario/first.ks"), "[s]")
        XCTAssertNil(pak.entry(for: "missing.png"))
    }

    func testRejectsBadMagic() throws {
        let dir = try Fixtures.temporaryDirectory()
        let url = dir.appendingPathComponent("bad.pak")
        try Data(repeating: 0, count: 64).write(to: url)
        XCTAssertThrowsError(try PAKArchive(url: url))
    }

    func testCropFrameScalesWithDisplaySize() {
        let g = ImageGeometry(origW: 1500, origH: 1600, cropX: 500, cropY: 200, cropW: 500, cropH: 1300)
        XCTAssertTrue(g.isTrimmed)
        XCTAssertEqual(g.cropFrame(displayWidth: 1500, displayHeight: 1600), KAGRect(x: 500, y: 200, width: 500, height: 1300))
        XCTAssertEqual(g.cropFrame(displayWidth: 750, displayHeight: 800), KAGRect(x: 250, y: 100, width: 250, height: 650))
    }

    func testPatchZipOverlayDecodesCP1252Scenario() throws {
        let zip = try ZipArchive(url: Fixtures.patchZip)
        XCTAssertEqual(zip.entries.filter { !$0.isDirectory }.map { $0.path }, ["resources/app/data/scenario/demo/scene1.ks"])
        let assets = try Fixtures.demoAssets(withPatch: true)
        let scene = try XCTUnwrap(assets.text(for: "scenario/demo/scene1.ks"))
        XCTAssertTrue(scene.contains("¡Hola, [name]! ¿Qué tal funciona la codificación ANSI en español?[p_]"))
        XCTAssertFalse(scene.contains("\u{FFFD}"))
        XCTAssertFalse(scene.contains("こんにちは"), "the patch must override the original scene")
        let unpatched = try Fixtures.demoAssets()
        XCTAssertTrue(try XCTUnwrap(unpatched.text(for: "scenario/demo/scene1.ks")).contains("こんにちは"))
    }

    func testDirectoryProviderGeometryAndCaseInsensitivity() throws {
        let assets = try Fixtures.demoAssets()
        let base = try XCTUnwrap(assets.resolve(storage: "demo/base.png", folder: "fgimage"))
        XCTAssertEqual(base.geometry?.origW, 1500)
        XCTAssertEqual(base.geometry?.origH, 1600)
        XCTAssertNotNil(assets.entry(for: "scenario/all/PRE/Macro_Bace.ks"))
        let overlay = try XCTUnwrap(assets.resolve(storage: "demo/effect/evening_ovlay.png", folder: "image", fallbackFolders: ["fgimage"]))
        XCTAssertEqual(overlay.key, "fgimage/demo/effect/evening_ovlay.png")
    }

    /// Reads the container produced by `tools/pack_assets.py` in CI (`/tmp/demo_assets.pak`).
    func testPythonPackedContainerWhenAvailable() throws {
        let path = ProcessInfo.processInfo.environment["KAG_TEST_PAK"] ?? "/tmp/demo_assets.pak"
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("\(path) not found (run tools/pack_assets.py first)")
        }
        let pak = try PAKArchive(url: URL(fileURLWithPath: path))
        let base = try XCTUnwrap(pak.entry(for: "fgimage/demo/base.png"))
        XCTAssertEqual(base.geometry, ImageGeometry(origW: 1500, origH: 1600, cropX: 500, cropY: 200, cropW: 500, cropH: 1300))
        let pngData = try pak.readData(base)
        XCTAssertTrue(ImageHeader.isPNG(pngData))
        XCTAssertEqual(ImageHeader.dimensions(pngData)?.width, 500)
        XCTAssertEqual(ImageHeader.dimensions(pngData)?.height, 1300)
        let scene = try XCTUnwrap(pak.text(for: "scenario/demo/scene1.ks"))
        XCTAssertTrue(scene.contains("¡Hola, [name]! ¿Qué tal funciona la codificación ANSI en español?"))
        let empty = try XCTUnwrap(pak.entry(for: "fgimage/00.png"))
        XCTAssertEqual(empty.geometry?.cropW, 1)
        XCTAssertNotNil(pak.entry(for: "scenario/ALL/pre/macro_bace.ks"))
    }
}

final class BacklogAndSaveStoreTests: XCTestCase {
    func testBacklogRingBuffer() {
        let backlog = Backlog(capacity: 3)
        backlog.append(speaker: nil, text: "a")
        backlog.join("b")
        backlog.append(speaker: "Yuko", text: "c")
        backlog.append(speaker: nil, text: "d")
        backlog.append(speaker: nil, text: "e")
        XCTAssertEqual(backlog.entries.map { $0.text }, ["c", "d", "e"])
        XCTAssertEqual(backlog.entries.first?.speaker, "Yuko")
        backlog.join("!")
        XCTAssertEqual(backlog.last?.text, "e!")
        let big = Backlog(capacity: 150)
        for i in 0..<400 { big.append(speaker: nil, text: "\(i)") }
        XCTAssertEqual(big.count, 150)
        XCTAssertEqual(big.entries.first?.text, "250")
        XCTAssertEqual(big.entries.last?.text, "399")
    }

    func testSaveSlotsPagesLockDeleteAndThumbnail() throws {
        let dir = try Fixtures.temporaryDirectory()
        let store = try SaveStore(directory: dir, slotCount: 100, slotsPerPage: 10)
        XCTAssertEqual(store.pageCount, 10)
        XCTAssertEqual(store.slots(onPage: 9).map { $0.index }, Array(90..<100))

        let runtime = RuntimeState(
            scenario: "first.ks", index: 3, resumeMode: "no", callStack: [], ifStack: [], macroStack: [], macros: [:],
            fJSON: "{\"a\":1}", mpJSON: "{}", fontJSON: "{}", defaultFontJSON: "{}", charas: [:], jcharas: [:],
            charaConfig: CharaConfig(), keyframes: [:], chSpeed: "", isNowait: false, logWrite: true, title: "Demo",
            currentSaveStr: "Hola", currentMessageStr: "Hola", audio: AudioState(), dialogStyle: DialogStyle(),
            locateX: 0, locateY: 0, keyConfigEnabled: true, translationActive: false, stage: StageState(config: TJSConfig()))
        let snapshot = GameSnapshot(title: "Hola", date: Date(timeIntervalSince1970: 1_800_000_000), runtime: runtime)
        let thumb = MemoryAssets.png(width: 160, height: 90)
        try store.save(snapshot, slot: 42, thumbnailPNG: thumb)
        XCTAssertEqual(store.newestSlot, 42)
        XCTAssertEqual(store.slots[42].title, "Hola")
        XCTAssertTrue(store.slots[42].hasThumbnail)
        XCTAssertEqual(store.thumbnailData(slot: 42), thumb)

        try store.setLocked(true, slot: 42)
        XCTAssertThrowsError(try store.delete(slot: 42))
        XCTAssertThrowsError(try store.save(snapshot, slot: 42, thumbnailPNG: nil))
        XCTAssertThrowsError(try store.setLocked(true, slot: 5), "empty slots cannot be locked")

        let reopened = try SaveStore(directory: dir, slotCount: 100, slotsPerPage: 10)
        XCTAssertTrue(reopened.slots[42].locked)
        XCTAssertEqual(reopened.newestSlot, 42)
        let loaded = try reopened.load(slot: 42)
        XCTAssertEqual(loaded, snapshot)

        try reopened.setLocked(false, slot: 42)
        try reopened.delete(slot: 42)
        XCTAssertTrue(reopened.slots[42].isEmpty)
        XCTAssertNil(reopened.newestSlot)
        XCTAssertThrowsError(try reopened.load(slot: 42))
        XCTAssertThrowsError(try reopened.save(snapshot, slot: 100, thumbnailPNG: nil))
    }

    func testSystemVariablesPersistence() throws {
        let dir = try Fixtures.temporaryDirectory()
        let store = try SaveStore(directory: dir)
        XCTAssertNil(store.loadSystemVariablesJSON())
        store.saveSystemVariablesJSON("{\"config\":{\"bgm\":3}}")
        XCTAssertEqual(try SaveStore(directory: dir).loadSystemVariablesJSON(), "{\"config\":{\"bgm\":3}}")
    }
}
