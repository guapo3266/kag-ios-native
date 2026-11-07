import Foundation

/// Rectangle in KAG logical coordinates (origin top-left, y grows downwards).
public struct KAGRect: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let zero = KAGRect(x: 0, y: 0, width: 0, height: 0)

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px < x + width && py >= y && py < y + height
    }
}

/// Alpha-trim metadata recorded by `tools/pack_assets.py` for every PNG sprite.
public struct ImageGeometry: Codable, Equatable {
    public var origW: Int
    public var origH: Int
    public var cropX: Int
    public var cropY: Int
    public var cropW: Int
    public var cropH: Int

    public init(origW: Int, origH: Int, cropX: Int, cropY: Int, cropW: Int, cropH: Int) {
        self.origW = origW
        self.origH = origH
        self.cropX = cropX
        self.cropY = cropY
        self.cropW = cropW
        self.cropH = cropH
    }

    public static func full(width: Int, height: Int) -> ImageGeometry {
        ImageGeometry(origW: width, origH: height, cropX: 0, cropY: 0, cropW: width, cropH: height)
    }

    public var isTrimmed: Bool {
        cropX != 0 || cropY != 0 || cropW != origW || cropH != origH
    }

    /// `true` when the stored texture is the 1x1 placeholder of a fully transparent image.
    public var isFullyTransparent: Bool {
        cropW == 1 && cropH == 1 && (origW > 1 || origH > 1) && cropX == 0 && cropY == 0
    }

    /// Where the trimmed texture must be drawn (KAG top-left coordinates, relative to the
    /// image box) when the full canvas is displayed at `displayWidth x displayHeight`.
    public func cropFrame(displayWidth: Double, displayHeight: Double) -> KAGRect {
        let sx = origW > 0 ? displayWidth / Double(origW) : 1
        let sy = origH > 0 ? displayHeight / Double(origH) : 1
        return KAGRect(x: Double(cropX) * sx, y: Double(cropY) * sy, width: Double(cropW) * sx, height: Double(cropH) * sy)
    }
}

/// RGBA colour with components in 0...1.
public struct KAGColor: Codable, Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init(rgb: UInt32, alpha: Double = 1) {
        red = Double((rgb >> 16) & 0xFF) / 255
        green = Double((rgb >> 8) & 0xFF) / 255
        blue = Double(rgb & 0xFF) / 255
        self.alpha = alpha
    }

    public static let white = KAGColor(red: 1, green: 1, blue: 1)
    public static let black = KAGColor(red: 0, green: 0, blue: 0)
    public static let clear = KAGColor(red: 0, green: 0, blue: 0, alpha: 0)

    public func withAlpha(_ value: Double) -> KAGColor {
        KAGColor(red: red, green: green, blue: blue, alpha: value)
    }

    public var hexString: String {
        let r = Int((red * 255).rounded()), g = Int((green * 255).rounded()), b = Int((blue * 255).rounded())
        return String(format: "0x%02x%02x%02x", r, g, b)
    }

    private static let named: [String: UInt32] = [
        "black": 0x000000, "white": 0xFFFFFF, "red": 0xFF0000, "green": 0x008000, "blue": 0x0000FF,
        "yellow": 0xFFFF00, "cyan": 0x00FFFF, "aqua": 0x00FFFF, "magenta": 0xFF00FF, "fuchsia": 0xFF00FF,
        "gray": 0x808080, "grey": 0x808080, "silver": 0xC0C0C0, "maroon": 0x800000, "olive": 0x808000,
        "lime": 0x00FF00, "teal": 0x008080, "navy": 0x000080, "purple": 0x800080, "orange": 0xFFA500,
        "pink": 0xFFC0CB, "brown": 0xA52A2A, "gold": 0xFFD700, "skyblue": 0x87CEEB, "lightskyblue": 0x87CEFA,
        "darkgray": 0xA9A9A9, "lightgray": 0xD3D3D3, "dimgray": 0x696969, "crimson": 0xDC143C,
        "violet": 0xEE82EE, "indigo": 0x4B0082, "beige": 0xF5F5DC, "ivory": 0xFFFFF0, "khaki": 0xF0E68C,
        "salmon": 0xFA8072, "coral": 0xFF7F50, "tomato": 0xFF6347, "turquoise": 0x40E0D0, "tan": 0xD2B48C,
        "chocolate": 0xD2691E, "orchid": 0xDA70D6, "plum": 0xDDA0DD, "lavender": 0xE6E6FA, "snow": 0xFFFAFA,
    ]

    /// Parses `0xRRGGBB`, `#RGB`, `#RRGGBB`, `#RRGGBBAA`, `rgb()/rgba()` and CSS colour names
    /// (`$.convertColor` semantics). Returns `nil` for empty or unknown values.
    public static func parse(_ raw: String) -> KAGColor? {
        let value = KAGText.trim(raw).lowercased()
        if value.isEmpty { return nil }
        if value == "transparent" || value == "none" { return .clear }
        if value.hasPrefix("0x") {
            let hex = String(value.dropFirst(2))
            guard let v = UInt32(hex, radix: 16) else { return nil }
            if hex.count == 8 {
                return KAGColor(rgb: v & 0xFFFFFF, alpha: Double((v >> 24) & 0xFF) / 255)
            }
            return KAGColor(rgb: v)
        }
        if value.hasPrefix("#") {
            let hex = String(value.dropFirst())
            switch hex.count {
            case 3:
                guard let v = UInt32(hex, radix: 16) else { return nil }
                let r = (v >> 8) & 0xF, g = (v >> 4) & 0xF, b = v & 0xF
                return KAGColor(rgb: (r * 17) << 16 | (g * 17) << 8 | (b * 17))
            case 6:
                guard let v = UInt32(hex, radix: 16) else { return nil }
                return KAGColor(rgb: v)
            case 8:
                guard let v = UInt32(hex, radix: 16) else { return nil }
                return KAGColor(rgb: v >> 8, alpha: Double(v & 0xFF) / 255)
            default:
                return nil
            }
        }
        if value.hasPrefix("rgb") {
            guard let open = value.firstIndex(of: "("), let close = value.lastIndex(of: ")"), open < close else { return nil }
            let parts = value[value.index(after: open)..<close].split(separator: ",").map { KAGText.trim(String($0)) }
            guard parts.count >= 3,
                  let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]) else { return nil }
            let a = parts.count > 3 ? (Double(parts[3]) ?? 1) : 1
            return KAGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: a)
        }
        if let rgb = KAGColor.named[value] {
            return KAGColor(rgb: rgb)
        }
        if let v = UInt32(value, radix: 16), value.count == 6 {
            return KAGColor(rgb: v)
        }
        return nil
    }

    /// `$.convertOpacity`: 0...255 -> 0...1.
    public static func opacity(fromKAG raw: String, default defaultValue: Double = 1) -> Double {
        guard let v = JSNumber.parseFloat(raw) else { return defaultValue }
        return max(0, min(1, v / 255))
    }
}
