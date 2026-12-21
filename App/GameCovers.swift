import KAGCore
import SwiftUI
import UIKit

/// The library shows each game as the last scene the player saw, and until there is one, as its own
/// title screen. Covers and titles are kept per game under its `stableId`.
@MainActor
enum GameCovers {
    private static let titlesKey = "PAKTitles"

    nonisolated private static func file(for id: String) -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        let name = Data(id.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent("Covers", isDirectory: true).appendingPathComponent(name + ".jpg")
    }

    nonisolated static func image(for id: String) -> UIImage? {
        file(for: id).flatMap { UIImage(contentsOfFile: $0.path) }
    }

    static func title(for id: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: titlesKey) as? [String: String])?[id]
    }

    static func store(title: String, for id: String) {
        guard !title.isEmpty else { return }
        var titles = UserDefaults.standard.dictionary(forKey: titlesKey) as? [String: String] ?? [:]
        titles[id] = title
        UserDefaults.standard.set(titles, forKey: titlesKey)
    }

    /// Saves `scene` as the cover, unless it is a black screen (a fade, a change of scene): then the
    /// previous cover stays. Returns the new cover.
    static func store(scene: CGImage, for id: String) async -> UIImage? {
        await Task.detached(priority: .utility) { () -> UIImage? in
            GameCovers.write(scene, for: id)
        }.value
    }

    /// Reads from the game's own file its name and, if it has no cover yet, its title screen.
    static func introduce(_ url: URL, engine: PakEngine, id: String) async -> (title: String?, cover: UIImage?) {
        await Task.detached(priority: .userInitiated) { () -> (title: String?, cover: UIImage?) in
            let title: String?
            let picture: Data?
            switch engine {
            case .kag:
                guard let archive = try? PAKArchive(url: url) else { return (nil, nil) }
                let config = TJSConfig.parse(archive.text(for: "system/Config.tjs") ?? "")
                title = config["System.title"]
                let entries = archive.keys.filter { $0.contains("title") }.compactMap { archive.rawEntry(forKey: $0) }
                let pictures = entries.filter { $0.kind == "image" }.compactMap { entry -> Picture? in
                    guard let shape = entry.geometry, shape.cropW == shape.origW, shape.cropH == shape.origH else { return nil }
                    return Picture(key: entry.key, width: shape.origW, height: shape.origH)
                }
                picture = GameCovers.titleScreen(of: pictures, width: config.scWidth, height: config.scHeight)
                    .flatMap { archive.data(for: $0) }
            case .diesel:
                guard let archive = try? DSLArchive(path: url.path) else { return (nil, nil) }
                title = archive.gameTitle
                let pictures = archive.entries(ofKind: "image").filter { !$0.trimmed }
                    .map { Picture(key: $0.key, width: $0.origW, height: $0.origH) }
                picture = GameCovers.titleScreen(of: pictures,
                                                 width: (archive.gameInfo["width"] as? NSNumber)?.intValue ?? 1024,
                                                 height: (archive.gameInfo["height"] as? NSNumber)?.intValue ?? 576)
                    .flatMap { archive.data(forPath: $0) }
            }
            // A scene saved in the meantime is a better cover.
            if let saved = GameCovers.image(for: id) { return (title, saved) }
            guard let picture, let image = UIImage(data: picture)?.cgImage else { return (title, nil) }
            return (title, GameCovers.write(image, for: id))
        }.value
    }

    private struct Picture {
        let key: String
        let width: Int
        let height: Int
    }

    /// The picture that fills the screen and is called "title", or else the first one in a folder
    /// with that name. Only the first: games that change their title screen as the story goes on
    /// number it, and the later ones would give the story away.
    nonisolated private static func titleScreen(of pictures: [Picture], width: Int, height: Int) -> String? {
        var named: [String] = []
        var inFolder: [String] = []
        for picture in pictures where picture.width == width && picture.height == height {
            let parts = picture.key.split(separator: "/")
            guard let file = parts.last else { continue }
            if file.hasPrefix("title.") {
                named.append(picture.key)
            } else if parts.dropLast().contains("title") {
                inFolder.append(picture.key)
            }
        }
        return named.min() ?? inFolder.min()
    }

    nonisolated private static func write(_ scene: CGImage, for id: String) -> UIImage? {
        guard let file = file(for: id), !isDark(scene) else { return nil }
        let scale = min(1, 1280 / CGFloat(max(1, scene.width)))
        let size = CGSize(width: CGFloat(scene.width) * scale, height: CGFloat(scene.height) * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let cover = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: scene).draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = cover.jpegData(compressionQuality: 0.85) else { return nil }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        return cover
    }

    /// True when no part of a 16 × 9 reduction of the image is brighter than about 8 %.
    nonisolated private static func isDark(_ image: CGImage) -> Bool {
        let width = 16, height = 9
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn && (pixels.max() ?? 0) < 20
    }
}
