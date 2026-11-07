import KAGCore
import UIKit

/// Maps KAG/CSS font descriptions (`userFace`, `face`, `bold`, `italic`) to `UIFont`.
enum KAGFontResolver {
    private static let aliases: [String: String] = [
        "yumincho": "HiraMinProN-W3", "游明朝": "HiraMinProN-W3", "ｍｓ ｐ明朝": "HiraMinProN-W3", "ms pmincho": "HiraMinProN-W3",
        "serif": "HiraMinProN-W3", "hiragino mincho pron": "HiraMinProN-W3", "yukyokasho yoko": "HiraMinProN-W3",
        "yu gothic": "HiraginoSans-W3", "yugothic": "HiraginoSans-W3", "游ゴシック体": "HiraginoSans-W3",
        "ヒラギノ角ゴシック pro": "HiraKakuProN-W3", "hiragino kaku gothic pro": "HiraKakuProN-W3", "メイリオ": "HiraginoSans-W3",
        "meiryo": "HiraginoSans-W3", "osaka": "HiraginoSans-W3", "ｍｓ ｐゴシック": "HiraginoSans-W3", "ms pgothic": "HiraginoSans-W3",
        "arial": "ArialMT", "quicksand": "AvenirNext-Regular", "monospace": "Menlo-Regular",
    ]

    private static var cache: [String: UIFont] = [:]

    static func font(for style: FontStyle) -> UIFont {
        let cacheKey = "\(style.face)|\(style.size)|\(style.bold)|\(style.italic)"
        if let cached = cache[cacheKey] { return cached }
        let size = CGFloat(max(1, style.size))
        var base: UIFont?
        for raw in style.face.components(separatedBy: ",") {
            let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t"))
            guard !name.isEmpty else { continue }
            if name.lowercased() == "sans-serif" || name.lowercased() == "system-ui" {
                base = UIFont.systemFont(ofSize: size)
                break
            }
            if let font = UIFont(name: name, size: size) {
                base = font
                break
            }
            if let alias = aliases[name.lowercased()], let font = UIFont(name: alias, size: size) {
                base = font
                break
            }
        }
        var font = base ?? UIFont.systemFont(ofSize: size)
        var traits: UIFontDescriptor.SymbolicTraits = []
        if style.bold { traits.insert(.traitBold) }
        if style.italic { traits.insert(.traitItalic) }
        if !traits.isEmpty {
            if let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits)) {
                font = UIFont(descriptor: descriptor, size: size)
            } else if style.bold {
                font = UIFont.boldSystemFont(ofSize: size)
            }
        }
        cache[cacheKey] = font
        return font
    }
}

extension KAGColor {
    var uiColor: UIColor {
        UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha))
    }
}

/// Where each character of a laid-out message sits, so the typewriter can reveal a bitmap
/// that was drawn once with a crop mask instead of re-rendering the text for every character.
struct TextRevealMap {
    /// One full-width band per line fragment (text-box coordinates, top-left origin). Bands
    /// are contiguous so shadows and edges below a line stay inside its band.
    let bands: [CGRect]
    /// Line fragment of the `i`-th character (grapheme cluster, the VM's unit).
    let characterLine: [Int]
    /// Right edge of the `i`-th character on its line.
    let characterMaxX: [CGFloat]

    var characterCount: Int { characterLine.count }

    /// Rectangles that show the first `count` characters (at most two: every finished line
    /// as one block, then the current line up to the last revealed character).
    func rects(revealing count: Int) -> [CGRect] {
        guard count > 0, !characterLine.isEmpty, !bands.isEmpty else { return [] }
        let last = min(count, characterLine.count) - 1
        let line = min(characterLine[last], bands.count - 1)
        var result: [CGRect] = []
        if line > 0 {
            let top = bands[0].minY
            let bottom = bands[line - 1].maxY
            result.append(CGRect(x: bands[0].minX, y: top, width: bands[0].width, height: bottom - top))
        }
        let band = bands[line]
        let right = min(band.maxX, max(band.minX, characterMaxX[last]))
        result.append(CGRect(x: band.minX, y: band.minY, width: right - band.minX, height: band.height))
        return result
    }
}

/// Result of laying out message text into a bitmap.
struct RenderedText {
    let image: UIImage?
    /// Position just after the last revealed character (text-box coordinates, top-left origin).
    let caret: CGPoint
    /// Hit rectangles of `[link]` runs (text-box coordinates).
    let linkRects: [String: [CGRect]]
    /// Character geometry for mask-based typing (`nil` for vertical text).
    var reveal: TextRevealMap? = nil
}

/// Renders KAG message runs with TextKit: per-run fonts, colours, shadows and edges, a stable
/// layout for the typewriter (unrevealed glyphs are drawn transparent), vertical text and
/// link hit areas.
enum MessageTextRenderer {
    static func plainString(_ runs: [TextRun]) -> String {
        runs.map { $0.text }.joined()
    }

    /// UTF-16 offset of the `characters`-th Swift `Character` (VM counts grapheme clusters).
    static func utf16Offset(in text: String, characters: Int) -> Int {
        let clamped = max(0, min(characters, text.count))
        let index = text.index(text.startIndex, offsetBy: clamped)
        return text.utf16.distance(from: text.utf16.startIndex, to: index)
    }

    static func attributed(_ runs: [TextRun], revealed: Int?, lineSpacing: CGFloat, pitch: CGFloat,
                           alignment: NSTextAlignment, edgePass: Bool, linkColorOverrides: [String: KAGColor] = [:]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byCharWrapping
        for run in runs {
            let font = KAGFontResolver.font(for: run.font)
            var color = run.font.color
            if let link = run.linkID, let override = linkColorOverrides[link] {
                color = override
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: paragraph,
                .kern: pitch,
            ]
            if edgePass {
                if let edge = run.font.edge {
                    attributes[.foregroundColor] = edge.uiColor
                    attributes[.strokeColor] = edge.uiColor
                    attributes[.strokeWidth] = NSNumber(value: Double(max(3, 600 / max(12, run.font.size))))
                } else {
                    attributes[.foregroundColor] = UIColor.clear
                }
            } else {
                attributes[.foregroundColor] = color.uiColor
                if let shadowColor = run.font.shadow {
                    let shadow = NSShadow()
                    shadow.shadowColor = shadowColor.uiColor
                    shadow.shadowOffset = CGSize(width: 2, height: 2)
                    shadow.shadowBlurRadius = 2
                    attributes[.shadow] = shadow
                }
            }
            result.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        if let revealed = revealed {
            let offset = utf16Offset(in: result.string, characters: revealed)
            let length = result.length - offset
            if length > 0 {
                let hidden = NSRange(location: offset, length: length)
                result.addAttribute(.foregroundColor, value: UIColor.clear, range: hidden)
                result.addAttribute(.strokeColor, value: UIColor.clear, range: hidden)
                result.removeAttribute(.shadow, range: hidden)
            }
        }
        return result
    }

    static func render(runs: [TextRun], revealed: Int?, size: CGSize, lineSpacing: CGFloat, pitch: CGFloat,
                       vertical: Bool, alignment: NSTextAlignment = .left, scale: CGFloat,
                       linkColors: [String: KAGColor] = [:], withReveal: Bool = true) -> RenderedText {
        let start = CACurrentMediaTime()
        defer {
            PerformanceMonitor.shared.add("texto", seconds: CACurrentMediaTime() - start)
        }
        guard size.width > 0, size.height > 0, !runs.isEmpty else {
            return RenderedText(image: nil, caret: .zero, linkRects: [:])
        }
        if vertical {
            return renderVertical(runs: runs, revealed: revealed, size: size, lineSpacing: lineSpacing, pitch: pitch, scale: scale)
        }
        let fill = attributed(runs, revealed: revealed, lineSpacing: lineSpacing, pitch: pitch, alignment: alignment,
                              edgePass: false, linkColorOverrides: linkColors)
        let hasEdge = runs.contains { $0.font.edge != nil }
        let storage = NSTextStorage(attributedString: fill)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)

        var edgeLayout: NSLayoutManager?
        var edgeStorage: NSTextStorage?
        if hasEdge {
            let edgeText = attributed(runs, revealed: revealed, lineSpacing: lineSpacing, pitch: pitch, alignment: alignment, edgePass: true)
            let s = NSTextStorage(attributedString: edgeText)
            let l = NSLayoutManager()
            let c = NSTextContainer(size: container.size)
            c.lineFragmentPadding = 0
            l.addTextContainer(c)
            s.addLayoutManager(l)
            l.ensureLayout(for: c)
            edgeLayout = l
            edgeStorage = s
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let glyphRange = layout.glyphRange(for: container)
        let image = renderer.image { _ in
            if let edgeLayout = edgeLayout, let edgeContainer = edgeLayout.textContainers.first {
                edgeLayout.drawGlyphs(forGlyphRange: edgeLayout.glyphRange(for: edgeContainer), at: .zero)
            }
            layout.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
        }
        _ = edgeStorage

        // Caret after the last revealed character.
        var caret = CGPoint.zero
        let text = storage.string
        let revealedCount = revealed ?? text.count
        if revealedCount > 0 {
            let offset = utf16Offset(in: text, characters: revealedCount)
            let charRange = NSRange(location: max(0, offset - 1), length: offset > 0 ? 1 : 0)
            let glyphs = layout.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            caret = CGPoint(x: rect.maxX, y: rect.minY)
        }

        // Link hit rectangles.
        var links: [String: [CGRect]] = [:]
        var location = 0
        for run in runs {
            let length = (run.text as NSString).length
            if let link = run.linkID, length > 0 {
                let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: location, length: length), actualCharacterRange: nil)
                layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                               in: container) { rect, _ in
                    links[link, default: []].append(rect)
                }
            }
            location += length
        }
        let reveal = withReveal ? revealMap(text: text, layout: layout, container: container, glyphRange: glyphRange, size: size) : nil
        return RenderedText(image: image, caret: caret, linkRects: links, reveal: reveal)
    }

    /// Per-character line and right edge of a finished layout (one pass over the text).
    private static func revealMap(text: String, layout: NSLayoutManager, container: NSTextContainer,
                                  glyphRange: NSRange, size: CGSize) -> TextRevealMap {
        var fragments: [(rect: CGRect, glyphs: NSRange)] = []
        layout.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, glyphs, _ in
            fragments.append((rect: rect, glyphs: glyphs))
        }
        // Generous horizontal padding keeps shadows and edges at the line ends visible.
        let pad: CGFloat = 12
        var bands: [CGRect] = []
        for (i, fragment) in fragments.enumerated() {
            let top = i == 0 ? min(0, fragment.rect.minY) - pad : fragment.rect.minY
            let bottom = i == fragments.count - 1 ? max(size.height, fragment.rect.maxY) + pad : fragments[i + 1].rect.minY
            bands.append(CGRect(x: -pad, y: top, width: size.width + pad * 2, height: max(0, bottom - top)))
        }
        var characterLine: [Int] = []
        var characterMaxX: [CGFloat] = []
        characterLine.reserveCapacity(text.count)
        characterMaxX.reserveCapacity(text.count)
        var utf16Location = 0
        var line = 0
        for character in text {
            let length = character.utf16.count
            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: utf16Location, length: length), actualCharacterRange: nil)
            utf16Location += length
            guard glyphs.length > 0, !fragments.isEmpty else {
                characterLine.append(characterLine.last ?? 0)
                characterMaxX.append(characterMaxX.last ?? 0)
                continue
            }
            while line + 1 < fragments.count && glyphs.location >= fragments[line + 1].glyphs.location {
                line += 1
            }
            characterLine.append(line)
            if character.isNewline {
                characterMaxX.append(bands[line].maxX)
            } else {
                characterMaxX.append(layout.boundingRect(forGlyphRange: glyphs, in: container).maxX)
            }
        }
        return TextRevealMap(bands: bands, characterLine: characterLine, characterMaxX: characterMaxX)
    }

    /// Vertical writing: columns from right to left, characters top to bottom.
    private static func renderVertical(runs: [TextRun], revealed: Int?, size: CGSize, lineSpacing: CGFloat, pitch: CGFloat, scale: CGFloat) -> RenderedText {
        struct Cell {
            let character: String
            let style: FontStyle
            let frame: CGRect
        }
        var cells: [Cell] = []
        let maxSize = CGFloat(runs.map { $0.font.size }.max() ?? 27)
        let columnWidth = maxSize + lineSpacing
        var column = 0
        var y: CGFloat = 0
        for run in runs {
            let fontSize = CGFloat(run.font.size)
            for ch in run.text {
                if ch == "\n" {
                    column += 1
                    y = 0
                    continue
                }
                let advance = fontSize + pitch
                if y + fontSize > size.height {
                    column += 1
                    y = 0
                }
                let x = size.width - CGFloat(column + 1) * columnWidth + (columnWidth - fontSize) / 2
                cells.append(Cell(character: String(ch), style: run.font, frame: CGRect(x: x, y: y, width: fontSize, height: fontSize)))
                y += advance
            }
        }
        let visible = min(cells.count, revealed ?? cells.count)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            for cell in cells.prefix(visible) {
                let font = KAGFontResolver.font(for: cell.style)
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: cell.style.color.uiColor]
                if let shadowColor = cell.style.shadow {
                    let shadow = NSShadow()
                    shadow.shadowColor = shadowColor.uiColor
                    shadow.shadowOffset = CGSize(width: 2, height: 2)
                    shadow.shadowBlurRadius = 2
                    attributes[.shadow] = shadow
                }
                let string = NSAttributedString(string: cell.character, attributes: attributes)
                let measured = string.size()
                let origin = CGPoint(x: cell.frame.midX - measured.width / 2, y: cell.frame.midY - measured.height / 2)
                if let edge = cell.style.edge {
                    let outline = NSAttributedString(string: cell.character, attributes: [
                        .font: font, .strokeColor: edge.uiColor, .foregroundColor: edge.uiColor,
                        .strokeWidth: NSNumber(value: Double(max(3, 600 / max(12, cell.style.size)))),
                    ])
                    outline.draw(at: origin)
                }
                string.draw(at: origin)
            }
        }
        let caretCell = visible > 0 ? cells[visible - 1].frame : CGRect(x: size.width - columnWidth, y: 0, width: 0, height: 0)
        return RenderedText(image: image, caret: CGPoint(x: caretCell.minX, y: caretCell.maxY), linkRects: [:])
    }

    /// Single-block text image (ptext, glink, edit boxes).
    static func renderLabel(_ text: String, style: FontStyle, width: CGFloat?, alignment: NSTextAlignment, scale: CGFloat) -> UIImage? {
        guard !text.isEmpty else { return nil }
        let run = TextRun(text: text, font: style)
        let probe = attributed([run], revealed: nil, lineSpacing: 0, pitch: 0, alignment: alignment, edgePass: false)
        let maxWidth = width ?? 4096
        var bounds = probe.boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        bounds.size.width = ceil(width ?? bounds.width) + 4
        bounds.size.height = ceil(bounds.height) + 4
        return render(runs: [run], revealed: nil, size: bounds.size, lineSpacing: 0, pitch: 0, vertical: false,
                      alignment: alignment, scale: scale, withReveal: false).image
    }
}
