import SwiftUI
import UIKit

/// The library shows each game as the last scene the player saw. Covers and titles are kept per
/// game under its `stableId`.
@MainActor
enum GameCovers {
    private static let titlesKey = "PAKTitles"
    private static let maxWidth: CGFloat = 1280

    private static func file(for id: String) -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        let name = Data(id.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent("Covers", isDirectory: true).appendingPathComponent(name + ".jpg")
    }

    static func image(for id: String) -> UIImage? {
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
        guard let file = file(for: id) else { return nil }
        let width = maxWidth
        return await Task.detached(priority: .utility) { () -> UIImage? in
            guard !GameCovers.isDark(scene) else { return nil }
            let scale = min(1, width / CGFloat(max(1, scene.width)))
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
        }.value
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
