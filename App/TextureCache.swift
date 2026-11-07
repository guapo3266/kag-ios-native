import KAGCore
import SpriteKit
import UIKit

/// LRU cache of decoded `SKTexture`s keyed by asset key. Cost is the decoded RGBA size of
/// the (alpha-trimmed) payload; everything is evicted on memory warnings. Textures still
/// referenced by on-screen nodes stay alive through the nodes themselves.
/// Used from the main thread only (owned by the SpriteKit scene).
final class TextureCache: NSObject {
    private struct Entry {
        let texture: SKTexture
        let image: UIImage
        let cost: Int
        var lastUse: UInt64
    }

    let assets: AssetProvider
    let costLimit: Int
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private(set) var totalCost = 0

    init(assets: AssetProvider, costLimit: Int? = nil) {
        self.assets = assets
        let physical = Int(min(ProcessInfo.processInfo.physicalMemory, UInt64(Int.max)))
        self.costLimit = costLimit ?? max(96 << 20, min(640 << 20, physical / 6))
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(didReceiveMemoryWarning),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @objc private func didReceiveMemoryWarning() {
        removeAll()
    }

    func removeAll() {
        entries.removeAll()
        totalCost = 0
    }

    func texture(for ref: ImageRef) -> SKTexture? {
        entry(for: ref.key)?.texture
    }

    func image(for ref: ImageRef) -> UIImage? {
        entry(for: ref.key)?.image
    }

    func texture(forKey key: String) -> SKTexture? {
        entry(for: key)?.texture
    }

    func preload(_ keys: [String]) {
        let textures = keys.compactMap { entry(for: $0)?.texture }
        SKTexture.preload(textures) {}
    }

    /// Full-canvas image (crop drawn at its original offset) used for tiled blend layers.
    func fullCanvasImage(for ref: ImageRef) -> UIImage? {
        guard let image = image(for: ref) else { return nil }
        guard let g = ref.geometry, g.isTrimmed else { return image }
        if g.isFullyTransparent {
            return nil
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: g.origW, height: g.origH), format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(x: g.cropX, y: g.cropY, width: g.cropW, height: g.cropH))
        }
    }

    private func entry(for key: String) -> Entry? {
        clock += 1
        if var existing = entries[key] {
            existing.lastUse = clock
            entries[key] = existing
            return existing
        }
        guard let data = assets.data(for: key), let image = UIImage(data: data) else { return nil }
        let texture = SKTexture(image: image)
        texture.filteringMode = .linear
        let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        let entry = Entry(texture: texture, image: image, cost: pixels * 4, lastUse: clock)
        entries[key] = entry
        totalCost += entry.cost
        evictIfNeeded()
        return entry
    }

    private func evictIfNeeded() {
        guard totalCost > costLimit else { return }
        let ordered = entries.sorted { $0.value.lastUse < $1.value.lastUse }
        for (key, value) in ordered {
            if totalCost <= costLimit * 3 / 4 { break }
            if value.lastUse == clock { continue }
            entries[key] = nil
            totalCost -= value.cost
        }
    }
}
