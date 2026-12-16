import CoreGraphics
import CoreText
import SpriteKit
import UIKit

/// Fonts of a Diesel game: font files stored in the SQPAK01 (setting.ini [Font] or loadFont)
/// are loaded with CoreText straight from memory; other names resolve to installed fonts, with a
/// Japanese-capable system fallback. Supplies the metrics DieselCore lays text out with and
/// white glyph textures that the stage tints per character (ruby included).
final class DieselFontRegistry {
    private let archive: DSLArchive
    private var descriptors: [String: CTFontDescriptor] = [:]
    private var bundledByName: [String: CTFontDescriptor]?
    private var missing: Set<String> = []
    private var fonts: [FontKey: CTFont] = [:]
    private var advances: [AdvanceKey: Float] = [:]
    private var lineHeights: [FontKey: Float] = [:]
    var aliases: [String: String] = [:] {
        didSet {
            guard aliases != oldValue else { return }
            fonts.removeAll()
            advances.removeAll()
            lineHeights.removeAll()
            missing.removeAll()
        }
    }

    static let fallbackName = "HiraginoSans-W3"
    /// Standard ~12 degree oblique shear when a bundled/CJK font has no true italic face.
    private static let obliqueMatrix = CGAffineTransform(a: 1, b: 0, c: 0.21255656, d: 1, tx: 0, ty: 0)

    private struct FontKey: Hashable {
        let name: String
        let size: Int  // quarter points
        let italic: Bool
    }

    private struct AdvanceKey: Hashable {
        let font: FontKey
        let codepoint: UInt32
    }

    init(archive: DSLArchive) {
        self.archive = archive
    }

    private static func normalizeFontKey(_ name: String) -> String {
        name.lowercased().filter { $0 != " " && $0 != "-" && $0 != "_" }
    }

    private func loadBundledFonts() -> [String: CTFontDescriptor] {
        if let existing = bundledByName { return existing }
        var map: [String: CTFontDescriptor] = [:]
        for entry in archive.entries(ofKind: "font") {
            guard let data = archive.data(for: entry),
                  let list = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor] else {
                continue
            }
            let stem = ((entry.key as NSString).lastPathComponent as NSString).deletingPathExtension
            for desc in list {
                let keys: [String?] = [
                    stem,
                    CTFontDescriptorCopyAttribute(desc, kCTFontDisplayNameAttribute) as? String,
                    CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute) as? String,
                    CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute) as? String,
                ]
                for raw in keys {
                    guard let raw = raw, !raw.isEmpty else { continue }
                    let norm = DieselFontRegistry.normalizeFontKey(raw)
                    if map[norm] == nil { map[norm] = desc }
                }
            }
        }
        bundledByName = map
        return map
    }

    private func descriptor(for name: String) -> CTFontDescriptor? {
        let resolved = aliases[name] ?? name
        if let cached = descriptors[resolved] { return cached }
        if missing.contains(resolved) { return nil }
        var result: CTFontDescriptor?
        if let data = archive.data(forPath: resolved),
           let list = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
           let first = list.first {
            result = first
        } else if !resolved.isEmpty,
                  let bundled = loadBundledFonts()[DieselFontRegistry.normalizeFontKey(resolved)] {
            result = bundled
        } else if !resolved.isEmpty, !resolved.contains("/") {
            let candidate = CTFontDescriptorCreateWithNameAndSize(resolved as CFString, 12)
            let font = CTFontCreateWithFontDescriptor(candidate, 12, nil)
            let family = CTFontCopyFamilyName(font) as String
            let postScript = CTFontCopyPostScriptName(font) as String
            if postScript.caseInsensitiveCompare(resolved) == .orderedSame
                || family.caseInsensitiveCompare(resolved) == .orderedSame {
                result = candidate
            }
        }
        if let result = result {
            descriptors[resolved] = result
        } else {
            missing.insert(resolved)
        }
        return result
    }

    func font(_ name: String, size: Float, italic: Bool = false) -> CTFont {
        let key = FontKey(name: name, size: Int((size * 4).rounded()), italic: italic)
        if let cached = fonts[key] { return cached }
        let pointSize = CGFloat(max(1, size))
        if italic {
            let upright = font(name, size: size, italic: false)
            if let trueItalic = CTFontCreateCopyWithSymbolicTraits(upright, pointSize, nil, .traitItalic, .traitItalic) {
                fonts[key] = trueItalic
                return trueItalic
            }
            var matrix = Self.obliqueMatrix
            let oblique = CTFontCreateCopyWithAttributes(upright, pointSize, &matrix, nil)
            fonts[key] = oblique
            return oblique
        }
        let created: CTFont
        if let descriptor = descriptor(for: name) {
            created = CTFontCreateWithFontDescriptor(descriptor, pointSize, nil)
        } else {
            created = CTFontCreateWithName(DieselFontRegistry.fallbackName as CFString, pointSize, nil)
        }
        fonts[key] = created
        return created
    }

    private static func utf16(_ codepoint: UInt32) -> [UniChar] {
        guard let scalar = Unicode.Scalar(codepoint) else { return [0xFFFD] }
        return Array(String(Character(scalar)).utf16)
    }

    /// Font that really contains the character (CoreText cascade for missing glyphs).
    func renderingFont(_ name: String, size: Float, codepoint: UInt32, italic: Bool = false) -> CTFont {
        let base = font(name, size: size, italic: italic)
        var chars = DieselFontRegistry.utf16(codepoint)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        if CTFontGetGlyphsForCharacters(base, &chars, &glyphs, chars.count), glyphs.first != 0 {
            return base
        }
        let string = String(utf16CodeUnits: chars, count: chars.count) as CFString
        let cascaded = CTFontCreateForString(base, string, CFRange(location: 0, length: chars.count))
        if italic && !CTFontGetSymbolicTraits(cascaded).contains(.traitItalic) && CTFontGetMatrix(cascaded).c == 0 {
            var matrix = Self.obliqueMatrix
            return CTFontCreateCopyWithAttributes(cascaded, CTFontGetSize(cascaded), &matrix, nil)
        }
        return cascaded
    }

    func advance(font name: String, size: Float, codepoint: UInt32) -> Float {
        let fontKey = FontKey(name: name, size: Int((size * 4).rounded()), italic: false)
        let key = AdvanceKey(font: fontKey, codepoint: codepoint)
        if let cached = advances[key] { return cached }
        let ctFont = renderingFont(name, size: size, codepoint: codepoint, italic: false)
        var chars = DieselFontRegistry.utf16(codepoint)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        _ = CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, chars.count)
        var sizes = [CGSize](repeating: .zero, count: glyphs.count)
        let total = CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyphs, &sizes, glyphs.count)
        let value = Float(total > 0 ? total : Double(size) * 0.5)
        advances[key] = value
        return value
    }

    func lineHeight(font name: String, size: Float) -> Float {
        let key = FontKey(name: name, size: Int((size * 4).rounded()), italic: false)
        if let cached = lineHeights[key] { return cached }
        let ctFont = font(name, size: size, italic: false)
        let height = Float(CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont))
        let value = max(height, size * 1.1)
        lineHeights[key] = value
        return value
    }
}

/// White glyph bitmaps (one texture per character, font, size and style) kept in a byte-bounded LRU cache.
final class DieselGlyphCache {
    struct Bitmap {
        let texture: SKTexture
        // Ink bounds relative to the original top-left cell, in canvas units.
        let rect: CGRect
        let pixelSize: CGSize
    }

    private let fonts: DieselFontRegistry
    private var textures: [Key: (bitmap: Bitmap, cost: Int, lastUse: Int)] = [:]
    private var emptyKeys: Set<Key> = []
    private var totalBytes = 0
    private var frame = 0
    var renderScale: CGFloat = 2
    let capacity = 1500
    let budgetBytes = 24 << 20

    private struct Key: Hashable {
        let font: String
        let size: Int
        let text: String
        let italic: Bool
        let scale: Int
        let width: Int
        let height: Int
    }

    init(fonts: DieselFontRegistry) {
        self.fonts = fonts
    }

    func beginFrame() {
        frame += 1
    }

    func texture(font: String, size: Float, text: String, box: CGSize, italic: Bool = false) -> Bitmap? {
        guard !text.isEmpty,
              box.width > 0, box.height > 0,
              box.width.isFinite, box.height.isFinite,
              !text.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        let key = Key(font: font, size: Int((size * 4).rounded()), text: text, italic: italic,
                      scale: Int((renderScale * 4).rounded()),
                      width: Int((box.width * 4).rounded()), height: Int((box.height * 4).rounded()))
        if var hit = textures[key] {
            hit.lastUse = frame
            textures[key] = hit
            return hit.bitmap
        }
        if emptyKeys.contains(key) { return nil }
        guard let bitmap = render(font: font, size: size, text: text, box: box, italic: italic) else {
            if emptyKeys.count >= 512 { emptyKeys.removeAll(keepingCapacity: true) }
            emptyKeys.insert(key)
            return nil
        }
        let cost = Int(bitmap.pixelSize.width * bitmap.pixelSize.height * 4)
        textures[key] = (bitmap, cost, frame)
        totalBytes += cost
        if totalBytes > budgetBytes || textures.count > capacity {
            evict()
        }
        return bitmap
    }

    private func evict() {
        let targetBytes = budgetBytes * 3 / 4
        let targetCount = capacity * 3 / 4
        for (oldKey, value) in textures.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            if totalBytes <= targetBytes && textures.count <= targetCount { break }
            if value.lastUse >= frame - 1 { continue }
            if let removed = textures.removeValue(forKey: oldKey) {
                totalBytes -= removed.cost
            }
        }
    }

    private func render(font name: String, size: Float, text: String, box: CGSize, italic: Bool) -> Bitmap? {
        let codepoint = text.unicodeScalars.first?.value ?? 0x20
        let baseFont = fonts.font(name, size: size, italic: false)
        let ctFont = fonts.renderingFont(name, size: size, codepoint: codepoint, italic: italic)
        let scale = max(1, min(2, renderScale))
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): UIColor.white.cgColor,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        // Compute baseline from the line's base font so fallback/italic glyphs stay vertically aligned.
        let ascent = CTFontGetAscent(baseFont)
        let descent = CTFontGetDescent(baseFont)
        let baseline = (box.height - (ascent + descent)) / 2 + descent
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let x = (box.width - width) / 2
        // An advance is a pen movement. Accents, descenders and italic overhangs can
        // extend beyond it. Round the ink outwards with a one-pixel antialiasing border.
        let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        guard !ink.isEmpty else { return nil }
        let pixels = ink.offsetBy(dx: x, dy: baseline)
            .applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -1, dy: -1)
        let pixW = min(max(1, Int(pixels.width)), 1024)
        let pixH = min(max(1, Int(pixels.height)), 1024)
        let clampedPixels = CGRect(x: pixels.minX, y: pixels.minY, width: CGFloat(pixW), height: CGFloat(pixH))
        let bounds = clampedPixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        guard let context = CGContext(data: nil, width: pixW, height: pixH,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.setShouldAntialias(true)
        context.setShouldSmoothFonts(false)
        context.textPosition = CGPoint(x: x - bounds.minX, y: baseline - bounds.minY)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return nil }
        let texture = SKTexture(cgImage: image)
        texture.filteringMode = .linear
        let rect = CGRect(x: bounds.minX, y: box.height - bounds.maxY, width: bounds.width, height: bounds.height)
        return Bitmap(texture: texture, rect: rect, pixelSize: CGSize(width: pixW, height: pixH))
    }

    func purgeInactive() {
        emptyKeys.removeAll()
        var nextBytes = 0
        textures = textures.filter { _, value in
            if value.lastUse == frame {
                nextBytes += value.cost
                return true
            }
            return false
        }
        totalBytes = nextBytes
    }

    func removeAll() {
        emptyKeys.removeAll()
        textures.removeAll()
        totalBytes = 0
    }
}
