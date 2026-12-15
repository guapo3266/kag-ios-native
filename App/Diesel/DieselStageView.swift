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
    }

    private let archive: DSLArchive
    private var cache: [String: (image: Image, cost: Int, lastUse: Int)] = [:]
    private var pending: Set<String> = []
    private var failed: Set<String> = []
    private var totalCost = 0
    private var frame = 0
    private let queue = DispatchQueue(label: "diesel.textures", qos: .userInitiated, attributes: .concurrent)
    var budget = 192 << 20
    /// Payloads up to this size decode synchronously (no blank frame); bigger ones in background.
    var syncLimit = 1_500_000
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

    private func makeImage(_ cgImage: CGImage, entry: DSLPakEntry) -> Image {
        let pixel = CGSize(width: cgImage.width, height: cgImage.height)
        var crop = CGRect(origin: .zero, size: pixel)
        if entry.origW > 0, entry.origH > 0, entry.cropW > 0, entry.cropH > 0 {
            crop = CGRect(x: entry.cropX, y: entry.cropY, width: entry.cropW, height: entry.cropH)
        }
        let texture = SKTexture(cgImage: cgImage)
        texture.filteringMode = .linear
        return Image(texture: texture, crop: crop, pixelSize: pixel)
    }

    private func store(_ key: String, _ image: Image) {
        let cost = Int(image.pixelSize.width * image.pixelSize.height * 4)
        cache[key] = (image, cost, frame)
        totalCost += cost
        guard totalCost > budget else { return }
        for (oldKey, value) in cache.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            if totalCost <= budget * 3 / 4 { break }
            if value.lastUse >= frame - 1 { continue }
            cache.removeValue(forKey: oldKey)
            totalCost -= value.cost
        }
    }

    /// The image for an archive key or sandboxed file:// URL, or nil while decoding (or missing).
    func image(_ key: String) -> Image? {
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
        if failed.contains(key) || pending.contains(key) { return nil }
        guard let entry = archive.entry(forPath: key) else {
            failed.insert(key)
            return nil
        }
        if entry.length <= UInt64(syncLimit) {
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
        pending.insert(key)
        let archive = self.archive
        queue.async { [weak self] in
            let cgImage = archive.data(for: entry).flatMap(DieselTextureCache.decode)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.pending.remove(key)
                if let cgImage = cgImage {
                    self.store(key, self.makeImage(cgImage, entry: entry))
                } else {
                    self.failed.insert(key)
                }
            }
        }
        return nil
    }

    func invalidate(_ key: String) {
        if let removed = cache.removeValue(forKey: key) {
            totalCost -= removed.cost
        }
        failed.remove(key)
    }

    func removeAll() {
        cache.removeAll()
        failed.removeAll()
        totalCost = 0
    }
}

// MARK: - Effects shader

/// One "uber" SpriteKit shader for DieselCore's 2D effects (colour filters, blur, ripple, raster,
/// UV scroll, rule transitions and masks). Per-sprite values travel as attributes, so every sprite
/// with effects shares one compiled program per (rule, mask) texture pair.
final class DieselShaderCache {
    private var shaders: [String: SKShader] = [:]

    static let attributeNames = ["a_rect", "a_tint", "a_fx0", "a_fx1", "a_fx2", "a_fx3", "a_wave", "a_misc",
                                 "a_shade", "a_rule"]

    private static func source(rule: Bool, mask: Bool) -> String {
        var s = """
        void main() {
            vec2 local = (v_tex_coord - a_rect.xy) / max(a_rect.zw, vec2(0.00001));
            vec2 shape = local;
            if (a_wave.x != 0.0) {
                local += vec2(sin(local.y * a_wave.y * 6.2831853 + a_wave.z),
                              cos(local.x * a_wave.y * 6.2831853 + a_wave.z)) * a_wave.x;
            }
            if (a_wave.w != 0.0) {
                local.x += sin(local.y * a_misc.x * 6.2831853 + a_misc.y) * a_wave.w;
            }
            if (a_misc.z != 0.0 || a_misc.w != 0.0) {
                local = fract(local + a_misc.zw);
            } else {
                local = clamp(local, 0.0, 1.0);
            }
            vec2 uv = a_rect.xy + local * a_rect.zw;
            vec4 c;
            if (a_fx3.z > 0.0 || a_fx3.w > 0.0) {
                vec2 d = a_fx3.zw;
                c = texture2D(u_texture, uv) * 4.0;
                c += (texture2D(u_texture, uv + vec2(d.x, 0.0)) + texture2D(u_texture, uv - vec2(d.x, 0.0))
                    + texture2D(u_texture, uv + vec2(0.0, d.y)) + texture2D(u_texture, uv - vec2(0.0, d.y))) * 2.0;
                c += texture2D(u_texture, uv + d) + texture2D(u_texture, uv - d)
                    + texture2D(u_texture, uv + vec2(d.x, -d.y)) + texture2D(u_texture, uv + vec2(-d.x, d.y));
                c = c / 16.0;
            } else {
                c = texture2D(u_texture, uv);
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
            rgb = mix(rgb, vec3(lum), a_fx0.x);
            vec3 sepia = vec3(dot(rgb, vec3(0.393, 0.769, 0.189)), dot(rgb, vec3(0.349, 0.686, 0.168)),
                              dot(rgb, vec3(0.272, 0.534, 0.131)));
            rgb = mix(rgb, sepia, a_fx0.y);
            rgb = mix(rgb, vec3(1.0) - rgb, a_fx0.z);
            rgb += a_fx2.xyz + vec3(a_fx0.w);
            rgb = mix(rgb, rgb * a_shade.xyz, a_fx1.w);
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

    func shader(rule: SKTexture?, ruleKey: String, mask: SKTexture?, maskKey: String) -> SKShader {
        let key = "\(ruleKey)|\(maskKey)"
        if let shader = shaders[key] { return shader }
        let shader = SKShader(source: DieselShaderCache.source(rule: rule != nil, mask: mask != nil))
        var uniforms: [SKUniform] = []
        if let rule = rule { uniforms.append(SKUniform(name: "u_rule", texture: rule)) }
        if let mask = mask { uniforms.append(SKUniform(name: "u_mask", texture: mask)) }
        shader.uniforms = uniforms
        shader.attributes = DieselShaderCache.attributeNames.map { SKAttribute(name: $0, type: .vectorFloat4) }
        shaders[key] = shader
        return shader
    }

    func removeAll() {
        shaders.removeAll()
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

    private final class NodeState {
        let node = SKSpriteNode()
        var textureKey = ""
        var textureRect = CGRect.null
        var frame = 0
    }

    private let scene: SKScene
    private let textures: DieselTextureCache
    private let glyphs: DieselGlyphCache
    private let shaders = DieselShaderCache()
    private let movies: DieselMovieManager
    private var nodes: [NodeKey: NodeState] = [:]
    private var videoNodes: [UInt32: SKVideoNode] = [:]
    private var screens: [UInt32: SKTexture] = [:]
    private var frame = 0
    private var warned: Set<String> = []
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

    private func place(_ node: SKNode & DieselPlaceable, dest: CGRect, item: DSLDrawItem, z: CGFloat) {
        let height = scene.size.height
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
                                .rippleAmp, .rasterAmp]
        return colorFx.contains { DieselRenderer.fx(item, $0) != 0 }
    }

    private func applyShader(_ node: SKSpriteNode, item: DSLDrawItem, unitRect: CGRect, texturePixels: CGSize,
                             dest: CGRect, srcSize: CGSize, engine: DSLEngine) {
        let ruleKey = item.rule >= 0 ? engine.string(at: item.rule) : ""
        let maskKey = item.mask >= 0 ? engine.string(at: item.mask) : ""
        let rule = ruleKey.isEmpty || item.ruleProgress >= 1 ? nil : textures.image(ruleKey)?.texture
        let mask = maskKey.isEmpty ? nil : textures.image(maskKey)?.texture
        guard needsShader(item, hasRule: rule != nil, hasMask: mask != nil) else {
            node.shader = nil
            return
        }
        let shader = shaders.shader(rule: rule, ruleKey: rule == nil ? "" : ruleKey, mask: mask, maskKey: mask == nil ? "" : maskKey)
        node.shader = shader
        let f = { (i: DSLFx) in DieselRenderer.fx(item, i) }
        let srcW = Float(max(srcSize.width, 1))
        let srcH = Float(max(srcSize.height, 1))
        let blur = f(.blur)
        let texW = Float(max(texturePixels.width, 1))
        let texH = Float(max(texturePixels.height, 1))
        let values: [(String, SIMD4<Float>)] = [
            ("a_rect", SIMD4(Float(unitRect.minX), Float(unitRect.minY), Float(unitRect.width), Float(unitRect.height))),
            ("a_tint", SIMD4(item.r, item.g, item.b, item.a)),
            ("a_fx0", SIMD4(f(.monochrome), f(.sepia), f(.negaposi), f(.brightness))),
            ("a_fx1", SIMD4(f(.saturation), f(.hue) * .pi / 180, f(.glow), f(.shading))),
            ("a_fx2", SIMD4(f(.balanceR), f(.balanceG), f(.balanceB), f(.levelGamma))),
            ("a_fx3", SIMD4(f(.levelLow), f(.levelHigh), blur > 0 ? blur / 2 / texW : 0, blur > 0 ? blur / 2 / texH : 0)),
            ("a_wave", SIMD4(f(.rippleAmp) / srcW, f(.rippleFreq), f(.ripplePhase), f(.rasterAmp) / srcW)),
            ("a_misc", SIMD4(f(.rasterFreq), f(.rasterPhase), item.uvOffsetX / srcW, -item.uvOffsetY / srcH)),
            ("a_shade", SIMD4(f(.shadeR), f(.shadeG), f(.shadeB), 0)),
            ("a_rule", SIMD4(item.ruleProgress, item.ruleVague, item.ruleReverse != 0 ? 1 : 0, 0)),
        ]
        for (name, value) in values {
            node.setValue(SKAttributeValue(vectorFloat4: value), forAttribute: name)
        }
        if f(.radialBlur) != 0 || f(.dirBlur) != 0 || f(.lens) != 0 || f(.displacement) != 0 {
            warnOnce("Efecto aproximado o no disponible en iOS (blur radial/direccional, lente o desplazamiento)")
        }
    }

    private func captureCanvas(view: SKView?) -> SKTexture? {
        guard let view = view ?? self.view else { return nil }
        let bounds = CGRect(origin: .zero, size: scene.size)
        return view.texture(from: scene, crop: bounds) ?? view.texture(from: scene)
    }

    /// Snapshot for createScreen(): taken before this frame's changes, i.e. what was on screen.
    private func captureScreens(_ items: UnsafePointer<DSLDrawItem>, count: Int, view: SKView?) {
        var active: Set<UInt32> = []
        for i in 0..<count where items[i].kind == DSLDrawKind.screen.rawValue {
            let version = items[i].mediaId
            active.insert(version)
            if screens[version] == nil, let texture = captureCanvas(view: view) {
                screens[version] = texture
            }
        }
        while screens.count > 16 {
            guard let victim = screens.keys.filter({ !active.contains($0) }).min() else { break }
            screens.removeValue(forKey: victim)
        }
    }

    /// Writes a captured screen or loaded texture scaled to `width x height` pixels into the save sandbox.
    func saveSpriteImage(atPath realPath: String, screenVersion: UInt32, textureKey: String,
                         width: Int, height: Int, format: Int) -> Bool {
        let source: SKTexture?
        if screenVersion != 0 {
            if let cached = screens[screenVersion] {
                source = cached
            } else if let captured = captureCanvas(view: nil) {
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
        var count = 0
        guard let items = engine.drawItems(withCount: &count), count > 0 else {
            removeUnseen()
            return
        }
        captureScreens(items, count: count, view: view)
        for i in 0..<count {
            let item = items[i]
            let z = CGFloat(i) * 0.01
            if item.w <= 0 || item.h <= 0 || item.a <= 0 { continue }
            switch item.kind {
            case DSLDrawKind.group.rawValue:
                continue
            case DSLDrawKind.movie.rawValue:
                guard let video = movies.videoNode(for: item.mediaId) else { continue }
                if video.parent == nil { scene.addChild(video) }
                videoNodes[item.objectId] = video
                place(video, dest: CGRect(x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h)),
                      item: item, z: z)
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
                scene.addChild(state.node)
            }
            state.frame = frame
            let node = state.node
            node.isHidden = false
            node.blendMode = DieselRenderer.blendMode(for: item.blend)
            var dest = CGRect(x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h))
            switch item.kind {
            case DSLDrawKind.color.rawValue:
                node.texture = nil
                node.shader = nil
                state.textureKey = ""
                node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                node.colorBlendFactor = 1
                node.alpha = CGFloat(item.a)
                place(node, dest: dest, item: item, z: z)
            case DSLDrawKind.glyph.rawValue:
                let font = item.texture >= 0 ? engine.string(at: item.texture) : ""
                let text = engine.string(at: item.text)
                guard let texture = glyphs.texture(font: font, size: item.fontSize, text: text, box: dest.size) else {
                    node.isHidden = true
                    continue
                }
                node.texture = texture
                node.shader = nil
                state.textureKey = ""
                node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                node.colorBlendFactor = 1
                node.alpha = CGFloat(item.a)
                place(node, dest: dest, item: item, z: z)
            default:
                // Image, particle and screen snapshots.
                let textureKey = item.kind == DSLDrawKind.screen.rawValue ? "screen:\(item.mediaId)" : engine.string(at: item.texture)
                var base: DieselTextureCache.Image?
                if item.kind == DSLDrawKind.screen.rawValue {
                    if let snapshot = screens[item.mediaId] {
                        let size = snapshot.size()
                        base = DieselTextureCache.Image(texture: snapshot, crop: CGRect(x: 0, y: 0, width: CGFloat(item.srcW), height: CGFloat(item.srcH)),
                                                        pixelSize: size)
                    }
                } else if !textureKey.isEmpty {
                    base = textures.image(textureKey)
                }
                guard let image = base else {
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
                if state.textureKey != textureKey || state.textureRect != unit || node.texture == nil {
                    let full = unit.minX <= 0 && unit.minY <= 0 && unit.width >= 1 && unit.height >= 1
                    let texture = full ? image.texture : SKTexture(rect: unit, in: image.texture)
                    texture.filteringMode = item.filtering == 0 ? .nearest : .linear
                    node.texture = texture
                    state.textureKey = textureKey
                    state.textureRect = unit
                }
                place(node, dest: dest, item: item, z: z)
                let tinted = item.r != 1 || item.g != 1 || item.b != 1
                applyShader(node, item: item, unitRect: unit, texturePixels: image.pixelSize,
                            dest: dest, srcSize: visible.size, engine: engine)
                if node.shader != nil {
                    node.colorBlendFactor = 0
                    node.alpha = 1
                } else {
                    node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                    node.colorBlendFactor = tinted ? 1 : 0
                    node.alpha = CGFloat(item.a)
                }
            }
        }
        removeUnseen()
    }

    private func removeUnseen() {
        var removed: [NodeKey] = []
        for (key, state) in nodes where state.frame != frame {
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

    func removeAll() {
        for state in nodes.values { state.node.removeFromParent() }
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

/// SKView that turns UIKit touches into DieselCore touches (canvas coordinates) and recognises
/// the two-finger tap (right click) and the downward swipe that opens the native menu.
final class DieselSKView: SKView {
    weak var session: DieselSession?

    private struct Tracked {
        let id: Int32
        var point: CGPoint      // view points
        var canvas: CGPoint
        let start: CGPoint
        let startTime: TimeInterval
        var phase: Int32
    }

    private var tracked: [ObjectIdentifier: Tracked] = [:]
    private var nextId: Int32 = 1
    private var twoFingerStart: TimeInterval?
    private var gestureConsumed = false

    private func canvasPoint(_ point: CGPoint) -> CGPoint {
        guard let scene = scene else { return point }
        let p = scene.convertPoint(fromView: point)
        return CGPoint(x: p.x, y: scene.size.height - p.y)
    }

    private func push() {
        let list = tracked.values.sorted { $0.id < $1.id }.map {
            DSLTouch(identifier: $0.id, x: Float($0.canvas.x), y: Float($0.canvas.y), phase: $0.phase)
        }
        list.withUnsafeBufferPointer { buffer in
            session?.setTouches(buffer.baseAddress, count: buffer.count)
        }
        for (key, value) in tracked where value.phase >= 3 {
            tracked.removeValue(forKey: key)
        }
        for key in tracked.keys {
            tracked[key]?.phase = 2
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        if tracked.isEmpty { gestureConsumed = false }
        for touch in touches {
            let point = touch.location(in: self)
            tracked[ObjectIdentifier(touch)] = Tracked(id: nextId, point: point, canvas: canvasPoint(point), start: point,
                                                      startTime: now, phase: 0)
            nextId = nextId == Int32.max ? 1 : nextId + 1
        }
        if tracked.count == 2, twoFingerStart == nil,
           let first = tracked.values.min(by: { $0.id < $1.id }), now - first.startTime < 0.35,
           hypot(first.point.x - first.start.x, first.point.y - first.start.y) < 14 {
            twoFingerStart = now
            session?.cancelPointer()
        }
        push()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard var t = tracked[ObjectIdentifier(touch)] else { continue }
            t.point = touch.location(in: self)
            t.canvas = canvasPoint(t.point)
            t.phase = 1
            tracked[ObjectIdentifier(touch)] = t
        }
        if !gestureConsumed {
            let downward = tracked.values.allSatisfy { $0.point.y - $0.start.y > 90 && abs($0.point.x - $0.start.x) < 60 }
            let fromTop = tracked.count == 1 && (tracked.values.first?.start.y ?? .infinity) < bounds.height * 0.2
            if downward && (tracked.count == 2 || fromTop) {
                gestureConsumed = true
                twoFingerStart = nil
                session?.cancelPointer()
                session?.openMenu()
            }
        }
        push()
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            guard var t = tracked[ObjectIdentifier(touch)] else { continue }
            t.point = touch.location(in: self)
            t.canvas = canvasPoint(t.point)
            t.phase = cancelled ? 4 : 3
            tracked[ObjectIdentifier(touch)] = t
        }
        let allEnding = tracked.values.allSatisfy { $0.phase >= 3 }
        if allEnding, let started = twoFingerStart {
            let still = tracked.values.allSatisfy { hypot($0.point.x - $0.start.x, $0.point.y - $0.start.y) < 20 }
            if !cancelled && still && !gestureConsumed && CACurrentMediaTime() - started < 0.6,
               let first = tracked.values.min(by: { $0.id < $1.id }) {
                session?.rightClick(at: first.canvas)
            }
            twoFingerStart = nil
        }
        push()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, cancelled: true)
    }

    func clearTouches() {
        tracked.removeAll()
        twoFingerStart = nil
        gestureConsumed = false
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
