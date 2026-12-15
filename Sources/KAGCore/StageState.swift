import Foundation

/// Reference to an image payload (normalised asset key + alpha-trim geometry).
public struct ImageRef: Codable, Equatable, Hashable {
    public var key: String
    public var geometry: ImageGeometry?

    public init(key: String, geometry: ImageGeometry?) {
        self.key = key
        self.geometry = geometry
    }

    /// Natural (untrimmed) size of the image, when known.
    public var naturalWidth: Double? { geometry.map { Double($0.origW) } }
    public var naturalHeight: Double? { geometry.map { Double($0.origH) } }

    public static func == (lhs: ImageRef, rhs: ImageRef) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// Resolved text style of a message run or `[ptext]`.
public struct FontStyle: Codable, Equatable {
    public var size: Double
    public var color: KAGColor
    public var bold: Bool
    public var italic: Bool
    public var face: String
    public var shadow: KAGColor?
    public var edge: KAGColor?

    public init(size: Double = 27, color: KAGColor = .white, bold: Bool = false, italic: Bool = false,
                face: String = "", shadow: KAGColor? = nil, edge: KAGColor? = nil) {
        self.size = size
        self.color = color
        self.bold = bold
        self.italic = italic
        self.face = face
        self.shadow = shadow
        self.edge = edge
    }
}

/// A run of message text with a uniform style. `"\n"` runs are line breaks (`[r]`).
public struct TextRun: Codable, Equatable {
    public var text: String
    public var font: FontStyle
    /// Set while inside `[link]` ... `[endlink]`; the renderer turns these glyphs into a hit area.
    public var linkID: String?

    public init(text: String, font: FontStyle, linkID: String? = nil) {
        self.text = text
        self.font = font
        self.linkID = linkID
    }

    public var isLineBreak: Bool { text == "\n" }
}

public struct LayerImageState: Codable, Equatable {
    public var id: String
    public var names: [String]
    public var image: ImageRef
    public var x: Double
    public var y: Double
    public var width: Double?
    public var height: Double?
    public var zIndex: Int
    public var order: Int
    public var opacity: Double
    public var visible: Bool
    public var reflect: Bool
}

public struct CharaPartState: Codable, Equatable {
    public var part: String
    /// `nil` renders the part as transparent (`storage="none"`).
    public var image: ImageRef?
    public var zIndex: Int
}

public struct CharaState: Codable, Equatable {
    public var name: String
    public var layer: String
    public var base: ImageRef
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var zIndex: Int
    public var order: Int
    public var reflect: Bool
    public var opacity: Double
    public var visible: Bool
    public var parts: [CharaPartState]

    /// Parts sorted for drawing (stable by declaration order for equal `zIndex`).
    public var sortedParts: [CharaPartState] {
        parts.enumerated().sorted { lhs, rhs in
            lhs.element.zIndex != rhs.element.zIndex ? lhs.element.zIndex < rhs.element.zIndex : lhs.offset < rhs.offset
        }.map { $0.element }
    }
}

public struct PTextState: Codable, Equatable {
    public var id: String
    public var names: [String]
    public var layer: String
    public var x: Double
    public var y: Double
    public var width: Double?
    public var text: String
    public var font: FontStyle
    public var align: String
    public var zIndex: Int
    public var order: Int
    public var opacity: Double
    public var visible: Bool
}

/// Foreground layer `0...n` (also used for `base`).
public struct ForegroundLayerState: Codable, Equatable {
    public var name: String
    public var visible: Bool
    public var opacity: Double
    public var offsetX: Double
    public var offsetY: Double
    public var images: [LayerImageState]
    public var charas: [CharaState]
    public var ptexts: [PTextState]

    public init(name: String, visible: Bool) {
        self.name = name
        self.visible = visible
        opacity = 1
        offsetX = 0
        offsetY = 0
        images = []
        charas = []
        ptexts = []
    }

    public var isEmpty: Bool { images.isEmpty && charas.isEmpty && ptexts.isEmpty }
}

public struct BackgroundState: Codable, Equatable {
    public var image: ImageRef?
    public var color: KAGColor?

    public init(image: ImageRef? = nil, color: KAGColor? = nil) {
        self.image = image
        self.color = color
    }
}

public struct MessageLayerState: Codable, Equatable {
    public var index: Int
    public var visible: Bool
    public var rect: KAGRect
    public var frame: ImageRef?
    public var color: KAGColor
    public var opacity: Double
    public var marginLeft: Double
    public var marginTop: Double
    public var marginRight: Double
    public var marginBottom: Double
    public var lineSpacing: Double
    public var pitch: Double
    public var vertical: Bool
    public var runs: [TextRun]
    /// Number of characters already revealed by the typewriter.
    public var revealed: Int
    public var ptexts: [PTextState]
    public var showGlyph: Bool

    public var name: String { "message\(index)" }

    public var characterCount: Int {
        runs.reduce(0) { $0 + $1.text.count }
    }

    public var plainText: String {
        runs.map { $0.text }.joined()
    }
}

public struct LayerPage: Codable, Equatable {
    public var background: BackgroundState
    public var layers: [ForegroundLayerState]
    public var messages: [MessageLayerState]

    public func layerIndex(_ name: String) -> Int? {
        layers.firstIndex { $0.name == name }
    }
}

public struct ButtonTipState: Codable, Equatable {
    public var image: ImageRef
    public var position: String
    public var x: Double
    public var y: Double
    public var margin: Double
    public var fade: Double
}

public struct ButtonState: Codable, Equatable {
    public var id: String
    public var names: [String]
    public var graphic: ImageRef?
    public var enterImage: ImageRef?
    public var clickImage: ImageRef?
    public var x: Double
    public var y: Double
    public var width: Double?
    public var height: Double?
    public var fix: Bool
    public var role: String
    public var storage: String?
    public var target: String?
    public var exp: String
    public var preexpValue: String
    public var hint: String
    public var clickse: String
    public var enterse: String
    public var leavese: String
    public var autoNext: String
    public var savesnap: Bool
    public var visible: Bool
    public var clicked: Bool
    public var zIndex: Int
    public var order: Int
    /// `[glink]` text button (no graphic).
    public var text: String?
    public var font: FontStyle?
    public var backgroundColor: KAGColor?
    public var clearMessages: Bool
    /// `button_ex` extensions.
    public var tip: ButtonTipState?
    public var exEnterImage: ImageRef?
    public var exClickImage: ImageRef?
    public var disableExp: String

    /// Match SpriteKit's proportional sizing when a script specifies just one dimension.
    public var size: (width: Double, height: Double) {
        if let w = graphic?.naturalWidth, let h = graphic?.naturalHeight, w > 0, h > 0 {
            if let width, height == nil { return (width, h * width / w) }
            if let height, width == nil { return (w * height / h, height) }
        }
        return (width ?? graphic?.naturalWidth ?? 200, height ?? graphic?.naturalHeight ?? 50)
    }

    public var frame: KAGRect {
        let s = size
        return KAGRect(x: x, y: y, width: s.width, height: s.height)
    }

    public static func == (lhs: ButtonState, rhs: ButtonState) -> Bool {
        lhs.id == rhs.id && lhs.graphic == rhs.graphic && lhs.x == rhs.x && lhs.y == rhs.y && lhs.visible == rhs.visible
            && lhs.width == rhs.width && lhs.height == rhs.height && lhs.tip == rhs.tip && lhs.text == rhs.text
            && lhs.exEnterImage == rhs.exEnterImage && lhs.names == rhs.names && lhs.fix == rhs.fix
    }
}

public struct ClickableState: Codable, Equatable {
    public var id: String
    public var rect: KAGRect
    public var color: KAGColor?
    public var opacity: Double
    public var mouseOpacity: Double
    public var storage: String?
    public var target: String?
    public var exp: String
    public var clickse: String
}

public struct EditState: Codable, Equatable {
    public var id: String
    public var name: String
    public var rect: KAGRect
    public var value: String
    public var placeholder: String
    public var maxChars: Int
    public var fontSize: Double
    public var color: KAGColor
    public var face: String
}

public struct LayerModeState: Codable, Equatable {
    public var id: String
    public var name: String
    public var image: ImageRef?
    public var color: KAGColor?
    public var mode: String
    public var opacity: Double
}

public struct FixLayerState: Codable, Equatable {
    public var buttons: [ButtonState] = []
    public var ptexts: [PTextState] = []
    public var images: [LayerImageState] = []
}

/// Inline `[link]` target inside a message layer.
public struct TextLinkState: Codable, Equatable {
    public var id: String
    public var messageIndex: Int
    public var storage: String?
    public var target: String?
    public var exp: String
    public var clickse: String
    public var color: KAGColor?
}

public struct FreeLayerState: Codable, Equatable {
    public var links: [TextLinkState] = []
    public var buttons: [ButtonState] = []
    public var clickables: [ClickableState] = []
    public var edits: [EditState] = []
    public var visible: Bool = false
}

/// Complete render model of the stage. The renderer is a pure view of this value.
public struct StageState: Codable, Equatable {
    public var width: Double
    public var height: Double
    public var fore: LayerPage
    public var back: LayerPage
    public var fix: FixLayerState
    public var free: FreeLayerState
    public var layerModes: [LayerModeState]
    public var currentMessage: Int
    public var currentPage: String
    public var messagesHidden: Bool
    public var menuButtonVisible: Bool
    public var activeTipButton: String?
    public var orderCounter: Int

    public init(config: TJSConfig) {
        width = Double(config.scWidth)
        height = Double(config.scHeight)
        var layers: [ForegroundLayerState] = []
        for i in 0..<max(1, config.numCharacterLayers) {
            layers.append(ForegroundLayerState(name: String(i), visible: false))
        }
        var messages: [MessageLayerState] = []
        let frameColor = KAGColor.parse(config.frameColor) ?? .black
        for i in 0..<max(1, config.numMessageLayers) {
            messages.append(MessageLayerState(
                index: i,
                visible: i == 0 && config.initialMessageLayerVisible,
                rect: KAGRect(x: config.messageLeft, y: config.messageTop, width: config.messageWidth, height: config.messageHeight),
                frame: nil,
                color: frameColor,
                opacity: Double(config.frameOpacity) / 255,
                marginLeft: Double(config.marginL),
                marginTop: Double(config.marginT),
                marginRight: Double(config.marginR),
                marginBottom: Double(config.marginB),
                lineSpacing: Double(config.defaultLineSpacing),
                pitch: Double(config.defaultPitch),
                vertical: config.vertical,
                runs: [],
                revealed: 0,
                ptexts: [],
                showGlyph: false))
        }
        let page = LayerPage(background: BackgroundState(color: .black), layers: layers, messages: messages)
        fore = page
        back = page
        fix = FixLayerState()
        free = FreeLayerState()
        layerModes = []
        currentMessage = 0
        currentPage = "fore"
        messagesHidden = false
        menuButtonVisible = false
        activeTipButton = nil
        orderCounter = 0
    }

    public mutating func nextOrder() -> Int {
        orderCounter += 1
        return orderCounter
    }

    public func page(_ name: String) -> LayerPage {
        name == "back" ? back : fore
    }

    public mutating func withPage<T>(_ name: String, _ body: (inout LayerPage) -> T) -> T {
        if name == "back" {
            return body(&back)
        }
        return body(&fore)
    }

    /// All buttons that currently accept touches (free layer first, then fix layer).
    public var interactiveButtons: [ButtonState] {
        (free.visible ? free.buttons : []) + fix.buttons
    }

    public func button(id: String) -> ButtonState? {
        free.buttons.first { $0.id == id } ?? fix.buttons.first { $0.id == id }
    }
}
