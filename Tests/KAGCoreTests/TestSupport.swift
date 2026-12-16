import Foundation
import XCTest
@testable import KAGCore

enum Fixtures {
    /// Repository root (`Tests/KAGCoreTests/TestSupport.swift` -> `../../..`).
    static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static var appDirectory: URL { root.appendingPathComponent("fixtures/demo-game/resources/app", isDirectory: true) }
    static var dataDirectory: URL { appDirectory.appendingPathComponent("data", isDirectory: true) }
    static var patchZip: URL { root.appendingPathComponent("fixtures/demo-spanish-patch.zip") }

    /// Synthetic, original `Config.tjs` authored for the tests (no third-party text). It mixes
    /// the syntax the parser must cope with: free-form header lines that are not settings,
    /// `;key = value;` settings, quoted values, trailing `//` comments and arithmetic values.
    static let syntheticConfig = """
    // Synthetic configuration used by KAGCoreTests.
    // Only lines that start with ';' are settings; everything else is ignored.

    [Screen]
    ;scWidth = 1600;
    ;scHeight = 900; // logical canvas height
    ;ScreenRatio = fix;

    [Text]
    ;defaultFontSize = 27; // base size the macros scale against
    ;userFace = "Test Serif, Test Sans";
    ;chSpeed = 25;

    [Message window]
    ;mw = 960-32;
    ;mh = 640-32;

    [System]
    ;System.title = Synthetic Test Game;
    ;maxBackLogNum = 120;
    """

    static func demoAssets(withPatch: Bool = false) throws -> DirectoryAssetProvider {
        let overlays = withPatch ? [try ZipArchive(url: patchZip)] : []
        return try DirectoryAssetProvider(directory: appDirectory, overlays: overlays)
    }

    static func temporaryDirectory(_ name: String = UUID().uuidString) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("KAGCoreTests-" + name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// In-memory asset provider for synthetic scenarios.
final class MemoryAssets: AssetProvider {
    private var files: [String: (realPath: String, data: Data)] = [:]

    init(_ files: [String: String] = [:], config: String = MemoryAssets.defaultConfig) {
        add("system/Config.tjs", config)
        for (path, text) in files {
            add(path, text)
        }
    }

    static let defaultConfig = """
    ;scWidth = 1600;
    ;scHeight = 900;
    ;defaultFontSize = 27;
    ;maxBackLogNum = 150;
    ;configSaveSlotNum = 100;
    ;chSpeed = 30;
    ;numMessageLayers = 3;
    ;numCharacterLayers = 6;
    """

    func add(_ path: String, _ text: String) {
        files[AssetPath.normalize(path)] = (path, Data(text.utf8))
    }

    func add(_ path: String, data: Data) {
        files[AssetPath.normalize(path)] = (path, data)
    }

    var keys: [String] { Array(files.keys) }

    func rawEntry(forKey key: String) -> PAKEntry? {
        guard let file = files[key] else { return nil }
        var geometry: ImageGeometry?
        if let size = ImageHeader.dimensions(file.data) {
            geometry = .full(width: size.width, height: size.height)
        }
        return PAKEntry(key: key, offset: 0, length: UInt64(file.data.count), kind: "binary", realPath: file.realPath, geometry: geometry)
    }

    func readData(_ entry: PAKEntry) throws -> Data {
        guard let file = files[entry.key] else { throw CocoaError(.fileNoSuchFile) }
        return file.data
    }

    func readData(_ entry: PAKEntry, range: Range<UInt64>) throws -> Data {
        let data = try readData(entry)
        return data.subdata(in: Int(range.lowerBound)..<Int(min(range.upperBound, UInt64(data.count))))
    }

    /// Minimal 8-bit RGBA PNG of the given size (fully opaque white).
    static func png(width: Int, height: Int) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        func chunk(_ type: String, _ body: Data) {
            var length = UInt32(body.count).bigEndian
            data.append(Data(bytes: &length, count: 4))
            data.append(Data(type.utf8))
            data.append(body)
            var crcInput = Data(type.utf8)
            crcInput.append(body)
            var crc = MemoryAssets.crc32(crcInput).bigEndian
            data.append(Data(bytes: &crc, count: 4))
        }
        var ihdr = Data()
        var w = UInt32(width).bigEndian
        var h = UInt32(height).bigEndian
        ihdr.append(Data(bytes: &w, count: 4))
        ihdr.append(Data(bytes: &h, count: 4))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        chunk("IHDR", ihdr)
        chunk("IEND", Data())
        return data
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
