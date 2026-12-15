import Foundation
import XCTest
@testable import KAGCore

final class SaveRecoveryTests: XCTestCase {
    private func snapshot(_ title: String, at seconds: TimeInterval) -> GameSnapshot {
        let runtime = RuntimeState(
            scenario: "chapter.ks", index: 27, resumeMode: "stop", callStack: [], ifStack: [], macroStack: [], macros: [:],
            fJSON: "{\"score\":42}", mpJSON: "{}", fontJSON: "{}", defaultFontJSON: "{}", charas: [:], jcharas: [:],
            charaConfig: CharaConfig(), keyframes: [:], chSpeed: "", isNowait: false, logWrite: true, title: "Demo",
            currentSaveStr: title, currentMessageStr: title, audio: AudioState(), dialogStyle: DialogStyle(),
            locateX: 0, locateY: 0, keyConfigEnabled: true, translationActive: false, stage: StageState(config: TJSConfig()))
        return GameSnapshot(title: title, date: Date(timeIntervalSince1970: seconds), runtime: runtime)
    }

    func testMissingIndexRecoversMetadataAndProtectsProgressUntilUnlocked() throws {
        let dir = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.appendingPathComponent("slots.json")
        let store = try SaveStore(directory: dir, slotCount: 12)
        let latest = snapshot("Capítulo dos", at: 2_000)
        let older = snapshot("Capítulo uno", at: 1_000)
        let thumbnail = MemoryAssets.png(width: 16, height: 9)
        try store.save(latest, slot: 2, thumbnailPNG: thumbnail)
        try store.save(older, slot: 11, thumbnailPNG: nil)
        let original = try Data(contentsOf: store.snapshotURL(2))
        try FileManager.default.removeItem(at: index)

        let recovered = try SaveStore(directory: dir, slotCount: 12)
        XCTAssertEqual(recovered.newestSlot, 2)
        XCTAssertEqual(recovered.slots[2], SaveSlotMetadata(index: 2, title: latest.title, date: latest.date,
                                                           locked: true, hasThumbnail: true))
        XCTAssertEqual(recovered.slots[11], SaveSlotMetadata(index: 11, title: older.title, date: older.date, locked: true))
        XCTAssertEqual(recovered.thumbnailData(slot: 2), thumbnail)
        XCTAssertEqual(try recovered.load(slot: 2), latest)
        XCTAssertEqual(try recovered.load(slot: 11), older)
        XCTAssertThrowsError(try recovered.save(older, slot: 2, thumbnailPNG: nil))
        XCTAssertThrowsError(try recovered.delete(slot: 2))
        XCTAssertEqual(try Data(contentsOf: store.snapshotURL(2)), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))

        let reopened = try SaveStore(directory: dir, slotCount: 12)
        XCTAssertEqual(reopened.slots, recovered.slots)
        XCTAssertEqual(reopened.newestSlot, 2)
        try reopened.setLocked(false, slot: 2)
        try reopened.save(older, slot: 2, thumbnailPNG: nil)
        XCTAssertEqual(try reopened.load(slot: 2), older)
    }

    func testCorruptIndexRecoversOnlyDecodableInRangeSlots() throws {
        let dir = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SaveStore(directory: dir, slotCount: 4)
        let valid = snapshot("Inicio", at: 500)
        let other = snapshot("Otro", at: 900)
        let invalid = Data(#"{"title":"Incomplete","date":999}"#.utf8)
        try invalid.write(to: store.snapshotURL(0))
        try valid.encoded().write(to: store.snapshotURL(1))
        try MemoryAssets.png(width: 16, height: 9).write(to: store.thumbnailURL(2))
        try other.encoded().write(to: store.snapshotURL(4))
        try store.saveSpecial("quick", snapshot: other)
        try Data("{".utf8).write(to: dir.appendingPathComponent("slots.json"))

        let recovered = try SaveStore(directory: dir, slotCount: 4)
        XCTAssertEqual(recovered.slots.filter { !$0.isEmpty }.map(\.index), [1])
        XCTAssertEqual(recovered.newestSlot, 1)
        XCTAssertTrue(recovered.slots[1].locked)
        XCTAssertEqual(try recovered.load(slot: 1), valid)
        XCTAssertEqual(try Data(contentsOf: store.snapshotURL(0)), invalid)
        XCTAssertEqual(recovered.loadSpecial("quick"), other)
    }

    func testValidIndexKeepsDeletedSlotsEmptyDespiteLeftoverSnapshot() throws {
        let dir = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SaveStore(directory: dir, slotCount: 3)
        let snapshot = snapshot("Inicio", at: 500)
        try store.save(snapshot, slot: 1, thumbnailPNG: nil)
        try store.delete(slot: 1)
        try snapshot.encoded().write(to: store.snapshotURL(1))

        let reopened = try SaveStore(directory: dir, slotCount: 3)
        XCTAssertTrue(reopened.slots[1].isEmpty)
        XCTAssertNil(reopened.newestSlot)
        XCTAssertThrowsError(try reopened.load(slot: 1))
    }
}
