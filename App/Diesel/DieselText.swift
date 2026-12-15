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

    private struct FontKey: Hashable {
        let name: String
        let size: Int  // quarter points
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

    func font(_ name: String, size: Float) -> CTFont {
        let key = FontKey(name: name, size: Int((size * 4).rounded()))
        if let font = fonts[key] { return font }
        let pointSize = CGFloat(max(1, size))
        let font: CTFont
        if let descriptor = descriptor(for: name) {
            font = CTFontCreateWithFontDescriptor(descriptor, pointSize, nil)
        } else {
            font = CTFontCreateWithName(DieselFontRegistry.fallbackName as CFString, pointSize, nil)
        }
        fonts[key] = font
        return font
    }

    private static func utf16(_ codepoint: UInt32) -> [UniChar] {
        guard let scalar = Unicode.Scalar(codepoint) else { return [0xFFFD] }
        return Array(String(Character(scalar)).utf16)
    }

    /// Font that really contains the character (CoreText cascade for missing glyphs).
    func renderingFont(_ name: String, size: Float, codepoint: UInt32) -> CTFont {
        let base = font(name, size: size)
        var chars = DieselFontRegistry.utf16(codepoint)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        if CTFontGetGlyphsForCharacters(base, &chars, &glyphs, chars.count), glyphs.first != 0 {
            return base
        }
        let string = String(utf16CodeUnits: chars, count: chars.count) as CFString
        return CTFontCreateForString(base, string, CFRange(location: 0, length: chars.count))
    }

    func advance(font name: String, size: Float, codepoint: UInt32) -> Float {
        let fontKey = FontKey(name: name, size: Int((size * 4).rounded()))
        let key = AdvanceKey(font: fontKey, codepoint: codepoint)
        if let cached = advances[key] { return cached }
        let ctFont = renderingFont(name, size: size, codepoint: codepoint)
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
        let key = FontKey(name: name, size: Int((size * 4).rounded()))
        if let cached = lineHeights[key] { return cached }
        let ctFont = font(name, size: size)
        let height = Float(CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont))
        let value = max(height, size * 1.1)
        lineHeights[key] = value
        return value
    }
}

/// White glyph bitmaps (one texture per character, font and size) kept in an LRU cache.
final class DieselGlyphCache {
    struct Bitmap {
        let texture: SKTexture
        // Ink bounds relative to the original top-left cell, in canvas units.
        let rect: CGRect
    }

    private let fonts: DieselFontRegistry
    private var textures: [Key: (bitmap: Bitmap, lastUse: Int)] = [:]
    private var frame = 0
    var renderScale: CGFloat = 2
    let capacity = 3000

    private struct Key: Hashable {
        let font: String
        let size: Int
        let text: String
        let scale: Int
        let width: CGFloat
        let height: CGFloat
    }

    init(fonts: DieselFontRegistry) {
        self.fonts = fonts
    }

    func beginFrame() {
        frame += 1
    }

    func texture(font: String, size: Float, text: String, box: CGSize) -> Bitmap? {
        guard !text.isEmpty, text != " ", box.width > 0, box.height > 0 else { return nil }
        let key = Key(font: font, size: Int((size * 4).rounded()), text: text, scale: Int(renderScale * 4),
                      width: box.width, height: box.height)
        if var hit = textures[key] {
            hit.lastUse = frame
            textures[key] = hit
            return hit.bitmap
        }
        guard let texture = render(font: font, size: size, text: text, box: box) else { return nil }
        textures[key] = (texture, frame)
        if textures.count > capacity {
            let cutoff = textures.values.map { $0.lastUse }.sorted()[textures.count / 4]
            textures = textures.filter { $0.value.lastUse > cutoff || $0.value.lastUse == frame }
        }
        return texture
    }

    private func render(font name: String, size: Float, text: String, box: CGSize) -> Bitmap? {
        let codepoint = text.unicodeScalars.first?.value ?? 0x20
        let ctFont = fonts.renderingFont(name, size: size, codepoint: codepoint)
        let scale = max(1, renderScale)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): UIColor.white.cgColor,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let ascent = CTFontGetAscent(ctFont)
        let descent = CTFontGetDescent(ctFont)
        // Baseline: the glyph box is the line box DieselCore laid out; centre ascent+descent in it.
        let baseline = (box.height - (ascent + descent)) / 2 + descent
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let x = (box.width - width) / 2
        // An advance is a pen movement. Accents, descenders and italic overhangs can
        // extend beyond it. Round the ink outwards with a one-pixel antialiasing border.
        let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        guard !ink.isEmpty else { return nil }
        let pixels = ink.offsetBy(dx: x, dy: baseline)
            .applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -1, dy: -1)
        let bounds = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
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
        return Bitmap(texture: texture, rect: rect)
    }

    func purgeInactive() {
        textures = textures.filter { $0.value.lastUse == frame }
    }

    func removeAll() {
        textures.removeAll()
    }
}
