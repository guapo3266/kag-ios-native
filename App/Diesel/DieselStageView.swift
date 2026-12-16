import ImageIO
import simd
import SpriteKit
import SwiftUI
import UIKit

// MARK: - Textures

/// Decoded images of the SQPAK01 (PNG / WebP / JPEG through ImageIO) in an LRU cache. Images
/// trimmed by the packer keep their original geometry: `crop` says where the stored pixels sit
/// inside the original canvas, so source rectangles from DieselCore (original pixels) map back.
final class DieselTextureCache {
    struct Image {
        let texture: SKTexture
        let crop: CGRect      // stored pixels inside the original image (original pixel units)
        let pixelSize: CGSize // size of the stored bitmap
        var unitCrop = CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    private let archive: DSLArchive
    private struct FileStamp: Equatable {
        let modified: Date
        let size: UInt64
        let inode: UInt64

        init?(_ path: String) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let date = attrs[.modificationDate] as? Date,
                  let bytes = attrs[.size] as? NSNumber else { return nil }
            modified = date
            size = bytes.uint64Value
            inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }
    private var stamps: [String: FileStamp] = [:]
    private var cache: [String: (image: Image, cost: Int, lastUse: Int)] = [:]
    /// A decode running on `queue`. The worker sets `cgImage` before leaving `group`, so the main
    /// thread may read it after `group.wait()` or in the completion the worker posts afterwards.
    private final class Decode {
        let entry: DSLPakEntry
        let group = DispatchGroup()
        var cgImage: CGImage?

        init(entry: DSLPakEntry) {
            self.entry = entry
        }
    }
    /// Background decodes in flight, by key (removeAll() drops them; late results are ignored).
    private var pending: [String: Decode] = [:]
    private var failed: Set<String> = []
    private var totalCost = 0
    private var frame = 0
    private let queue = DispatchQueue(label: "diesel.textures", qos: .userInitiated, attributes: .concurrent)
    var budget = 192 << 20
    /// Urgent requests for payloads up to this size decode synchronously (no blank frame); bigger
    /// ones, and every non-urgent request, decode in the background.
    var syncLimit = 1_500_000
    /// Main-thread decoding only (synchronous decodes and waits for a running background decode).
    var decodeSeconds = 0.0
    var decodeCount = 0

    init(archive: DSLArchive) {
        self.archive = archive
    }

    func beginFrame() {
        frame += 1
    }

    var count: Int { cache.count }
    var bytes: Int { totalCost }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    private func makeImage(_ cgImage: CGImage, entry: DSLPakEntry, texture preloaded: SKTexture? = nil) -> Image {
        let pixel = CGSize(width: cgImage.width, height: cgImage.height)
        var crop = CGRect(origin: .zero, size: pixel)
        if entry.origW > 0, entry.origH > 0, entry.cropW > 0, entry.cropH > 0 {
            crop = CGRect(x: entry.cropX, y: entry.cropY, width: entry.cropW, height: entry.cropH)
        }
        let texture = preloaded ?? SKTexture(cgImage: cgImage)
        texture.filteringMode = .linear
        var image = Image(texture: texture, crop: crop, pixelSize: pixel)
        if entry.origW > 0, entry.origH > 0 {
            let w = CGFloat(entry.origW), h = CGFloat(entry.origH)
            image.unitCrop = CGRect(x: crop.minX / w, y: 1 - crop.maxY / h,
                                    width: crop.width / w, height: crop.height / h)
        }
        return image
    }

    private func store(_ key: String, _ image: Image) {
        let cost = Int(image.pixelSize.width * image.pixelSize.height * 4)
        if let old = cache[key] { totalCost -= old.cost }
        cache[key] = (image, cost, frame)
        totalCost += cost
        guard totalCost > budget else { return }
        for (oldKey, value) in cache.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            if totalCost <= budget * 3 / 4 { break }
            if value.lastUse >= frame - 1 { continue }
            invalidate(oldKey)
        }
    }

    /// The image for an archive key or sandboxed file:// URL, or nil while decoding (or missing).
    /// `urgent`: the caller draws it this frame and a blank would be visible, so payloads up to
    /// `syncLimit` are decoded on the spot (or the decode already running is awaited). Otherwise
    /// (nearly invisible items) the decode and the GPU upload run in the background and the image
    /// is returned a frame or two later, without blocking the main thread.
    func image(_ key: String, urgent: Bool = true) -> Image? {
        if key.hasPrefix("file://") {
            guard let stamp = FileStamp(String(key.dropFirst(7))) else {
                invalidate(key)
                return nil
            }
            if stamps[key] != stamp {
                invalidate(key)
                stamps[key] = stamp
            }
        }
        if var hit = cache[key] {
            hit.lastUse = frame
            cache[key] = hit
            return hit.image
        }
        if key.hasPrefix("file://") {
            let path = String(key.dropFirst("file://".count))
            let begin = CACurrentMediaTime()
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let cgImage = DieselTextureCache.decode(data) else {
                return nil
            }
            let pixel = CGSize(width: cgImage.width, height: cgImage.height)
            let texture = SKTexture(cgImage: cgImage)
            texture.filteringMode = .linear
            let image = Image(texture: texture, crop: CGRect(origin: .zero, size: pixel), pixelSize: pixel)
            decodeSeconds += CACurrentMediaTime() - begin
            decodeCount += 1
            store(key, image)
            return image
        }
        if failed.contains(key) { return nil }
        if let running = pending[key] {
            guard urgent, running.entry.length <= UInt64(syncLimit) else { return nil }
            // Needed now: wait for the decode already in flight rather than decoding it twice.
            let begin = CACurrentMediaTime()
            running.group.wait()
            decodeSeconds += CACurrentMediaTime() - begin
            decodeCount += 1
            return publish(key, running, texture: nil)
        }
        guard let entry = archive.entry(forPath: key) else {
            failed.insert(key)
            return nil
        }
        if urgent && entry.length <= UInt64(syncLimit) {
            let begin = CACurrentMediaTime()
            guard let data = archive.data(for: entry), let cgImage = DieselTextureCache.decode(data) else {
                failed.insert(key)
                return nil
            }
            let image = makeImage(cgImage, entry: entry)
            decodeSeconds += CACurrentMediaTime() - begin
            decodeCount += 1
            store(key, image)
            return image
        }
        decodeInBackground(key, entry: entry)
        return nil
    }

    /// True while `key` is being decoded in the background (it will be available shortly).
    func isPending(_ key: String) -> Bool {
        pending[key] != nil
    }

    /// Reads and decodes off the main thread, then lets SpriteKit upload the bitmap (also off the
    /// main thread, `SKTexture.preload`) before publishing it, so the first draw does not stall.
    private func decodeInBackground(_ key: String, entry: DSLPakEntry) {
        let decode = Decode(entry: entry)
        pending[key] = decode
        let archive = self.archive
        decode.group.enter()
        queue.async { [weak self] in
            decode.cgImage = archive.data(for: entry).flatMap(DieselTextureCache.decode)
            decode.group.leave()
            DispatchQueue.main.async {
                // Superseded (removeAll, or an urgent request already published it): drop.
                guard let self, self.pending[key] === decode else { return }
                guard let cgImage = decode.cgImage else {
                    self.publish(key, decode, texture: nil)  // records the failure
                    return
                }
                let texture = SKTexture(cgImage: cgImage)
                texture.preload { [weak self] in
                    DispatchQueue.main.async {
                        self?.publish(key, decode, texture: texture)
                    }
                }
            }
        }
    }

    /// Main thread: caches a finished background decode once. Returns the cached image, or nil
    /// if the decode failed.
    @discardableResult
    private func publish(_ key: String, _ decode: Decode, texture: SKTexture?) -> Image? {
        guard pending[key] === decode else { return cache[key]?.image }
        pending.removeValue(forKey: key)
        guard let cgImage = decode.cgImage else {
            failed.insert(key)
            return nil
        }
        let image = makeImage(cgImage, entry: decode.entry, texture: texture)
        store(key, image)
        return image
    }

    func invalidate(_ key: String) {
        stamps.removeValue(forKey: key)
        if let removed = cache.removeValue(forKey: key) {
            totalCost -= removed.cost
        }
        failed.remove(key)
    }

    func purgeInactive() {
        for (key, entry) in cache where entry.lastUse != frame { invalidate(key) }
    }

    func removeAll() {
        pending.removeAll()  // completions of these decodes no longer match and are dropped
        stamps.removeAll()
        cache.removeAll()
        failed.removeAll()
        totalCost = 0
    }
}

// MARK: - Effects shader

/// SpriteKit shares a program and its texture uniforms across nodes with the same inputs.
/// Use texture identity so replacement files also replace any cached sampler.
final class DieselShaderCache {
    private struct Inputs: Hashable {
        let rule: ObjectIdentifier?
        let mask: ObjectIdentifier?
        let map: ObjectIdentifier?
    }
    private var shaders: [Inputs: SKShader] = [:]

    static let attributeNames = ["a_rect", "a_tint", "a_fx0", "a_fx1", "a_fx2", "a_fx3", "a_wave", "a_misc",
                                 "a_shade", "a_rule", "a_warp", "a_sampling", "a_mapRect", "a_content",
                                 "a_mono", "a_lens", "a_wave2"]

    private static func source(rule: Bool, mask: Bool, map: Bool) -> String {
        var s = """
        void main() {
            vec2 local = (v_tex_coord - a_rect.xy) / max(a_rect.zw, vec2(0.00001));
            vec2 shape = a_content.xy + local * a_content.zw;
            if (a_warp.x != 0.0) {
                vec2 radius = local - a_lens.xy;
                if (a_lens.z > 0.0 && a_lens.w > 0.0) {
                    vec2 norm = radius / a_lens.zw;
                    float r2 = dot(norm, norm);
                    if (r2 < 1.0) {
                        local += radius * (1.0 - r2) * a_warp.x;
                    }
                } else {
                    local += radius * dot(radius, radius) * a_warp.x;
                }
            }

        """
        if map {
            s += """
                vec2 mapUV = (shape - a_mapRect.xy) / a_mapRect.zw;
                if (mapUV.x >= 0.0 && mapUV.x <= 1.0 && mapUV.y >= 0.0 && mapUV.y <= 1.0) {
                    vec4 offsetColor = texture2D(u_displacement, mapUV);
                    local += (offsetColor.rg * 2.0 - vec2(offsetColor.a)) * a_sampling.zw;
                }

            """
        }
        s += """
            if (a_wave.x != 0.0) {
                vec2 rd = local - a_wave2.xy;
                float dist = length(rd);
                vec2 dir = dist > 0.0001 ? rd / dist : vec2(1.0, 0.0);
                local += dir * sin(dist * a_wave.y * 6.2831853 - a_wave.z) * a_wave.x;
            }
            if (a_wave.w != 0.0) {
                vec2 axis = a_wave2.zw;
                vec2 perp = vec2(axis.y, -axis.x);
                float coord = dot(local - vec2(0.5), axis);
                local += perp * sin(coord * a_misc.x * 6.2831853 + a_misc.y) * a_wave.w;
            }
            if (a_misc.z != 0.0 || a_misc.w != 0.0) {
                local = fract(local + a_misc.zw);
            } else {
                local = clamp(local, 0.0, 1.0);
            }
            vec2 uv = a_rect.xy + local * a_rect.zw;
            vec2 insetUV = min(a_sampling.xy, a_rect.zw * 0.5);
            vec2 lowUV = a_rect.xy + insetUV;
            vec2 highUV = a_rect.xy + a_rect.zw - insetUV;
            vec4 c = texture2D(u_texture, clamp(uv, lowUV, highUV));
            if (a_warp.y != 0.0 || a_warp.z != 0.0 || a_warp.w != 0.0) {
                vec2 zoom = (vec2(0.5) - local) * a_warp.y * a_rect.zw;
                vec2 direction = a_warp.zw * a_rect.zw;
                vec4 sum = vec4(0.0);
                for (int i = 0; i < 9; ++i) {
                    float t = float(i) * 0.125;
                    vec2 sampleUV = uv + zoom * t + direction * (t - 0.5);
                    sum += texture2D(u_texture, clamp(sampleUV, lowUV, highUV));
                }
                c = sum / 9.0;
            }
            if (a_fx3.z > 0.0 || a_fx3.w > 0.0) {
                vec2 d = a_fx3.zw;
                c *= 4.0;
                c += (texture2D(u_texture, clamp(uv + vec2(d.x, 0.0), lowUV, highUV))
                    + texture2D(u_texture, clamp(uv - vec2(d.x, 0.0), lowUV, highUV))
                    + texture2D(u_texture, clamp(uv + vec2(0.0, d.y), lowUV, highUV))
                    + texture2D(u_texture, clamp(uv - vec2(0.0, d.y), lowUV, highUV))) * 2.0;
                c += texture2D(u_texture, clamp(uv + d, lowUV, highUV))
                    + texture2D(u_texture, clamp(uv - d, lowUV, highUV))
                    + texture2D(u_texture, clamp(uv + vec2(d.x, -d.y), lowUV, highUV))
                    + texture2D(u_texture, clamp(uv + vec2(-d.x, d.y), lowUV, highUV));
                c /= 16.0;
            }
            float alpha = c.a;
            vec3 rgb = alpha > 0.0001 ? c.rgb / alpha : vec3(0.0);
            float lo = a_fx3.x;
            float hi = a_fx3.y > 0.0 ? a_fx3.y : 1.0;
            float gm = a_fx2.w > 0.0 ? a_fx2.w : 1.0;
            if (lo != 0.0 || hi != 1.0 || gm != 1.0) {
                rgb = clamp((rgb - vec3(lo)) / max(hi - lo, 0.001), 0.0, 1.0);
                rgb = pow(rgb, vec3(1.0 / gm));
            }
            if (a_fx1.y != 0.0) {
                float yv = dot(rgb, vec3(0.299, 0.587, 0.114));
                float iv = dot(rgb, vec3(0.596, -0.274, -0.322));
                float qv = dot(rgb, vec3(0.211, -0.523, 0.312));
                float cs = cos(a_fx1.y);
                float sn = sin(a_fx1.y);
                float i2 = iv * cs - qv * sn;
                float q2 = iv * sn + qv * cs;
                rgb = vec3(yv + 0.956 * i2 + 0.621 * q2, yv - 0.272 * i2 - 0.647 * q2, yv - 1.106 * i2 + 1.703 * q2);
            }
            float lum = dot(rgb, vec3(0.299, 0.587, 0.114));
            rgb = mix(vec3(lum), rgb, 1.0 + a_fx1.x);
            vec3 mono = clamp(vec3(lum + 1.402 * a_mono.y,
                                   lum - 0.344136 * a_mono.x - 0.714136 * a_mono.y,
                                   lum + 1.772 * a_mono.x), 0.0, 1.0);
            rgb = mix(rgb, mono, a_fx0.x);
            vec3 sepia = vec3(dot(rgb, vec3(0.393, 0.769, 0.189)), dot(rgb, vec3(0.349, 0.686, 0.168)),
                              dot(rgb, vec3(0.272, 0.534, 0.131)));
            rgb = mix(rgb, sepia, a_fx0.y);
            rgb = mix(rgb, vec3(1.0) - rgb, a_fx0.z);
            rgb += a_fx2.xyz + vec3(a_fx0.w);
            if (a_shade.w > 0.5) {
                rgb = mix(rgb, rgb * a_shade.xyz, a_fx1.w);
            }
            rgb += rgb * a_fx1.z;
            rgb = clamp(rgb, 0.0, 1.0) * a_tint.xyz;
            alpha *= a_tint.w;

        """
        if rule {
            s += """
                float r = texture2D(u_rule, shape).r;
                if (a_rule.z > 0.5) { r = 1.0 - r; }
                float v = max(a_rule.y, 0.001);
                alpha *= clamp((a_rule.x * (1.0 + a_rule.y) - r) / v, 0.0, 1.0);

            """
        }
        if mask {
            s += """
                vec4 m = texture2D(u_mask, shape);
                alpha *= dot(m.rgb, vec3(0.299, 0.587, 0.114));

            """
        }
        s += """
            gl_FragColor = vec4(rgb * alpha, alpha);
        }
        """
        return s
    }

    func shader(rule: SKTexture?, mask: SKTexture?, map: SKTexture?) -> SKShader {
        let key = Inputs(rule: rule.map { ObjectIdentifier($0) }, mask: mask.map { ObjectIdentifier($0) },
                         map: map.map { ObjectIdentifier($0) })
        if let shader = shaders[key] { return shader }
        let shader = Self.makeShader(rule: rule, mask: mask, map: map)
        if shaders.count >= 64, let victim = shaders.keys.first { shaders.removeValue(forKey: victim) }
        shaders[key] = shader
        return shader
    }

    private static func makeShader(rule: SKTexture?, mask: SKTexture?, map: SKTexture?) -> SKShader {
        let shader = SKShader(source: source(rule: rule != nil, mask: mask != nil, map: map != nil))
        var uniforms: [SKUniform] = []
        if let rule = rule { uniforms.append(SKUniform(name: "u_rule", texture: rule)) }
        if let mask = mask { uniforms.append(SKUniform(name: "u_mask", texture: mask)) }
        if let map { uniforms.append(SKUniform(name: "u_displacement", texture: map)) }
        shader.uniforms = uniforms
        shader.attributes = attributeNames.map { SKAttribute(name: $0, type: .vectorFloat4) }
        return shader
    }

    func removeAll() {
        shaders.removeAll()
    }

    // MARK: Warm-up

    /// Program variants (rule, mask, map textures present) compiled at session start: the plain
    /// effects shader, each texture effect alone and the masked rule transition. Rarer
    /// combinations still compile the first time they are drawn.
    private static let warmVariants: [(rule: Bool, mask: Bool, map: Bool)] = [
        (false, false, false), (true, false, false), (false, true, false), (false, false, true), (true, true, false),
    ]

    /// One invisible 1x1 sprite per common variant (a_tint = 0, so the shader writes transparent
    /// black). SpriteKit compiles an SKShader (GLSL -> Metal library -> pipeline) synchronously on
    /// the main thread the first time it is drawn; drawing these once at session start does that
    /// work up front. They do not use the cache above: its keys are the real effect textures.
    static func warmUpNodes() -> [SKSpriteNode] {
        let pixel = SKTexture(data: Data([255, 255, 255, 255]), size: CGSize(width: 1, height: 1))
        return warmVariants.map { variant in
            let node = SKSpriteNode(texture: pixel, size: CGSize(width: 1, height: 1))
            node.anchorPoint = .zero
            node.position = .zero
            node.blendMode = .alpha
            node.shader = makeShader(rule: variant.rule ? pixel : nil, mask: variant.mask ? pixel : nil,
                                     map: variant.map ? pixel : nil)
            for name in attributeNames {
                let unitRect = name == "a_rect" || name == "a_content" || name == "a_mapRect"
                let value = unitRect ? SIMD4<Float>(0, 0, 1, 1) : SIMD4<Float>(0, 0, 0, 0)
                node.setValue(SKAttributeValue(vectorFloat4: value), forAttribute: name)
            }
            return node
        }
    }
}

// MARK: - Renderer

/// Turns DieselCore's display list into SpriteKit nodes (reused across frames by object id).
final class DieselRenderer {
    private struct NodeKey: Hashable {
        let objectId: UInt32
        let subId: UInt32
        let shadow: Bool
    }

    private struct VertexWarp: Equatable {
        let a: SIMD4<Float>
        let b: SIMD4<Float>
    }

    private struct TrailSnapshot {
        let texture: SKTexture?
        let dest: CGRect
        let pivotX: Float
        let pivotY: Float
        let scaleX: Float
        let scaleY: Float
        let rotation: Float
        let alpha: Float
        let blend: SKBlendMode
        let color: UIColor
        let colorBlend: CGFloat
    }

    private final class NodeState {
        let node = SKSpriteNode()
        weak var source: SKTexture?
        var textureRect = CGRect.null
        var filtering: UInt8?
        var lastVertexWarp: VertexWarp?
        var trailSnaps: [TrailSnapshot] = []
        var trailNodes: [SKSpriteNode] = []
        var trailTick = 0
        var frame = 0

        func clearTrails() {
            for ghost in trailNodes { ghost.removeFromParent() }
            trailNodes.removeAll()
            trailSnaps.removeAll()
            trailTick = 0
        }
    }

    private let scene: SKScene
    private let textures: DieselTextureCache
    private let glyphs: DieselGlyphCache
    private let shaders = DieselShaderCache()
    private let movies: DieselMovieManager
    private var nodes: [NodeKey: NodeState] = [:]
    private var videoNodes: [UInt32: SKVideoNode] = [:]
    private var screens: [UInt32: SKTexture] = [:]
    private var activeScreens: Set<UInt32> = []
    private var frame = 0
    private var warned: Set<String> = []
    private var shadersWarmed = false
    private var warmUpRoot: SKNode?
    weak var view: SKView?
    var log: ((String) -> Void)?
    private(set) var lastNodeCount = 0

    init(scene: SKScene, textures: DieselTextureCache, glyphs: DieselGlyphCache, movies: DieselMovieManager) {
        self.scene = scene
        self.textures = textures
        self.glyphs = glyphs
        self.movies = movies
    }

    private func warnOnce(_ text: String) {
        if warned.insert(text).inserted { log?(text) }
    }

    /// Maps Diesel BLEND_MODE_* constants (0 disable, 1 normal, 2 add, 3 sub, 4 multiply, 5 screen, 6..20 extended).
    private static func blendMode(for raw: UInt8) -> SKBlendMode {
        switch raw {
        case 0, 1: return .alpha
        case 2, 8: return .add
        case 3: return .subtract
        case 4, 9, 10: return .multiply
        case 5, 18: return .screen
        default: return .alpha
        }
    }

    private func place(_ node: SKNode & DieselPlaceable, dest: CGRect, item: DSLDrawItem, z: CGFloat, height: CGFloat) {
        let w = max(dest.width, 0.0001)
        let h = max(dest.height, 0.0001)
        node.size = CGSize(width: w, height: h)
        node.anchorPoint = CGPoint(x: (CGFloat(item.pivotX) - dest.minX) / w, y: 1 - (CGFloat(item.pivotY) - dest.minY) / h)
        node.position = CGPoint(x: CGFloat(item.pivotX), y: height - CGFloat(item.pivotY))
        node.xScale = CGFloat(item.scaleX)
        node.yScale = CGFloat(item.scaleY)
        node.zRotation = -CGFloat(item.rotation) * .pi / 180
        node.zPosition = z
    }

    private static func fx(_ item: DSLDrawItem, _ index: DSLFx) -> Float {
        withUnsafeBytes(of: item.fx) { $0.load(fromByteOffset: index.rawValue * MemoryLayout<Float>.stride, as: Float.self) }
    }

    private func needsShader(_ item: DSLDrawItem, hasRule: Bool, hasMask: Bool) -> Bool {
        if hasMask || (hasRule && item.ruleProgress < 1) { return true }
        if item.uvOffsetX != 0 || item.uvOffsetY != 0 { return true }
        let colorFx: [DSLFx] = [.blur, .monochrome, .sepia, .negaposi, .brightness, .saturation, .hue, .glow,
                                .balanceR, .balanceG, .balanceB, .levelLow, .levelHigh, .levelGamma, .shading,
                                .rippleAmp, .rasterAmp, .lens, .radialBlur, .dirBlur]
        return colorFx.contains { DieselRenderer.fx(item, $0) != 0 }
    }

    /// Nearly invisible items (the first frames of an alpha fade-in or of a rule transition) may
    /// wait a frame or two for a background decode instead of blocking the main thread; clearly
    /// visible ones decode synchronously so they never pop in late.
    private static func canWaitForTextures(_ item: DSLDrawItem) -> Bool {
        item.a < 0.1 || (item.rule >= 0 && item.ruleProgress < 0.1)
    }

    /// Returns false while the rule or mask image is still decoding in the background: drawing
    /// the sprite without it would flash it fully visible, so the caller hides it for that frame.
    private func applyShader(_ node: SKSpriteNode, item: DSLDrawItem, unitRect: CGRect, texturePixels: CGSize,
                             content: CGRect, srcSize: CGSize, engine: DSLEngine) -> Bool {
        let urgent = !Self.canWaitForTextures(item)
        let ruleKey = item.rule >= 0 ? engine.string(at: item.rule) : ""
        let maskKey = item.mask >= 0 ? engine.string(at: item.mask) : ""
        let rule = ruleKey.isEmpty || item.ruleProgress >= 1 ? nil : textures.image(ruleKey, urgent: urgent)?.texture
        let mask = maskKey.isEmpty ? nil : textures.image(maskKey, urgent: urgent)?.texture
        if (rule == nil && !ruleKey.isEmpty && item.ruleProgress < 1 && textures.isPending(ruleKey))
            || (mask == nil && !maskKey.isEmpty && textures.isPending(maskKey)) {
            return false
        }
        let map = item.displacementMap >= 0 && Self.fx(item, .displacement) != 0
            ? textures.image(engine.string(at: item.displacementMap), urgent: urgent) : nil
        guard map != nil || needsShader(item, hasRule: rule != nil, hasMask: mask != nil) else {
            node.shader = nil
            return true
        }
        node.shader = shaders.shader(rule: rule, mask: mask, map: map?.texture)
        let f = { (i: DSLFx) in DieselRenderer.fx(item, i) }
        let srcW = Float(max(srcSize.width, 1))
        let srcH = Float(max(srcSize.height, 1))
        let fullW = max(item.srcW, srcW)
        let fullH = max(item.srcH, srcH)
        let blur = f(.blur)
        let shadePower = f(.shading)
        let shadeLevel = f(.shadeLevel)
        let shadeDensity = f(.shadeDensity)
        let shadeIsTint = (f(.shadeR) > 0 || f(.shadeG) > 0 || f(.shadeB) > 0) && shadeLevel == 0 && shadeDensity == 0
        let shadeBlurPx: Float
        if !shadeIsTint && shadePower > 0 {
            let lvl = max(1.0, shadeLevel)
            let dens = shadeDensity > 0 ? shadeDensity : 0.1
            shadeBlurPx = min(18.0, max(1.5, (1.5 + lvl * 2.0) * (0.5 + dens * 6.0))) * shadePower
        } else {
            shadeBlurPx = 0
        }
        let effectiveBlur = max(blur, shadeBlurPx)
        let texW = Float(max(texturePixels.width, 1))
        let texH = Float(max(texturePixels.height, 1))
        let angle = f(.dirAngle) * Float.pi / 180
        let distance = f(.dirBlur)
        let strength = f(.displacement)
        let mapRect = map?.unitCrop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let rawRipple = f(.rippleAmp)
        let rippleAmp = abs(rawRipple) > 1.0 ? rawRipple / srcW : rawRipple * 0.1
        let hasRippleCenter = f(.rippleX) != 0 || f(.rippleY) != 0
        let rippleCenterU = hasRippleCenter ? f(.rippleX) / fullW : 0.5
        let rippleCenterV = hasRippleCenter ? 1.0 - f(.rippleY) / fullH : 0.5
        let rawRaster = f(.rasterAmp)
        let rasterAmp = abs(rawRaster) > 1.0 ? rawRaster / srcW : rawRaster * 0.25
        let rasterRad = f(.rasterRotate) * Float.pi / 180
        let lensRadius = f(.lensRadius)
        let lensAttr: SIMD4<Float>
        if lensRadius > 0 {
            lensAttr = SIMD4(f(.lensX) / fullW, 1.0 - f(.lensY) / fullH,
                             max(lensRadius / fullW, 0.001), max(lensRadius / fullH, 0.001))
        } else {
            lensAttr = SIMD4(0.5, 0.5, 0, 0)
        }
        let values: [(String, SIMD4<Float>)] = [
            ("a_content", SIMD4(Float(content.minX), Float(content.minY), Float(content.width), Float(content.height))),
            ("a_mapRect", SIMD4(Float(mapRect.minX), Float(mapRect.minY), Float(mapRect.width), Float(mapRect.height))),
            ("a_warp", SIMD4(f(.lens), f(.radialBlur), distance * cos(angle) / srcW, -distance * sin(angle) / srcH)),
            ("a_sampling", SIMD4(0.5 / texW, 0.5 / texH, strength / srcW, -strength / srcH)),
            ("a_rect", SIMD4(Float(unitRect.minX), Float(unitRect.minY), Float(unitRect.width), Float(unitRect.height))),
            ("a_tint", SIMD4(item.r, item.g, item.b, item.a)),
            ("a_fx0", SIMD4(f(.monochrome), f(.sepia), f(.negaposi), f(.brightness))),
            ("a_fx1", SIMD4(f(.saturation), f(.hue) * .pi / 180, f(.glow), shadePower)),
            ("a_fx2", SIMD4(f(.balanceR), f(.balanceG), f(.balanceB), f(.levelGamma))),
            ("a_fx3", SIMD4(f(.levelLow), f(.levelHigh),
                            effectiveBlur > 0 ? effectiveBlur / 2 / texW : 0,
                            effectiveBlur > 0 ? effectiveBlur / 2 / texH : 0)),
            ("a_wave", SIMD4(rippleAmp, f(.rippleFreq), f(.ripplePhase), rasterAmp)),
            ("a_misc", SIMD4(f(.rasterFreq), f(.rasterPhase), item.uvOffsetX / srcW, -item.uvOffsetY / srcH)),
            ("a_shade", SIMD4(f(.shadeR), f(.shadeG), f(.shadeB), shadeIsTint ? 1.0 : 0.0)),
            ("a_rule", SIMD4(item.ruleProgress, item.ruleVague, item.ruleReverse != 0 ? 1 : 0, 0)),
            ("a_mono", SIMD4(f(.monoCb), f(.monoCr), shadeLevel, shadeDensity)),
            ("a_lens", lensAttr),
            ("a_wave2", SIMD4(rippleCenterU, rippleCenterV, cos(rasterRad), sin(rasterRad))),
        ]
        for (name, value) in values {
            node.setValue(SKAttributeValue(vectorFloat4: value), forAttribute: name)
        }
        return true
    }

    /// Applies 4-corner quad warp (`moveVertex`) via SpriteKit's SKWarpGeometryGrid.
    private func applyVertexWarp(_ state: NodeState, item: DSLDrawItem, destSize: CGSize) {
        let f = { (i: DSLFx) in DieselRenderer.fx(item, i) }
        let vx0 = f(.vertexX0), vy0 = f(.vertexY0)
        let vx1 = f(.vertexX1), vy1 = f(.vertexY1)
        let vx2 = f(.vertexX2), vy2 = f(.vertexY2)
        let vx3 = f(.vertexX3), vy3 = f(.vertexY3)
        if vx0 == 0 && vy0 == 0 && vx1 == 0 && vy1 == 0 && vx2 == 0 && vy2 == 0 && vx3 == 0 && vy3 == 0 {
            if state.lastVertexWarp != nil {
                state.node.warpGeometry = nil
                state.lastVertexWarp = nil
            }
            return
        }
        let w = max(Float(destSize.width), 1)
        let h = max(Float(destSize.height), 1)
        let norm = { (v: Float, span: Float) -> Float in
            let r = v / span
            return r.isFinite ? min(4, max(-4, r)) : 0
        }
        let warp = VertexWarp(a: SIMD4(norm(vx0, w), -norm(vy0, h), norm(vx1, w), -norm(vy1, h)),
                              b: SIMD4(norm(vx2, w), -norm(vy2, h), norm(vx3, w), -norm(vy3, h)))
        if state.lastVertexWarp == warp { return }
        state.lastVertexWarp = warp
        // SpriteKit 1x1 grid is row-major bottom-to-top: [BL, BR, TL, TR] = Diesel [2, 3, 0, 1].
        let src: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1), SIMD2(1, 1)]
        let dst: [SIMD2<Float>] = [
            SIMD2(0 + warp.b.x, 0 + warp.b.y),
            SIMD2(1 + warp.b.z, 0 + warp.b.w),
            SIMD2(0 + warp.a.x, 1 + warp.a.y),
            SIMD2(1 + warp.a.z, 1 + warp.a.w),
        ]
        state.node.warpGeometry = SKWarpGeometryGrid(columns: 1, rows: 1, sourcePositions: src, destinationPositions: dst)
    }

    /// Renders motion-blur afterimage ghosts (`setBlur(on, count, alpha, interval, back)`).
    private func updateTrails(_ state: NodeState, item: DSLDrawItem, dest: CGRect,
                              container: SKNode, z: CGFloat, height: CGFloat) {
        let rawCount = Self.fx(item, .trailCount)
        let rawAlpha = Self.fx(item, .trailAlpha)
        let rawInterval = Self.fx(item, .trailInterval)
        guard rawCount.isFinite, rawAlpha.isFinite, rawInterval.isFinite else {
            if !state.trailNodes.isEmpty || !state.trailSnaps.isEmpty { state.clearTrails() }
            return
        }
        let count = min(16, max(0, Int(rawCount.rounded())))
        let trailAlpha = min(1, max(0, rawAlpha))
        guard count > 0, trailAlpha > 0 else {
            if !state.trailNodes.isEmpty || !state.trailSnaps.isEmpty { state.clearTrails() }
            return
        }
        let intervalMs = min(10_000.0, max(16.0, Double(rawInterval)))
        let stepFrames = max(1, Int((intervalMs / 16.6667).rounded()))
        let zStep: CGFloat = Self.fx(item, .trailBack) > 0.5 ? -0.0002 : 0.0002
        // Render existing snapshots behind (or in front of) the current sprite.
        while state.trailNodes.count < state.trailSnaps.count {
            state.trailNodes.append(SKSpriteNode())
        }
        for (idx, snap) in state.trailSnaps.enumerated() {
            let ghost = state.trailNodes[idx]
            attach(ghost, to: container)
            ghost.isHidden = false
            ghost.texture = snap.texture
            ghost.blendMode = snap.blend
            ghost.color = snap.color
            ghost.colorBlendFactor = snap.colorBlend
            let decay = Float(state.trailSnaps.count - idx) / Float(state.trailSnaps.count + 1)
            ghost.alpha = CGFloat(snap.alpha * trailAlpha * decay)
            let w = max(snap.dest.width, 0.0001)
            let h = max(snap.dest.height, 0.0001)
            ghost.size = CGSize(width: w, height: h)
            ghost.anchorPoint = CGPoint(x: (CGFloat(snap.pivotX) - snap.dest.minX) / w,
                                        y: 1 - (CGFloat(snap.pivotY) - snap.dest.minY) / h)
            ghost.position = CGPoint(x: CGFloat(snap.pivotX), y: height - CGFloat(snap.pivotY))
            ghost.xScale = CGFloat(snap.scaleX)
            ghost.yScale = CGFloat(snap.scaleY)
            ghost.zRotation = -CGFloat(snap.rotation) * .pi / 180
            ghost.zPosition = z + zStep * CGFloat(idx + 1)
        }
        if state.trailNodes.count > state.trailSnaps.count {
            for idx in state.trailSnaps.count..<state.trailNodes.count {
                state.trailNodes[idx].isHidden = true
            }
        }
        if state.trailTick % stepFrames == 0 {
            let color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
            let tinted = item.r != 1 || item.g != 1 || item.b != 1
            let snap = TrailSnapshot(texture: state.node.texture, dest: dest,
                                     pivotX: item.pivotX, pivotY: item.pivotY,
                                     scaleX: item.scaleX, scaleY: item.scaleY,
                                     rotation: item.rotation, alpha: item.a,
                                     blend: state.node.blendMode, color: color,
                                     colorBlend: state.node.texture == nil || tinted ? 1 : 0)
            state.trailSnaps.insert(snap, at: 0)
            if state.trailSnaps.count > count { state.trailSnaps.removeLast(state.trailSnaps.count - count) }
        }
        state.trailTick &+= 1
    }

    private static func layerZ(_ index: Int) -> CGFloat { CGFloat(index) * 0.01 }

    /// Session start (first frame): compiles the common effect-shader variants before gameplay
    /// needs them, so the first rule / mask / map effect does not stall the main thread mid-game.
    /// SpriteKit offers no asynchronous shader compilation, so this is done once while the game is
    /// still booting: the warm-up sprites are rendered offscreen right away (the pipelines used by
    /// groups and captures) and stay in the scene for this frame (the on-screen pipelines). The
    /// next frame removes them. Variants not warmed here still compile on first use, as before.
    private func warmUpShaders(view: SKView?) {
        if let root = warmUpRoot {
            root.removeFromParent()
            warmUpRoot = nil
            return
        }
        guard !shadersWarmed, let view else { return }
        shadersWarmed = true
        let root = SKNode()
        root.zPosition = -1  // below the display list (and transparent anyway)
        for node in DieselShaderCache.warmUpNodes() { root.addChild(node) }
        let begin = CACurrentMediaTime()
        _ = view.texture(from: root)
        PerformanceMonitor.shared.addStartup("precompilar shaders", seconds: CACurrentMediaTime() - begin)
        scene.addChild(root)
        warmUpRoot = root
    }

    private func captureCanvas(view: SKView?, before index: UInt32? = nil) -> SKTexture? {
        guard let view = view ?? self.view else { return nil }
        var hidden: [SKNode] = []
        if let index {
            let screenItemZ = Self.layerZ(Int(index))
            for node in scene.children where !node.isHidden && node.zPosition >= screenItemZ {
                node.isHidden = true
                hidden.append(node)
            }
        }
        defer { for node in hidden { node.isHidden = false } }
        let bounds = CGRect(origin: .zero, size: scene.size)
        return view.texture(from: scene, crop: bounds) ?? view.texture(from: scene)
    }

    /// Snapshot for createScreen(): taken before this frame's changes, i.e. what was on screen.
    /// Live screen sprites (`liveCapture != 0`) refresh every visible frame until frozen with stop()/Passive.
    private func captureScreens(_ items: UnsafePointer<DSLDrawItem>, count: Int, view: SKView?) {
        var active: Set<UInt32> = []
        var groupById: [UInt32: (parentId: UInt32, visible: Bool)] = [:]
        for i in 0..<count where items[i].kind == DSLDrawKind.group.rawValue {
            let item = items[i]
            groupById[item.objectId] = (item.parentId, item.w > 0 && item.h > 0 && item.a > 0)
        }
        func isVisibleInHierarchy(_ item: DSLDrawItem) -> Bool {
            if item.w <= 0 || item.h <= 0 || item.a <= 0 { return false }
            var parent = item.parentId
            var steps = groupById.count
            while parent != 0 {
                guard steps > 0, let group = groupById[parent], group.visible else { return false }
                parent = group.parentId
                steps -= 1
            }
            return true
        }
        for i in 0..<count where items[i].kind == DSLDrawKind.screen.rawValue {
            let item = items[i]
            let version = item.mediaId
            active.insert(version)
            let needsCapture = screens[version] == nil || (item.liveCapture != 0 && isVisibleInHierarchy(item))
            if needsCapture, let texture = captureCanvas(view: view, before: item.captureIndex) {
                screens[version] = texture
            }
        }
        activeScreens = active
        while screens.count > 16 {
            guard let victim = screens.keys.filter({ !active.contains($0) }).min() else { break }
            screens.removeValue(forKey: victim)
        }
    }

    /// Writes a captured screen or loaded texture scaled to `width x height` pixels into the save sandbox.
    func saveSpriteImage(atPath realPath: String, screenVersion: UInt32, textureKey: String,
                         width: Int, height: Int, format: Int, captureIndex: UInt32) -> Bool {
        let source: SKTexture?
        if screenVersion != 0 {
            if let cached = screens[screenVersion] {
                source = cached
            } else if let captured = captureCanvas(view: nil, before: captureIndex) {
                screens[screenVersion] = captured
                source = captured
            } else {
                source = nil
            }
        } else if !textureKey.isEmpty {
            source = textures.image(textureKey)?.texture
        } else {
            source = captureCanvas(view: nil)
        }
        guard let texture = source else { return false }
        let cgImage = texture.cgImage()
        let target = CGSize(width: max(1, width), height: max(1, height))
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1
        rendererFormat.opaque = false
        let imgRenderer = UIGraphicsImageRenderer(size: target, format: rendererFormat)
        let rendered = imgRenderer.image { _ in
            UIImage(cgImage: cgImage).draw(in: CGRect(origin: .zero, size: target))
        }
        let payload = (format == 2 ? rendered.jpegData(compressionQuality: 0.9) : rendered.pngData())
            ?? rendered.pngData()
        guard let data = payload else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: realPath), options: .atomic)
            textures.invalidate("file://" + realPath)
            return true
        } catch {
            return false
        }
    }

    func apply(engine: DSLEngine, view: SKView?) {
        frame += 1
        textures.beginFrame()
        glyphs.beginFrame()
        warmUpShaders(view: view ?? self.view)
        var count = 0
        guard let items = engine.drawItems(withCount: &count), count > 0 else {
            activeScreens.removeAll()
            removeUnseen()
            return
        }
        captureScreens(items, count: count, view: view)
        var children: [UInt32: [Int]] = [:]
        for i in 0..<count { children[items[i].parentId, default: []].append(i) }
        var visitedGroups: Set<UInt32> = []
        draw(items, children: children, target: 0, container: scene, height: scene.size.height, engine: engine,
             visitedGroups: &visitedGroups)
        removeUnseen()
    }

    private func attach(_ node: SKNode, to parent: SKNode) {
        if node.parent !== parent {
            node.removeFromParent()
            parent.addChild(node)
        }
    }

    // Each group is composited in its own coordinates before its transform and
    // effects are applied once in its parent. Only root items enter the scene.
    private func draw(_ items: UnsafePointer<DSLDrawItem>, children: [UInt32: [Int]], target: UInt32,
                      container: SKNode, height: CGFloat, engine: DSLEngine, visitedGroups: inout Set<UInt32>) {
        guard let indices = children[target] else { return }
        for i in indices {
            let item = items[i]
            let z = Self.layerZ(i)
            if item.w <= 0 || item.h <= 0 || item.a <= 0 { continue }
            var snapshot: SKTexture?
            switch item.kind {
            case DSLDrawKind.group.rawValue:
                let size = CGSize(width: CGFloat(item.srcW), height: CGFloat(item.srcH))
                let sourceId = item.mediaId != 0 ? item.mediaId : item.objectId
                guard let view, sourceId != 0, size.width > 0, size.height > 0,
                      size.width.isFinite, size.height.isFinite, children[sourceId] != nil,
                      visitedGroups.insert(sourceId).inserted else { continue }
                let surface = SKNode()
                draw(items, children: children, target: sourceId, container: surface, height: size.height, engine: engine,
                     visitedGroups: &visitedGroups)
                visitedGroups.remove(sourceId)
                snapshot = view.texture(from: surface, crop: CGRect(origin: .zero, size: size))
                surface.removeAllChildren()
                if snapshot == nil { warnOnce("No se pudo capturar el grupo de sprites.") }
            case DSLDrawKind.screen.rawValue:
                snapshot = screens[item.mediaId]
            case DSLDrawKind.movie.rawValue:
                guard let video = movies.videoNode(for: item.mediaId) else { continue }
                attach(video, to: container)
                videoNodes[item.objectId] = video
                place(video, dest: CGRect(x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h)),
                      item: item, z: z, height: height)
                video.alpha = CGFloat(item.a)
                video.userData = NSMutableDictionary(dictionary: ["frame": frame])
                continue
            default:
                break
            }
            let key = NodeKey(objectId: item.objectId, subId: item.subId, shadow: item.shadow != 0)
            let state: NodeState
            if let existing = nodes[key] {
                state = existing
            } else {
                state = NodeState()
                nodes[key] = state
            }
            state.frame = frame
            let node = state.node
            attach(node, to: container)
            node.isHidden = false
            node.blendMode = DieselRenderer.blendMode(for: item.blend)
            var dest = CGRect(x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h))
            switch item.kind {
            case DSLDrawKind.color.rawValue:
                node.texture = nil
                node.shader = nil
                state.source = nil
                node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                node.colorBlendFactor = 1
                node.alpha = CGFloat(item.a)
                place(node, dest: dest, item: item, z: z, height: height)
                applyVertexWarp(state, item: item, destSize: dest.size)
                updateTrails(state, item: item, dest: dest, container: container, z: z, height: height)
            case DSLDrawKind.glyph.rawValue:
                let font = item.texture >= 0 ? engine.string(at: item.texture) : ""
                let text = engine.string(at: item.text)
                guard let bitmap = glyphs.texture(font: font, size: item.fontSize, text: text, box: dest.size) else {
                    node.isHidden = true
                    continue
                }
                node.texture = bitmap.texture
                dest = bitmap.rect.offsetBy(dx: dest.minX, dy: dest.minY)
                node.shader = nil
                state.source = nil
                node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                node.colorBlendFactor = 1
                node.alpha = CGFloat(item.a)
                place(node, dest: dest, item: item, z: z, height: height)
            default:
                let base: DieselTextureCache.Image?
                if item.kind == DSLDrawKind.group.rawValue || item.kind == DSLDrawKind.screen.rawValue {
                    let crop = CGRect(x: 0, y: 0, width: CGFloat(item.srcW), height: CGFloat(item.srcH))
                    base = snapshot.map { DieselTextureCache.Image(texture: $0, crop: crop, pixelSize: $0.size()) }
                } else {
                    // Not urgent while nearly invisible: decoded off the main thread, hidden meanwhile.
                    base = item.texture >= 0
                        ? textures.image(engine.string(at: item.texture), urgent: !Self.canWaitForTextures(item)) : nil
                }
                guard let image = base else {
                    node.texture = nil
                    node.shader = nil
                    state.source = nil
                    state.clearTrails()
                    node.isHidden = true
                    continue
                }
                // Source rectangle (original pixels) clipped to the stored (trimmed) pixels.
                let src = CGRect(x: CGFloat(item.srcX), y: CGFloat(item.srcY), width: CGFloat(item.srcW), height: CGFloat(item.srcH))
                let visible = src.intersection(image.crop)
                if visible.isNull || visible.width <= 0 || visible.height <= 0 || src.width <= 0 || src.height <= 0 {
                    node.isHidden = true
                    continue
                }
                let sx = dest.width / src.width
                let sy = dest.height / src.height
                dest = CGRect(x: dest.minX + (visible.minX - src.minX) * sx, y: dest.minY + (visible.minY - src.minY) * sy,
                              width: visible.width * sx, height: visible.height * sy)
                let crop = image.crop
                let unit = CGRect(x: (visible.minX - crop.minX) / crop.width,
                                  y: 1 - (visible.maxY - crop.minY) / crop.height,
                                  width: visible.width / crop.width,
                                  height: visible.height / crop.height)
                if state.source !== image.texture || state.textureRect != unit || state.filtering != item.filtering {
                    let full = unit.minX <= 0 && unit.minY <= 0 && unit.width >= 1 && unit.height >= 1
                    let texture = full && item.filtering != 0 ? image.texture : SKTexture(rect: unit, in: image.texture)
                    texture.filteringMode = item.filtering == 0 ? .nearest : .linear
                    node.texture = texture
                    state.source = image.texture
                    state.filtering = item.filtering
                    state.textureRect = unit
                }
                place(node, dest: dest, item: item, z: z, height: height)
                applyVertexWarp(state, item: item, destSize: dest.size)
                let tinted = item.r != 1 || item.g != 1 || item.b != 1
                let content = CGRect(x: (visible.minX - src.minX) / src.width, y: 1 - (visible.maxY - src.minY) / src.height,
                                     width: visible.width / src.width, height: visible.height / src.height)
                guard applyShader(node, item: item, unitRect: unit, texturePixels: image.pixelSize,
                                  content: content, srcSize: visible.size, engine: engine) else {
                    for ghost in state.trailNodes { ghost.isHidden = true }
                    node.isHidden = true  // rule / mask still decoding: shown once it is ready
                    continue
                }
                if node.shader != nil {
                    node.colorBlendFactor = 0
                    node.alpha = 1
                } else {
                    node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                    node.colorBlendFactor = tinted ? 1 : 0
                    node.alpha = CGFloat(item.a)
                }
                updateTrails(state, item: item, dest: dest, container: container, z: z, height: height)
            }
        }
    }

    private func removeUnseen() {
        var removed: [NodeKey] = []
        for (key, state) in nodes where state.frame != frame {
            state.clearTrails()
            state.node.removeFromParent()
            removed.append(key)
        }
        for key in removed { nodes.removeValue(forKey: key) }
        for (id, video) in videoNodes {
            let seen = (video.userData?["frame"] as? Int) == frame
            if !seen {
                video.removeFromParent()
                videoNodes.removeValue(forKey: id)
            }
        }
        lastNodeCount = nodes.count + videoNodes.count
    }

    func purgeInactive() {
        screens = screens.filter { activeScreens.contains($0.key) }
        shaders.removeAll()  // live nodes retain their shaders
    }

    func removeAll() {
        activeScreens.removeAll()
        warned.removeAll()
        warmUpRoot?.removeFromParent()
        warmUpRoot = nil
        lastNodeCount = 0
        for state in nodes.values {
            state.clearTrails()
            state.node.removeFromParent()
        }
        nodes.removeAll()
        for video in videoNodes.values { video.removeFromParent() }
        videoNodes.removeAll()
        screens.removeAll()
        shaders.removeAll()
    }
}

/// Nodes the renderer can position like a sprite.
protocol DieselPlaceable: AnyObject {
    var size: CGSize { get set }
    var anchorPoint: CGPoint { get set }
}

extension SKSpriteNode: DieselPlaceable {}
extension SKVideoNode: DieselPlaceable {}

// MARK: - Scene and view

/// Fixed-size canvas (setting.ini SCREEN_WIDTH x SCREEN_HEIGHT, 1024x576 by default) shown
/// aspect-fit; the engine advances once per SpriteKit frame (60 FPS).
final class DieselScene: SKScene {
    weak var session: DieselSession?
    private var lastTime: TimeInterval = 0

    override func update(_ currentTime: TimeInterval) {
        let dt = lastTime > 0 ? min(0.1, max(0, currentTime - lastTime)) : 1.0 / 60.0
        lastTime = currentTime
        session?.frame(seconds: dt)
    }

    func resetClock() {
        lastTime = 0
    }
}

/// SKView that turns UIKit touches into DieselCore touches (canvas coordinates). DieselCore
/// recognises the gestures: tap = click, two-finger tap = right click, two-finger vertical drag =
/// wheel, one-finger swipe down from the top edge = native menu (submitTouches returns true).
final class DieselSKView: SKView {
    weak var session: DieselSession?

    private var tracked: [ObjectIdentifier: DSLTouch] = [:]
    private var nextId: Int32 = 1

    private func canvasPoint(_ point: CGPoint) -> CGPoint {
        guard let scene = scene else { return point }
        let p = scene.convertPoint(fromView: point)
        return CGPoint(x: p.x, y: scene.size.height - p.y)
    }

    private func submit(_ touches: Set<UITouch>, phase: Int32, event: UIEvent?) {
        var changed = false
        for touch in touches {
            let key = ObjectIdentifier(touch)
            if phase != 0 && tracked[key] == nil { continue }
            let id = tracked[key]?.identifier ?? nextId
            if phase == 0 { nextId = nextId == Int32.max ? 1 : nextId + 1 }
            let point = touch.location(in: self)
            let canvas = canvasPoint(point)
            tracked[key] = DSLTouch(identifier: id, x: Float(canvas.x), y: Float(canvas.y),
                                    viewX: Float(point.x), viewY: Float(point.y), phase: phase)
            changed = true
        }
        guard changed else { return }
        let list = tracked.values.sorted { $0.identifier < $1.identifier }
        for (key, t) in tracked {
            if t.phase >= 3 { tracked.removeValue(forKey: key) }
            else { tracked[key]?.phase = 2 }
        }
        list.withUnsafeBufferPointer {
            session?.submitTouches($0.baseAddress, count: $0.count, height: Float(bounds.height),
                                   time: event?.timestamp ?? CACurrentMediaTime())
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        submit(touches, phase: 0, event: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        submit(touches, phase: 1, event: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        submit(touches, phase: 3, event: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        submit(touches, phase: 4, event: event)
    }

    func clearTouches() {
        tracked.removeAll()
    }
}

/// SwiftUI host of the Diesel stage.
struct DieselStageView: UIViewRepresentable {
    let session: DieselSession

    func makeUIView(context: Context) -> DieselSKView {
        let view = DieselSKView(frame: .zero)
        view.ignoresSiblingOrder = true
        view.preferredFramesPerSecond = 60
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .black
        view.allowsTransparency = false
        view.shouldCullNonVisibleNodes = true
        view.session = session
        session.attach(view: view)
        return view
    }

    func updateUIView(_ uiView: DieselSKView, context: Context) {}
}
