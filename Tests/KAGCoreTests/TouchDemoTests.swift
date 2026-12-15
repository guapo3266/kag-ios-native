import Foundation
import XCTest
@testable import KAGCore

final class TouchDemoTests: XCTestCase {
    private func demo() throws -> AssetProvider {
        if let path = ProcessInfo.processInfo.environment["KAG_TOUCH_PAK"] {
            return try PAKArchive(url: URL(fileURLWithPath: path))
        }
        return try DirectoryAssetProvider(directory: Fixtures.root.appendingPathComponent("fixtures/touch-demo"))
    }

    func testDemoHasIsolatedSavesAndValidDestinations() throws {
        let assets = try demo()
        let config = TJSConfig.parse(try XCTUnwrap(assets.text(for: "system/Config.tjs")))
        XCTAssertEqual(config.projectID, "KAGTouchDemo01")
        let scenario = KAGParser().parse(try XCTUnwrap(assets.text(for: "scenario/first.ks")))
        XCTAssertTrue(scenario.warnings.isEmpty)
        let choices = scenario.tags.filter { $0.name == "glink" }
        XCTAssertEqual(choices.count, 7)
        for tag in scenario.tags where tag.name == "glink" || tag.name == "jump" {
            let target = try XCTUnwrap(tag.pm["target"])
            XCTAssertNotNil(scenario.labels[String(target.dropFirst())], "Unknown destination \(target)")
        }
        let scale = min(750.0 / Double(config.scWidth), 369.0 / Double(config.scHeight))
        for tag in scenario.tags where tag.name == "glink" || tag.name == "edit" {
            let x = try XCTUnwrap(Double(tag.pm["x"] ?? tag.pm["left"] ?? ""))
            let y = try XCTUnwrap(Double(tag.pm["y"] ?? tag.pm["top"] ?? ""))
            let w = try XCTUnwrap(Double(tag.pm["width"] ?? ""))
            let h = try XCTUnwrap(Double(tag.pm["height"] ?? ""))
            XCTAssertGreaterThanOrEqual(min(w, h) * scale, 44)
            XCTAssertGreaterThanOrEqual(min(x, y), 0)
            XCTAssertLessThanOrEqual(x + w, Double(config.scWidth))
            XCTAssertLessThanOrEqual(y + h, Double(config.scHeight))
        }
    }

    #if canImport(JavaScriptCore)
    func testDemoPlaysBothEndingsAndRestoresChoice() throws {
        var options = KAGRuntimeVM.Options()
        options.coalesceStageUpdates = true
        let vm = KAGRuntimeVM(assets: try demo(), options: options)
        var errors: [String] = []
        vm.onLog = { level, message in if level == .error { errors.append(message) } }
        func choose(_ name: String) throws {
            XCTAssertTrue(vm.isStrongStop)
            let button = try XCTUnwrap(vm.stage.free.buttons.first { $0.names.contains(name) })
            vm.clickButton(id: button.id)
        }
        func message() -> String { vm.stage.fore.messages[0].plainText }
        vm.start()
        XCTAssertTrue(vm.stage.menuButtonVisible)
        try choose("help")
        try choose("start")
        let edit = try XCTUnwrap(vm.stage.free.edits.first)
        vm.updateEdit(id: edit.id, text: "René")
        try choose("continue")
        XCTAssertTrue(message().contains("René"))
        let snapshot = try GameSnapshot.decode(vm.makeSnapshot().encoded())
        try choose("board")
        XCTAssertTrue(message().contains("Un minuto antes"))
        try choose("retry")
        XCTAssertTrue(message().contains("René"))
        try choose("stay")
        XCTAssertTrue(message().contains("La primera llamada"))
        try choose("home")
        XCTAssertTrue(message().contains("Último tren"))
        vm.restore(snapshot)
        XCTAssertTrue(message().contains("René"))
        try choose("stay")
        XCTAssertTrue(message().contains("La primera llamada"))
        XCTAssertEqual(errors, [])
    }
    #endif
}
