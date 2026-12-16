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
    /// Sandbox files (save thumbnails) are re-checked on disk at most every `fileCheckFrames`
    /// frames; writes made by the app itself invalidate their key right away.
    private var stamps: [String: (stamp: FileStamp, checkedFrame: Int)] = [:]
    private let fileCheckFrames = 30
    private var cache: [String: (image: Image, cost: Int, lastUse: Int)] = [:]
    /// A decode running on `decoders`. The worker sets `cgImage` before leaving `group`, so the
    /// main thread may read it after `group.wait()` or in the completion the worker posts
    /// afterwards. `texture` is set on the main thread once the bitmap is handed to SpriteKit, so
    /// an urgent request in the meantime reuses that texture instead of uploading it twice.
    private final class Decode {
        let entry: DSLPakEntry
        let group = DispatchGroup()
        var cgImage: CGImage?
        var texture: SKTexture?

        init(entry: DSLPakEntry) {
            self.entry = entry
        }
    }
    /// Background decodes in flight, by key (removeAll() drops them; late results are ignored).
    private var pending: [String: Decode] = [:]
    private var failed: Set<String> = []
    private var totalCost = 0
    private var frame = 0
    /// At most two images decode at once: each decoded bitmap is a full-size buffer, and a scene
    /// change can request dozens of images in the same frame.
    private let decoders: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "diesel.textures"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    var budget = 128 << 20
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

    /// Sandbox file keys: drops the cached image when the file changed on disk (checked at most
    /// every `fileCheckFrames` frames per key). Returns false when the file is gone.
    private func refreshFileStamp(_ key: String) -> Bool {
        if let known = stamps[key], frame - known.checkedFrame < fileCheckFrames, frame >= known.checkedFrame {
            return true
        }
        guard let stamp = FileStamp(String(key.dropFirst(7))) else {
            invalidate(key)
            return false
        }
        if stamps[key]?.stamp != stamp { invalidate(key) }
        stamps[key] = (stamp, frame)
        return true
    }

    /// The image for an archive key or sandboxed file:// URL, or nil while decoding (or missing).
    /// `urgent`: the caller draws it this frame and a blank would be visible, so payloads up to
    /// `syncLimit` are decoded on the spot (or the decode already running is awaited). Otherwise
    /// (nearly invisible items) the decode and the GPU upload run in the background and the image
    /// is returned a frame or two later, without blocking the main thread.
    func image(_ key: String, urgent: Bool = true) -> Image? {
        if key.hasPrefix("file://"), !refreshFileStamp(key) { return nil }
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
            // Needed now: wait for the decode already in flight rather than decoding it twice,
            // and reuse its texture if SpriteKit already has it.
            let begin = CACurrentMediaTime()
            running.group.wait()
            decodeSeconds += CACurrentMediaTime() - begin
            decodeCount += 1
            return publish(key, running, texture: running.texture)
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
        decoders.addOperation { [weak self] in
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
                decode.texture = texture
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

/// Feature groups of the effects shader. A program declares only the vec4 attributes of the
/// groups it uses, never more than `DieselShaderCache.maxAttributes` (each one is also a
/// varying, and the GPU interpolates a limited number of them into the fragment shader).
struct DieselShaderVariant: Hashable {
    var misc = false     // rule transition and / or UV scroll (a_misc)
    var color = false    // colour matrix (a_col0..2)
    var mask = false     // u_mask texture present (a_msk0..1)
    var wave = false     // ripple and raster (a_wav0..2)
    var rare = false     // lens, radial / directional blur, colour level (a_rar0..2)
    var rule = false     // u_rule texture present (needs misc)
    var scroll = false   // UV scroll (needs misc)
    var map = false      // u_displacement texture present
    var overlay = false  // BLEND_MODE_OVERLAY: drawn with .multiplyX2 around neutral grey

    var attributeCount: Int {
        4 + (misc ? 1 : 0) + (color ? 3 : 0) + (mask ? 2 : 0) + (wave ? 3 : 0) + (rare ? 3 : 0)
    }

    var attributeNames: [String] {
        var names = ["a_rect", "a_content", "a_tint", "a_aux"]
        if misc { names.append("a_misc") }
        if color { names += ["a_col0", "a_col1", "a_col2"] }
        if mask { names += ["a_msk0", "a_msk1"] }
        if wave { names += ["a_wav0", "a_wav1", "a_wav2"] }
        if rare { names += ["a_rar0", "a_rar1", "a_rar2"] }
        return names
    }
}

/// SpriteKit shares a compiled program across SKShaders with the same source; texture uniforms
/// are per shader, so shaders are cached by variant and texture identity (replacement files also
/// replace any cached sampler), least recently used out first.
///
/// Effects run in `shape` space: the item's whole source rectangle as a unit square (y up), so
/// centres and amplitudes do not move when the packer trimmed the image or the source is cropped.
/// Per-node attributes (vec4):
///   a_rect    texture sub-rectangle of the drawn pixels (texture UV, y up)
///   a_content drawn pixels inside the source rectangle (shape units)
///   a_tint    colour and alpha
///   a_aux     one source pixel in shape units (x, y), blur radius and displacement (pixels)
///   a_misc    rule progress, rule vagueness (-1 - v when reversed), UV scroll (shape units)
///   a_col0..2 rows of the affine colour matrix (hue, saturation, monochrome, sepia, negaposi,
///             balance, brightness, shading tint and glow folded together)
///   a_msk0..1 affine map from shape to mask texture UV; a_msk0.w = mask alpha, plus 2 when the
///             mask silhouette is its alpha (setDiffuseOnly) instead of its luminance
///   a_wav0    ripple amplitude (pixels), frequency, phase, centre x
///   a_wav1    ripple centre y, raster amplitude (pixels), frequency, phase
///   a_wav2    raster axis (cos, sin)
///   a_rar0    lens, radial blur, directional blur (pixels, x and y)
///   a_rar1    lens centre and radii (shape units)
///   a_rar2    colour level low, high, gamma
final class DieselShaderCache {
    static let maxAttributes = 12
    static let capacity = 64

    private struct Inputs: Hashable {
        let variant: DieselShaderVariant
        let rule: ObjectIdentifier?
        let mask: ObjectIdentifier?
        let map: ObjectIdentifier?
    }
    private var shaders: [Inputs: (shader: SKShader, lastUse: Int)] = [:]
    private var useCounter = 0

    var count: Int { shaders.count }

    static func source(_ v: DieselShaderVariant) -> String {
        var s = """
        void main() {
            vec2 contentSize = max(a_content.zw, vec2(0.00001));
            vec2 local = (v_tex_coord - a_rect.xy) / max(a_rect.zw, vec2(0.00001));
            vec2 shape = a_content.xy + local * a_content.zw;
            vec2 px = max(a_aux.xy, vec2(0.0000001));
            vec2 pxUV = px * a_rect.zw / contentSize;
            vec2 p = shape;

        """
        if v.rare {
            s += """
                if (a_rar0.x != 0.0) {
                    vec2 radius = p - a_rar1.xy;
                    if (a_rar1.z > 0.0 && a_rar1.w > 0.0) {
                        vec2 norm = radius / a_rar1.zw;
                        float r2 = dot(norm, norm);
                        if (r2 < 1.0) {
                            p += radius * (1.0 - r2) * a_rar0.x;
                        }
                    } else {
                        p += radius * dot(radius, radius) * a_rar0.x;
                    }
                }

            """
        }
        if v.map {
            s += """
                vec2 mapUV = (shape - u_mapRect.xy) / max(u_mapRect.zw, vec2(0.00001));
                if (mapUV.x >= 0.0 && mapUV.x <= 1.0 && mapUV.y >= 0.0 && mapUV.y <= 1.0) {
                    vec4 offsetColor = texture2D(u_displacement, mapUV);
                    p += (offsetColor.rg * 2.0 - vec2(offsetColor.a)) * vec2(1.0, -1.0) * a_aux.w * px;
                }

            """
        }
        if v.wave {
            s += """
                if (a_wav0.x != 0.0) {
                    vec2 rd = (p - vec2(a_wav0.w, a_wav1.x)) / px;
                    float dist = length(rd);
                    vec2 dir = dist > 0.0001 ? rd / dist : vec2(1.0, 0.0);
                    p += dir * px * sin(dist * px.x * a_wav0.y * 6.2831853 - a_wav0.z) * a_wav0.x;
                }
                if (a_wav1.y != 0.0) {
                    vec2 axis = a_wav2.xy;
                    vec2 perp = vec2(axis.y, -axis.x);
                    float coord = dot(p - vec2(0.5), axis);
                    p += perp * px * sin(coord * a_wav1.z * 6.2831853 + a_wav1.w) * a_wav1.y;
                }

            """
        }
        if v.scroll {
            s += """
                p = fract(p + a_misc.zw);

            """
        }
        s += """
            p = clamp(p, 0.0, 1.0);
            vec2 l = (p - a_content.xy) / contentSize;
            vec2 inside = step(vec2(-0.0005), l) * step(l, vec2(1.0005));
            l = clamp(l, 0.0, 1.0);
            vec2 uv = a_rect.xy + l * a_rect.zw;
            vec2 insetUV = min(pxUV * 0.5, a_rect.zw * 0.5);
            vec2 lowUV = a_rect.xy + insetUV;
            vec2 highUV = a_rect.xy + a_rect.zw - insetUV;
            vec4 c = texture2D(u_texture, clamp(uv, lowUV, highUV));

        """
        if v.rare {
            s += """
                if (a_rar0.y != 0.0 || a_rar0.z != 0.0 || a_rar0.w != 0.0) {
                    vec2 zoom = (vec2(0.5) - p) * a_rar0.y * a_rect.zw / contentSize;
                    vec2 direction = a_rar0.zw * pxUV;
                    vec4 sum = vec4(0.0);
                    for (int i = 0; i < 9; ++i) {
                        float t = float(i) * 0.125;
                        vec2 sampleUV = uv + zoom * t + direction * (t - 0.5);
                        sum += texture2D(u_texture, clamp(sampleUV, lowUV, highUV));
                    }
                    c = sum / 9.0;
                }

            """
        }
        // Blur / shading: the centre plus an inner and an outer ring of eight taps (weights 4,
        // 2 and 1, 28 in all), so wide radii stay smooth instead of showing doubled copies.
        s += """
            if (a_aux.z > 0.0) {
                vec2 d = a_aux.z * 0.7 * pxUV;
                vec4 sum = c * 4.0;
                for (int i = 0; i < 8; ++i) {
                    float ang = float(i) * 0.78539816;
                    vec2 offset = vec2(cos(ang), sin(ang)) * d;
                    sum += texture2D(u_texture, clamp(uv + offset * 0.5, lowUV, highUV)) * 2.0;
                    sum += texture2D(u_texture, clamp(uv + offset, lowUV, highUV));
                }
                c = sum / 28.0;
            }
            float alpha = c.a * inside.x * inside.y;
            vec3 rgb = c.a > 0.0001 ? c.rgb / c.a : vec3(0.0);

        """
        if v.rare {
            s += """
                float lo = a_rar2.x;
                float hi = a_rar2.y > 0.0 ? a_rar2.y : 1.0;
                float gm = a_rar2.z > 0.0 ? a_rar2.z : 1.0;
                if (lo != 0.0 || hi != 1.0 || gm != 1.0) {
                    rgb = clamp((rgb - vec3(lo)) / max(hi - lo, 0.001), 0.0, 1.0);
                    rgb = pow(rgb, vec3(1.0 / gm));
                }

            """
        }
        if v.color {
            s += """
                vec4 rgb1 = vec4(rgb, 1.0);
                rgb = vec3(dot(a_col0, rgb1), dot(a_col1, rgb1), dot(a_col2, rgb1));

            """
        }
        s += """
            rgb = clamp(rgb, 0.0, 1.0) * a_tint.xyz;
            alpha *= a_tint.w;

        """
        if v.rule {
            s += """
                vec2 ruleUV = (shape - u_ruleCrop.xy) / max(u_ruleCrop.zw, vec2(0.00001));
                vec2 ruleIn = step(vec2(0.0), ruleUV) * step(ruleUV, vec2(1.0));
                float r = texture2D(u_rule, clamp(ruleUV, 0.0, 1.0)).r * ruleIn.x * ruleIn.y;
                float vague = a_misc.y;
                if (vague < 0.0) {
                    vague = -vague - 1.0;
                    r = 1.0 - r;
                }
                float soft = max(vague, 0.001);
                alpha *= clamp((a_misc.x * (1.0 + vague) - r) / soft, 0.0, 1.0);

            """
        }
        if v.mask {
            s += """
                vec3 shape1 = vec3(shape, 1.0);
                vec2 maskUV = vec2(dot(a_msk0.xyz, shape1), dot(a_msk1.xyz, shape1));
                vec2 maskIn = step(vec2(0.0), maskUV) * step(maskUV, vec2(1.0));
                vec4 m = texture2D(u_mask, clamp(maskUV, 0.0, 1.0));
                float silhouette = a_msk0.w >= 1.5 ? 1.0 : 0.0;
                float maskAlpha = a_msk0.w - 2.0 * silhouette;
                float cover = silhouette > 0.5 ? m.a : dot(m.rgb, vec3(0.299, 0.587, 0.114));
                alpha *= cover * maskAlpha * maskIn.x * maskIn.y;

            """
        }
        if v.overlay {
            // A sprite cannot read the colour below it: the node draws with .multiplyX2
            // (2 * source * destination), so grey 0.5 leaves the destination unchanged.
            s += """
                gl_FragColor = vec4(mix(vec3(0.5), rgb, clamp(alpha, 0.0, 1.0)), 1.0);
            }
            """
        } else {
            s += """
                gl_FragColor = vec4(rgb * alpha, alpha);
            }
            """
        }
        return s
    }

    private static func cropVector(_ rect: CGRect?) -> SIMD4<Float> {
        guard let r = rect else { return SIMD4<Float>(0, 0, 1, 1) }
        return SIMD4<Float>(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height))
    }

    /// The shader for `variant`. Its rule / mask / map flags must match the textures passed.
    func shader(_ variant: DieselShaderVariant, rule: DieselTextureCache.Image?, mask: SKTexture?,
                map: DieselTextureCache.Image?) -> SKShader {
        useCounter &+= 1
        let key = Inputs(variant: variant,
                         rule: rule.map { ObjectIdentifier($0.texture) },
                         mask: mask.map { ObjectIdentifier($0) },
                         map: map.map { ObjectIdentifier($0.texture) })
        if var hit = shaders[key] {
            hit.lastUse = useCounter
            shaders[key] = hit
            return hit.shader
        }
        let shader = Self.makeShader(variant, rule: rule?.texture, ruleCrop: rule?.unitCrop, mask: mask,
                                     map: map?.texture, mapCrop: map?.unitCrop)
        if shaders.count >= Self.capacity,
           let victim = shaders.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            shaders.removeValue(forKey: victim)
        }
        shaders[key] = (shader, useCounter)
        return shader
    }

    private static func makeShader(_ variant: DieselShaderVariant, rule: SKTexture?, ruleCrop: CGRect?,
                                   mask: SKTexture?, map: SKTexture?, mapCrop: CGRect?) -> SKShader {
        let shader = SKShader(source: source(variant))
        var uniforms: [SKUniform] = []
        if variant.rule, let rule {
            uniforms.append(SKUniform(name: "u_rule", texture: rule))
            uniforms.append(SKUniform(name: "u_ruleCrop", vectorFloat4: cropVector(ruleCrop)))
        }
        if variant.mask, let mask {
            uniforms.append(SKUniform(name: "u_mask", texture: mask))
        }
        if variant.map, let map {
            uniforms.append(SKUniform(name: "u_displacement", texture: map))
            uniforms.append(SKUniform(name: "u_mapRect", vectorFloat4: cropVector(mapCrop)))
        }
        shader.uniforms = uniforms
        shader.attributes = variant.attributeNames.map { SKAttribute(name: $0, type: .vectorFloat4) }
        return shader
    }

    func removeAll() {
        shaders.removeAll()
    }

    // MARK: Warm-up

    /// Program variants compiled at session start: the plain effects shader, each texture effect
    /// alone, the colour matrix, the masked tint (also as overlay) and the masked or coloured
    /// rule transition. Rarer combinations still compile the first time they are drawn.
    private static let warmVariants: [DieselShaderVariant] = {
        func variant(_ build: (inout DieselShaderVariant) -> Void) -> DieselShaderVariant {
            var v = DieselShaderVariant()
            build(&v)
            return v
        }
        return [
            variant { _ in },
            variant { $0.color = true },
            variant { $0.misc = true; $0.rule = true },
            variant { $0.mask = true },
            variant { $0.mask = true; $0.overlay = true },
            variant { $0.map = true },
            variant { $0.misc = true; $0.rule = true; $0.mask = true },
            variant { $0.misc = true; $0.rule = true; $0.color = true },
        ]
    }()

    /// One invisible 1x1 sprite per common variant (a_tint = 0, so the shader writes transparent
    /// black, or neutral grey for overlay). SpriteKit compiles an SKShader (GLSL -> Metal library
    /// -> pipeline) synchronously on the main thread the first time it is drawn; drawing these
    /// once at session start does that work up front. They do not use the cache above: its keys
    /// are the real effect textures.
    static func warmUpNodes() -> [SKSpriteNode] {
        let pixel = DieselRenderer.whitePixel
        return warmVariants.map { variant in
            let node = SKSpriteNode(texture: pixel, size: CGSize(width: 1, height: 1))
            node.anchorPoint = .zero
            node.position = .zero
            node.blendMode = variant.overlay ? .multiplyX2 : .alpha
            node.shader = makeShader(variant, rule: variant.rule ? pixel : nil, ruleCrop: nil,
                                     mask: variant.mask ? pixel : nil, map: variant.map ? pixel : nil, mapCrop: nil)
            for name in variant.attributeNames {
                let unitRect = name == "a_rect" || name == "a_content"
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
        /// Effects shader attributes last set on the node, and their reusable value objects.
        var attributeCache: [String: SIMD4<Float>] = [:]
        var attributeValues: [String: SKAttributeValue] = [:]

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
    /// White texel drawn under the effects shader by solid fills (masked tints, transitions).
    static let whitePixel: SKTexture = {
        let texture = SKTexture(data: Data([255, 255, 255, 255]), size: CGSize(width: 1, height: 1))
        texture.filteringMode = .nearest
        return texture
    }()

    init(scene: SKScene, textures: DieselTextureCache, glyphs: DieselGlyphCache, movies: DieselMovieManager) {
        self.scene = scene
        self.textures = textures
        self.glyphs = glyphs
        self.movies = movies
    }

    private func warnOnce(_ text: String) {
        if warned.insert(text).inserted { log?(text) }
    }

    /// Maps Diesel BLEND_MODE_* constants (0 disable, 1 normal, 2 add, 3 sub, 4 multiply, 5 screen,
    /// 6 overlay, 7..20 extended). Sources are premultiplied: .multiplyAlpha leaves transparent
    /// pixels neutral (plain .multiply turns them black) and "disable" writes the source as is.
    /// Overlay needs the effects shader (it draws around neutral grey); without it, normal.
    private static func blendMode(for raw: UInt8, shaded: Bool) -> SKBlendMode {
        switch raw {
        case 0: return .replace
        case 1: return .alpha
        case 2, 8: return .add
        case 3: return .subtract
        case 4, 9, 10: return .multiplyAlpha
        case 5, 18: return .screen
        case 6: return shaded ? .multiplyX2 : .alpha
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

    /// Nearly invisible items (the first frames of an alpha fade-in or of a rule transition) may
    /// wait a frame or two for a background decode instead of blocking the main thread; clearly
    /// visible ones decode synchronously so they never pop in late.
    private static func canWaitForTextures(_ item: DSLDrawItem) -> Bool {
        item.a < 0.1 || (item.rule >= 0 && item.ruleProgress < 0.1)
    }

    /// Folds the linear colour effects into one affine matrix (rgb' = m * rgb + t), in the order
    /// the effects apply: hue, saturation, monochrome, sepia, negaposi, balance and brightness,
    /// shading tint, glow. Nil when they leave colours unchanged.
    private static func colorMatrix(_ item: DSLDrawItem, shadeTint: SIMD3<Float>?) -> (m: simd_float3x3, t: SIMD3<Float>)? {
        let f = { (i: DSLFx) in DieselRenderer.fx(item, i) }
        let hue = f(.hue), sat = f(.saturation), mono = f(.monochrome), sepia = f(.sepia), nega = f(.negaposi)
        let glow = f(.glow)
        let add = SIMD3<Float>(f(.balanceR), f(.balanceG), f(.balanceB)) + SIMD3<Float>(repeating: f(.brightness))
        guard hue != 0 || sat != 0 || mono != 0 || sepia != 0 || nega != 0 || glow != 0
                || add != SIMD3<Float>(repeating: 0) || shadeTint != nil else { return nil }
        let identity = matrix_identity_float3x3
        let lumaRow = SIMD3<Float>(0.299, 0.587, 0.114)
        let luma = simd_float3x3(rows: [lumaRow, lumaRow, lumaRow])
        var m = identity
        var t = SIMD3<Float>(repeating: 0)
        func then(_ next: simd_float3x3, _ offset: SIMD3<Float> = SIMD3<Float>(repeating: 0)) {
            m = next * m
            t = next * t + offset
        }
        if hue != 0 {
            let angle = hue * 2 * Float.pi  // turns
            let c = cos(angle), s = sin(angle)
            let toYIQ = simd_float3x3(rows: [lumaRow, SIMD3<Float>(0.596, -0.274, -0.322),
                                             SIMD3<Float>(0.211, -0.523, 0.312)])
            let rotate = simd_float3x3(rows: [SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, c, -s), SIMD3<Float>(0, s, c)])
            let toRGB = simd_float3x3(rows: [SIMD3<Float>(1, 0.956, 0.621), SIMD3<Float>(1, -0.272, -0.647),
                                             SIMD3<Float>(1, -1.106, 1.703)])
            then(toRGB * rotate * toYIQ)
        }
        if sat != 0 {
            let k = 1 + sat
            then(k * identity + (1 - k) * luma)
        }
        if mono != 0 {
            let cb = f(.monoCb), cr = f(.monoCr)
            let tone = SIMD3<Float>(1.402 * cr, -0.344136 * cb - 0.714136 * cr, 1.772 * cb)
            then((1 - mono) * identity + mono * luma, mono * tone)
        }
        if sepia != 0 {
            let tone = simd_float3x3(rows: [SIMD3<Float>(0.393, 0.769, 0.189), SIMD3<Float>(0.349, 0.686, 0.168),
                                            SIMD3<Float>(0.272, 0.534, 0.131)])
            then((1 - sepia) * identity + sepia * tone)
        }
        if nega != 0 {
            then((1 - 2 * nega) * identity, SIMD3<Float>(repeating: nega))
        }
        if add != SIMD3<Float>(repeating: 0) {
            then(identity, add)
        }
        if let shadeTint {
            then(simd_float3x3(diagonal: shadeTint))
        }
        if glow != 0 {
            then((1 + glow) * identity)
        }
        return (m, t)
    }

    /// Affine map from the item's shape space (its source rectangle as a unit square, y up) to
    /// the mask texture's UV. A mask sprite (`maskHasTransform`) maps through the canvas: the
    /// item's own transform, then the inverse of the mask sprite's, then the mask image (y up),
    /// then its stored (possibly trimmed) pixels. A mask image without a sprite covers the
    /// source rectangle. Nil when the mask sprite is collapsed (nothing shows through).
    private static func maskMapping(_ item: DSLDrawItem, maskCrop: CGRect) -> CGAffineTransform? {
        let crop = maskCrop.width > 0 && maskCrop.height > 0 ? maskCrop : CGRect(x: 0, y: 0, width: 1, height: 1)
        let toTexture = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
            .concatenating(CGAffineTransform(scaleX: 1 / crop.width, y: 1 / crop.height))
        guard item.maskHasTransform != 0 else { return toTexture }
        let maskScaleX = CGFloat(item.maskScaleX), maskScaleY = CGFloat(item.maskScaleY)
        let maskW = CGFloat(item.maskW), maskH = CGFloat(item.maskH)
        guard abs(maskScaleX) > 0.000001, abs(maskScaleY) > 0.000001, maskW > 0, maskH > 0,
              maskScaleX.isFinite, maskScaleY.isFinite else { return nil }
        let w = CGFloat(item.w), h = CGFloat(item.h)
        let toCanvas = CGAffineTransform(a: w, b: 0, c: 0, d: -h, tx: CGFloat(item.x), ty: CGFloat(item.y) + h)
        let pivot = CGPoint(x: CGFloat(item.pivotX), y: CGFloat(item.pivotY))
        // Canvas y points down, so a positive (clockwise) rotation is a plain rotation matrix here.
        let itemTransform = CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
            .concatenating(CGAffineTransform(scaleX: CGFloat(item.scaleX), y: CGFloat(item.scaleY)))
            .concatenating(CGAffineTransform(rotationAngle: CGFloat(item.rotation) * .pi / 180))
            .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y))
        let maskPivot = CGPoint(x: CGFloat(item.maskPivotX), y: CGFloat(item.maskPivotY))
        let intoMask = CGAffineTransform(translationX: -maskPivot.x, y: -maskPivot.y)
            .concatenating(CGAffineTransform(rotationAngle: -CGFloat(item.maskRotation) * .pi / 180))
            .concatenating(CGAffineTransform(scaleX: 1 / maskScaleX, y: 1 / maskScaleY))
            .concatenating(CGAffineTransform(translationX: maskPivot.x, y: maskPivot.y))
        let toMaskImage = CGAffineTransform(translationX: -CGFloat(item.maskX), y: -CGFloat(item.maskY))
            .concatenating(CGAffineTransform(scaleX: 1 / maskW, y: -1 / maskH))
            .concatenating(CGAffineTransform(translationX: 0, y: 1))
        return toCanvas.concatenating(itemTransform).concatenating(intoMask)
            .concatenating(toMaskImage).concatenating(toTexture)
    }

    private enum ShaderResult {
        case plain    // no effect: SpriteKit's own colour, alpha and blending draw the node
        case shaded   // effects shader set: colour and alpha travel in the attributes
        case waiting  // a rule or mask image is still decoding: hide the node this frame
        case hidden   // nothing shows through the mask
    }

    /// Sets a shader attribute only when its value changed, reusing the node's value object.
    private func setAttribute(_ state: NodeState, _ name: String, _ value: SIMD4<Float>) {
        if state.attributeCache[name] == value { return }
        state.attributeCache[name] = value
        let object: SKAttributeValue
        if let existing = state.attributeValues[name] {
            object = existing
            object.vectorFloat4Value = value
        } else {
            object = SKAttributeValue(vectorFloat4: value)
            state.attributeValues[name] = object
        }
        state.node.setValue(object, forAttribute: name)
    }

    /// Chooses the effects shader variant for `item` and fills its attributes. `unitRect`: the
    /// drawn texture sub-rectangle; `content`: the drawn part of the source rectangle (shape units).
    private func applyShader(_ state: NodeState, item: DSLDrawItem, unitRect: CGRect, content: CGRect,
                             engine: DSLEngine) -> ShaderResult {
        let node = state.node
        if item.maskHasTransform != 0 && !(item.maskAlpha > 0) { return .hidden }
        let urgent = !Self.canWaitForTextures(item)
        let ruleKey = item.rule >= 0 && item.ruleProgress < 1 ? engine.string(at: item.rule) : ""
        let maskKey = item.mask >= 0 ? engine.string(at: item.mask) : ""
        let rule = ruleKey.isEmpty ? nil : textures.image(ruleKey, urgent: urgent)
        let mask = maskKey.isEmpty ? nil : textures.image(maskKey, urgent: urgent)
        if (rule == nil && !ruleKey.isEmpty && textures.isPending(ruleKey))
            || (mask == nil && !maskKey.isEmpty && textures.isPending(maskKey)) {
            return .waiting
        }
        let f = { (i: DSLFx) in DieselRenderer.fx(item, i) }
        let displacement = f(.displacement)
        let map = item.displacementMap >= 0 && displacement != 0
            ? textures.image(engine.string(at: item.displacementMap), urgent: urgent) : nil
        // Shading tints when only a colour is given; with a level or density it blurs instead.
        let shadePower = f(.shading)
        let shadeLevel = f(.shadeLevel)
        let shadeDensity = f(.shadeDensity)
        let shadeRGB = SIMD3<Float>(f(.shadeR), f(.shadeG), f(.shadeB))
        let shadeIsTint = (shadeRGB.x > 0 || shadeRGB.y > 0 || shadeRGB.z > 0) && shadeLevel == 0 && shadeDensity == 0
        var blurPx = max(0, f(.blur))
        if !shadeIsTint && shadePower > 0 {
            let level = max(1.0, shadeLevel)
            let density = shadeDensity > 0 ? shadeDensity : 0.1
            blurPx = max(blurPx, min(18.0, max(1.5, (1.5 + level * 2.0) * (0.5 + density * 6.0))) * shadePower)
        }
        let one = SIMD3<Float>(repeating: 1)
        let shadeTint: SIMD3<Float>? = shadeIsTint && shadePower != 0 ? one + (shadeRGB - one) * shadePower : nil
        let colors = Self.colorMatrix(item, shadeTint: shadeTint)
        let levelLow = f(.levelLow), levelHigh = f(.levelHigh), levelGamma = f(.levelGamma)
        let levels = levelLow != 0 || (levelHigh > 0 && levelHigh != 1) || (levelGamma > 0 && levelGamma != 1)
        let lens = f(.lens), radial = f(.radialBlur), dirDistance = f(.dirBlur)
        let rippleAmp = f(.rippleAmp), rasterAmp = f(.rasterAmp)

        var variant = DieselShaderVariant()
        variant.rule = rule != nil
        variant.scroll = item.uvOffsetX != 0 || item.uvOffsetY != 0
        variant.misc = variant.rule || variant.scroll
        variant.color = colors != nil
        variant.mask = mask != nil
        variant.map = map != nil
        variant.wave = rippleAmp != 0 || rasterAmp != 0
        variant.rare = lens != 0 || radial != 0 || dirDistance != 0 || levels
        variant.overlay = item.blend == 6
        if variant.attributeCount > DieselShaderCache.maxAttributes, variant.rare {
            variant.rare = false
            warnOnce("Lente, desenfoque radial o direccional y niveles omitidos: demasiados efectos a la vez.")
        }
        if variant.attributeCount > DieselShaderCache.maxAttributes, variant.wave {
            variant.wave = false
            warnOnce("Ondas omitidas: demasiados efectos a la vez.")
        }
        if !variant.misc && !variant.color && !variant.mask && !variant.map && !variant.wave && !variant.rare
            && !variant.overlay && blurPx <= 0 {
            if node.shader != nil { node.shader = nil }
            return .plain
        }

        var maskRows = (SIMD4<Float>(repeating: 0), SIMD4<Float>(repeating: 0))
        if let mask {
            guard let mapping = Self.maskMapping(item, maskCrop: mask.unitCrop) else { return .hidden }
            let alpha = item.maskHasTransform != 0 ? min(1, max(0, item.maskAlpha)) : 1
            let code = alpha + (item.maskDiffuseOnly != 0 ? 2 : 0)
            maskRows = (SIMD4<Float>(Float(mapping.a), Float(mapping.c), Float(mapping.tx), code),
                        SIMD4<Float>(Float(mapping.b), Float(mapping.d), Float(mapping.ty), 0))
        }
        let shader = shaders.shader(variant, rule: rule, mask: mask?.texture, map: map)
        if node.shader !== shader { node.shader = shader }

        let srcW = item.srcW > 0 ? item.srcW : max(item.w, 1)
        let srcH = item.srcH > 0 ? item.srcH : max(item.h, 1)
        setAttribute(state, "a_rect", SIMD4<Float>(Float(unitRect.minX), Float(unitRect.minY),
                                                   Float(unitRect.width), Float(unitRect.height)))
        setAttribute(state, "a_content", SIMD4<Float>(Float(content.minX), Float(content.minY),
                                                      Float(content.width), Float(content.height)))
        setAttribute(state, "a_tint", SIMD4<Float>(item.r, item.g, item.b, item.a))
        setAttribute(state, "a_aux", SIMD4<Float>(1 / srcW, 1 / srcH, blurPx, displacement))
        if variant.misc {
            let vague = max(0, item.ruleVague)
            setAttribute(state, "a_misc", SIMD4<Float>(item.ruleProgress, item.ruleReverse != 0 ? -1 - vague : vague,
                                                       item.uvOffsetX / srcW, -item.uvOffsetY / srcH))
        }
        if let colors {
            let rows = colors.m.transpose
            setAttribute(state, "a_col0", SIMD4<Float>(rows[0].x, rows[0].y, rows[0].z, colors.t.x))
            setAttribute(state, "a_col1", SIMD4<Float>(rows[1].x, rows[1].y, rows[1].z, colors.t.y))
            setAttribute(state, "a_col2", SIMD4<Float>(rows[2].x, rows[2].y, rows[2].z, colors.t.z))
        }
        if variant.mask {
            setAttribute(state, "a_msk0", maskRows.0)
            setAttribute(state, "a_msk1", maskRows.1)
        }
        if variant.wave {
            let hasCenter = f(.rippleX) != 0 || f(.rippleY) != 0
            let rasterRadians = f(.rasterRotate) * Float.pi / 180
            setAttribute(state, "a_wav0", SIMD4<Float>(rippleAmp, f(.rippleFreq), f(.ripplePhase),
                                                       hasCenter ? f(.rippleX) / srcW : 0.5))
            setAttribute(state, "a_wav1", SIMD4<Float>(hasCenter ? 1 - f(.rippleY) / srcH : 0.5,
                                                       rasterAmp, f(.rasterFreq), f(.rasterPhase)))
            setAttribute(state, "a_wav2", SIMD4<Float>(cos(rasterRadians), sin(rasterRadians), 0, 0))
        }
        if variant.rare {
            let angle = f(.dirAngle) * Float.pi / 180
            let lensRadius = f(.lensRadius)
            setAttribute(state, "a_rar0", SIMD4<Float>(lens, radial, dirDistance * cos(angle), -dirDistance * sin(angle)))
            setAttribute(state, "a_rar1", lensRadius > 0
                ? SIMD4<Float>(f(.lensX) / srcW, 1 - f(.lensY) / srcH, max(lensRadius / srcW, 0.001),
                               max(lensRadius / srcH, 0.001))
                : SIMD4<Float>(0.5, 0.5, 0, 0))
            setAttribute(state, "a_rar2", SIMD4<Float>(levelLow, levelHigh, levelGamma, 0))
        }
        return .shaded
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
            var dest = CGRect(x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h))
            var shaded = false
            switch item.kind {
            case DSLDrawKind.color.rawValue:
                // Solid fills run the effects shader on a white pixel when masked (tints through
                // a stencil), in a rule transition or with colour effects.
                state.source = nil
                state.textureRect = .null
                place(node, dest: dest, item: item, z: z, height: height)
                applyVertexWarp(state, item: item, destSize: dest.size)
                let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
                switch applyShader(state, item: item, unitRect: unit, content: unit, engine: engine) {
                case .waiting, .hidden:
                    for ghost in state.trailNodes { ghost.isHidden = true }
                    node.isHidden = true
                    continue
                case .shaded:
                    if node.texture !== Self.whitePixel { node.texture = Self.whitePixel }
                    node.colorBlendFactor = 0
                    node.alpha = 1
                    shaded = true
                case .plain:
                    if node.texture != nil { node.texture = nil }
                    node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                    node.colorBlendFactor = 1
                    node.alpha = CGFloat(item.a)
                }
                node.blendMode = DieselRenderer.blendMode(for: item.blend, shaded: shaded)
                updateTrails(state, item: item, dest: dest, container: container, z: z, height: height)
            case DSLDrawKind.glyph.rawValue:
                let font = item.texture >= 0 ? engine.string(at: item.texture) : ""
                let text = engine.string(at: item.text)
                guard let bitmap = glyphs.texture(font: font, size: item.fontSize, text: text, box: dest.size,
                                                  italic: item.italic != 0) else {
                    node.isHidden = true
                    continue
                }
                node.texture = bitmap.texture
                dest = bitmap.rect.offsetBy(dx: dest.minX, dy: dest.minY)
                node.shader = nil
                state.source = nil
                node.blendMode = DieselRenderer.blendMode(for: item.blend, shaded: false)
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
                switch applyShader(state, item: item, unitRect: unit, content: content, engine: engine) {
                case .waiting, .hidden:
                    for ghost in state.trailNodes { ghost.isHidden = true }
                    node.isHidden = true  // rule / mask still decoding (shown once ready), or masked out
                    continue
                case .shaded:
                    node.colorBlendFactor = 0
                    node.alpha = 1
                    shaded = true
                case .plain:
                    node.color = UIColor(red: CGFloat(item.r), green: CGFloat(item.g), blue: CGFloat(item.b), alpha: 1)
                    node.colorBlendFactor = tinted ? 1 : 0
                    node.alpha = CGFloat(item.a)
                }
                node.blendMode = DieselRenderer.blendMode(for: item.blend, shaded: shaded)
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
