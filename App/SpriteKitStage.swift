import AVFoundation
import CoreImage
import KAGCore
import SpriteKit
import UIKit

/// What a touch at a KAG coordinate hits.
enum StageHitTarget: Equatable {
    case button(String)
    case clickable(String)
    case link(String)
    case edit(String)
    case menuButton
}

/// Core Image compositor applying `[layermode]` CSS mix-blend modes over the world image
/// (runs on the Metal-backed SpriteKit renderer through `SKEffectNode`).
final class BlendCompositeFilter: CIFilter {
    struct Layer {
        var image: CIImage
        var filterName: String?
        var opacity: CGFloat
    }

    @objc dynamic var inputImage: CIImage?
    var layers: [Layer] = []

    static func filterName(forCSSMode mode: String) -> String? {
        switch mode.lowercased() {
        case "multiply": return "CIMultiplyBlendMode"
        case "screen": return "CIScreenBlendMode"
        case "overlay": return "CIOverlayBlendMode"
        case "darken": return "CIDarkenBlendMode"
        case "lighten": return "CILightenBlendMode"
        case "color-dodge": return "CIColorDodgeBlendMode"
        case "color-burn": return "CIColorBurnBlendMode"
        case "hard-light": return "CIHardLightBlendMode"
        case "soft-light": return "CISoftLightBlendMode"
        case "difference": return "CIDifferenceBlendMode"
        case "exclusion": return "CIExclusionBlendMode"
        case "hue": return "CIHueBlendMode"
        case "saturation": return "CISaturationBlendMode"
        case "color": return "CIColorBlendMode"
        case "luminosity": return "CILuminosityBlendMode"
        case "plus-lighter", "lighter", "add": return "CIAdditionCompositing"
        default: return nil
        }
    }

    override var outputImage: CIImage? {
        guard let input = inputImage else { return nil }
        let extent = input.extent
        guard !extent.isInfinite, extent.width > 0, extent.height > 0 else { return input }
        var result = input
        for layer in layers where layer.opacity > 0.001 {
            let source = layer.image.extent
            let sx = extent.width / max(1, source.width)
            let sy = extent.height / max(1, source.height)
            let overlay = layer.image
                .transformed(by: CGAffineTransform(translationX: -source.minX, y: -source.minY))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            var blended: CIImage
            if let name = layer.filterName, let filter = CIFilter(name: name) {
                filter.setValue(overlay, forKey: kCIInputImageKey)
                filter.setValue(result, forKey: kCIInputBackgroundImageKey)
                blended = filter.outputImage ?? result
            } else {
                blended = overlay.composited(over: result)
            }
            if layer.opacity < 0.999, let dissolve = CIFilter(name: "CIDissolveTransition") {
                dissolve.setValue(result, forKey: kCIInputImageKey)
                dissolve.setValue(blended, forKey: kCIInputTargetImageKey)
                dissolve.setValue(NSNumber(value: Double(layer.opacity)), forKey: kCIInputTimeKey)
                blended = dissolve.outputImage ?? blended
            }
            result = blended.cropped(to: extent)
        }
        return result
    }
}

/// One message window (`message0...`): frame / colour background, text bitmap, glyph.
final class MessageLayerNode: SKNode {
    let background = SKSpriteNode(color: .black, size: CGSize(width: 1, height: 1))
    /// Hosts the text bitmap; while typing its mask reveals the characters shown so far.
    let textCrop = SKCropNode()
    let textSprite = SKSpriteNode(color: .clear, size: CGSize(width: 1, height: 1))
    let glyph: SKShapeNode
    let ptextRoot = SKNode()
    var backgroundSignature = ""
    var textSignature = ""
    var caret = CGPoint.zero
    var linkRects: [String: [CGRect]] = [:]
    var fontSize: CGFloat = 27
    /// Character geometry of the current bitmap (`nil` for vertical text).
    var reveal: TextRevealMap?
    private let revealMask = SKNode()
    private var revealSprites: [SKSpriteNode] = []

    override init() {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 18, y: 0))
        path.addLine(to: CGPoint(x: 9, y: -14))
        path.closeSubpath()
        glyph = SKShapeNode(path: path)
        super.init()
        background.anchorPoint = CGPoint(x: 0, y: 1)
        textSprite.anchorPoint = CGPoint(x: 0, y: 1)
        glyph.fillColor = .white
        glyph.strokeColor = UIColor(white: 0, alpha: 0.5)
        glyph.lineWidth = 1
        glyph.isHidden = true
        glyph.run(.repeatForever(.sequence([.fadeAlpha(to: 0.25, duration: 0.5), .fadeAlpha(to: 1, duration: 0.5)])))
        addChild(background)
        textCrop.addChild(textSprite)
        addChild(textCrop)
        addChild(glyph)
        addChild(ptextRoot)
    }

    required init?(coder aDecoder: NSCoder) {
        return nil
    }

    /// Shows only `rects` of the text bitmap (text-box coordinates, top-left origin);
    /// `nil` removes the mask and shows the whole bitmap.
    func setReveal(_ rects: [CGRect]?) {
        guard let rects = rects else {
            if textCrop.maskNode != nil {
                textCrop.maskNode = nil
            }
            return
        }
        while revealSprites.count < rects.count {
            let sprite = SKSpriteNode(color: .white, size: CGSize(width: 1, height: 1))
            sprite.anchorPoint = CGPoint(x: 0, y: 1)
            revealMask.addChild(sprite)
            revealSprites.append(sprite)
        }
        let origin = textSprite.position
        for (i, sprite) in revealSprites.enumerated() {
            guard i < rects.count, rects[i].width > 0, rects[i].height > 0 else {
                sprite.isHidden = true
                sprite.alpha = 0
                continue
            }
            let rect = rects[i]
            sprite.isHidden = false
            sprite.alpha = 1
            sprite.position = CGPoint(x: origin.x + rect.minX, y: origin.y - rect.minY)
            sprite.size = CGSize(width: rect.width, height: rect.height)
        }
        if textCrop.maskNode !== revealMask {
            textCrop.maskNode = revealMask
        }
    }
}

/// SpriteKit renderer of `KAGRuntimeVM.stage` on a 1600x900 logical canvas (`aspectFit`).
final class KAGStageScene: SKScene {
    private struct TypingState {
        var from: Int
        var to: Int
        var msPerChar: Double
        var start: CFTimeInterval
        var shown: Int
        var completion: () -> Void
    }

    private struct BlendRuntime {
        var state: LayerModeState
        var image: CIImage
        var opacity: CGFloat
        var target: CGFloat
        var rate: CGFloat
    }

    let assets: AssetProvider
    let textures: TextureCache
    var stateProvider: () -> StageState
    var onLog: ((String) -> Void)?
    var renderScale: CGFloat = 2

    private let logical: CGSize
    private let content = SKNode()
    private let world = SKEffectNode()
    private let worldBase: SKSpriteNode
    private let backgroundNode = SKNode()
    private var backgroundSprite: SKNode?
    private var backgroundSignature = ""
    private var layerContainers: [String: SKNode] = [:]
    private var layerItems: [String: [String: SKNode]] = [:]
    private var itemSignatures: [String: String] = [:]
    private let messagesRoot = SKNode()
    private var messageNodes: [Int: MessageLayerNode] = [:]
    private let fixNode = SKNode()
    private let freeNode = SKNode()
    private let tipNode = SKNode()
    private let maskNode: SKSpriteNode
    private let transitionNode = SKNode()
    private var buttonNodes: [String: SKNode] = [:]
    private var buttonSignatures: [String: String] = [:]
    private var highlightedButton: String?
    private var typing: [Int: TypingState] = [:]
    private let blendFilter = BlendCompositeFilter()
    private var blends: [BlendRuntime] = []
    private var lastUpdate: CFTimeInterval = 0
    private var messagesHidden = false
    private var videoNode: SKVideoNode?
    private var videoPlayer: AVPlayer?
    private var videoLoader: PAKResourceLoader?
    private var videoObserver: NSObjectProtocol?
    private(set) var linkHitAreas: [(id: String, rect: KAGRect)] = []
    private var linkColorSignature = ""
    private var built = false

    init(assets: AssetProvider, textures: TextureCache, logicalSize: CGSize, stateProvider: @escaping () -> StageState) {
        self.assets = assets
        self.textures = textures
        self.logical = logicalSize
        self.stateProvider = stateProvider
        self.worldBase = SKSpriteNode(color: .black, size: logicalSize)
        self.maskNode = SKSpriteNode(color: .black, size: logicalSize)
        super.init(size: logicalSize)
        scaleMode = .aspectFit
        anchorPoint = .zero
        backgroundColor = .black
    }

    required init?(coder aDecoder: NSCoder) {
        return nil
    }

    override func didMove(to view: SKView) {
        guard !built else { return }
        built = true
        renderScale = KAGStageScene.textScale(for: view, logical: logical)
        addChild(content)
        content.addChild(world)
        world.zPosition = 0
        world.shouldEnableEffects = false
        world.shouldRasterize = false
        world.filter = blendFilter
        worldBase.anchorPoint = .zero
        worldBase.zPosition = -1
        world.addChild(worldBase)
        backgroundNode.zPosition = 0
        world.addChild(backgroundNode)
        messagesRoot.zPosition = 300
        content.addChild(messagesRoot)
        fixNode.zPosition = 400
        content.addChild(fixNode)
        freeNode.zPosition = 500
        content.addChild(freeNode)
        tipNode.zPosition = 600
        content.addChild(tipNode)
        maskNode.anchorPoint = .zero
        maskNode.zPosition = 800
        maskNode.alpha = 0
        maskNode.isHidden = true
        addChild(maskNode)
        transitionNode.zPosition = 850
        addChild(transitionNode)
        rebuild()
    }

    /// Pixels per logical point once the canvas is aspect-fitted to the screen (text bitmaps
    /// are rendered at this density; a fixed 2x drew ~2.4 times the pixels an iPhone needs).
    static func textScale(for view: SKView, logical: CGSize) -> CGFloat {
        let screen = view.window?.windowScene?.screen ?? UIScreen.main
        let bounds = screen.bounds
        let long = max(bounds.width, bounds.height)
        let short = min(bounds.width, bounds.height)
        let landscape = logical.width >= logical.height
        let fit = min((landscape ? long : short) / max(1, logical.width), (landscape ? short : long) / max(1, logical.height))
        let pixels = screen.scale * fit
        return max(1, ceil(pixels * 4) / 4)
    }

    // MARK: Coordinates

    func skPoint(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: x, y: Double(logical.height) - y)
    }

    func kagPoint(fromScene point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: logical.height - point.y)
    }

    // MARK: Event entry point

    func handle(_ event: StageEvent, completion: @escaping () -> Void) {
        let start = CACurrentMediaTime()
        defer {
            PerformanceMonitor.shared.add("escena:" + KAGStageScene.eventName(event), seconds: CACurrentMediaTime() - start)
        }
        guard built else {
            completion()
            return
        }
        switch event {
        case .rebuild:
            finishAllTyping()
            rebuild()
            completion()
        case .background(let duration, _):
            updateBackground(duration: duration / 1000)
            after(duration / 1000, completion)
        case .layer(let name, let duration):
            reconcileLayer(name, duration: duration / 1000)
            after(duration / 1000, completion)
        case .message(let index):
            updateMessage(index)
            completion()
        case .messageText(let index):
            let state = stateProvider()
            if state.fore.messages.indices.contains(index) {
                renderMessageText(index, revealed: state.fore.messages[index].revealed)
            }
            completion()
        case .typeText(let index, let from, let to, let ms):
            startTyping(index, from: from, to: to, msPerChar: ms, completion: completion)
        case .completeTyping:
            finishAllTyping()
            completion()
        case .glyph(let index, let visible):
            if let node = messageNodes[index] {
                node.glyph.isHidden = !visible
                positionGlyph(node)
            }
            completion()
        case .fixLayer:
            reconcileFix()
            completion()
        case .freeLayer:
            reconcileFree()
            completion()
        case .layerModes(let duration):
            reconcileBlends(duration: duration / 1000)
            after(duration / 1000, completion)
        case .transition(let duration, _):
            transition(duration: duration / 1000)
            after(duration / 1000, completion)
        case .messagesHidden(let hidden):
            setMessagesHidden(hidden)
            completion()
        case .animate(let request):
            animate(request)
            after(request.duration / 1000, completion)
        case .keyframe(let request):
            let total = keyframe(request)
            if request.count == 0 {
                completion()
            } else {
                after(total, completion)
            }
        case .stopAnimations(let nodes):
            stopAnimations(nodes)
            completion()
        case .quake(let duration, let hmax, let vmax, let count):
            quake(duration: duration / 1000, hmax: hmax, vmax: vmax, count: count)
            after(duration / 1000, completion)
        case .tooltip(let buttonID):
            updateTooltip(buttonID)
            completion()
        case .mask(let color, let image, let duration):
            showMask(color: color, image: image, duration: duration / 1000)
            after(duration / 1000, completion)
        case .unmask(let duration):
            hideMask(duration: duration / 1000)
            after(duration / 1000, completion)
        case .backgroundMovie(let key, let loop, let volume):
            setBackgroundMovie(key: key, loop: loop, volume: volume)
            completion()
        case .preload(let keys):
            textures.preload(keys)
            completion()
        }
    }

    /// Completion scheduled on the scene itself so it fires even if animated nodes are removed.
    private func after(_ seconds: Double, _ completion: @escaping () -> Void) {
        if seconds <= 0 {
            completion()
        } else {
            run(.sequence([.wait(forDuration: seconds), .run(completion)]))
        }
    }

    // MARK: Rebuild

    func rebuild() {
        let state = stateProvider()
        backgroundSignature = ""
        updateBackground(duration: 0)
        for (_, node) in layerContainers { node.removeFromParent() }
        layerContainers.removeAll()
        layerItems.removeAll()
        itemSignatures.removeAll()
        for layer in state.fore.layers {
            reconcileLayer(layer.name, duration: 0)
        }
        for node in messageNodes.values { node.removeFromParent() }
        messageNodes.removeAll()
        for index in state.fore.messages.indices {
            updateMessage(index)
            renderMessageText(index, revealed: state.fore.messages[index].revealed)
            messageNodes[index]?.glyph.isHidden = !state.fore.messages[index].showGlyph
        }
        buttonNodes.removeAll()
        buttonSignatures.removeAll()
        fixNode.removeAllChildren()
        freeNode.removeAllChildren()
        reconcileFix()
        reconcileFree()
        reconcileBlends(duration: 0)
        updateTooltip(state.activeTipButton)
        setMessagesHidden(state.messagesHidden)
    }

    // MARK: Node caching helpers

    private func setSignature(_ node: SKNode, _ signature: String) {
        if node.userData == nil {
            node.userData = NSMutableDictionary()
        }
        node.userData?["sig"] = signature
    }

    /// Reuses `existing` when it was built for `signature`, otherwise builds a replacement.
    private func cachedNode(_ existing: SKNode?, signature: String, in parent: SKNode, make: () -> SKNode) -> SKNode {
        if let node = existing, (node.userData?["sig"] as? String) == signature {
            return node
        }
        existing?.removeFromParent()
        let node = make()
        setSignature(node, signature)
        parent.addChild(node)
        return node
    }

    private func ptextSignature(_ p: PTextState) -> String {
        "\(p.text)|\(p.font)|\(p.width ?? -1)|\(p.align)"
    }

    /// Texture keys worth decoding ahead of building nodes (fully transparent crops have none).
    private func appendTextureKey(_ ref: ImageRef?, to keys: inout [String]) {
        guard let ref = ref else { return }
        if let g = ref.geometry, g.isFullyTransparent { return }
        keys.append(ref.key)
    }

    static func linkSignature(_ links: [TextLinkState]) -> String {
        links.compactMap { link in link.color.map { link.id + "=" + $0.hexString } }.joined(separator: ",")
    }

    // MARK: Image nodes

    /// Builds an image container positioned at its top-left; trimmed textures are placed at
    /// `(cropX, cropY)` scaled to the display size so they align with the full canvas.
    func makeImageNode(_ ref: ImageRef?, width: Double?, height: Double?) -> SKNode {
        let container = SKNode()
        guard let ref = ref else { return container }
        if let g = ref.geometry, g.isFullyTransparent {
            container.userData = NSMutableDictionary(dictionary: ["w": width ?? Double(g.origW), "h": height ?? Double(g.origH)])
            return container
        }
        guard let texture = textures.texture(for: ref) else {
            onLog?("texture missing: \(ref.key)")
            return container
        }
        let naturalW = ref.naturalWidth ?? Double(texture.size().width)
        let naturalH = ref.naturalHeight ?? Double(texture.size().height)
        let displayW = width ?? (height.map { naturalH > 0 ? naturalW * $0 / naturalH : naturalW } ?? naturalW)
        let displayH = height ?? (width.map { naturalW > 0 ? naturalH * $0 / naturalW : naturalH } ?? naturalH)
        let frame = ref.geometry?.cropFrame(displayWidth: displayW, displayHeight: displayH)
            ?? KAGRect(x: 0, y: 0, width: displayW, height: displayH)
        let sprite = SKSpriteNode(texture: texture, size: CGSize(width: frame.width, height: frame.height))
        sprite.anchorPoint = CGPoint(x: 0, y: 1)
        sprite.position = CGPoint(x: frame.x, y: -frame.y)
        container.addChild(sprite)
        container.userData = NSMutableDictionary(dictionary: ["w": displayW, "h": displayH])
        return container
    }

    /// Builds a character (base + parts in z order). With `existing`, unchanged layers keep
    /// their sprites, so `[chara_part]` swaps only the parts that changed.
    private func makeCharaNode(_ chara: CharaState, reusing existing: SKNode? = nil) -> SKNode {
        let container = existing ?? SKNode()
        var reusable: [String: [SKNode]] = [:]
        for child in container.children {
            if let signature = child.userData?["sig"] as? String {
                reusable[signature, default: []].append(child)
            }
        }
        let size = "|\(chara.width)|\(chara.height)"
        func layerNode(_ ref: ImageRef?, _ signature: String) -> SKNode {
            if var candidates = reusable[signature], let node = candidates.popLast() {
                reusable[signature] = candidates
                return node
            }
            let node = makeImageNode(ref, width: chara.width, height: chara.height)
            setSignature(node, signature)
            return node
        }
        var layers: [SKNode] = [layerNode(chara.base, "base|" + chara.base.key + size)]
        for part in chara.sortedParts {
            guard let image = part.image else { continue }
            layers.append(layerNode(image, "part|" + image.key + size))
        }
        if !container.children.elementsEqual(layers, by: ===) {
            container.removeAllChildren()
            for node in layers {
                container.addChild(node)
            }
        }
        if container.userData == nil {
            container.userData = NSMutableDictionary()
        }
        container.userData?["w"] = chara.width
        container.userData?["h"] = chara.height
        return container
    }

    private func makePTextNode(_ ptext: PTextState) -> SKNode {
        let container = SKNode()
        let alignment: NSTextAlignment = ptext.align == "center" ? .center : (ptext.align == "right" ? .right : .left)
        if let image = MessageTextRenderer.renderLabel(ptext.text, style: ptext.font, width: ptext.width.map { CGFloat($0) },
                                                       alignment: alignment, scale: renderScale) {
            let sprite = SKSpriteNode(texture: SKTexture(image: image), size: image.size)
            sprite.anchorPoint = CGPoint(x: 0, y: 1)
            container.addChild(sprite)
        }
        return container
    }

    private func place(_ node: SKNode, x: Double, y: Double, width: Double, reflect: Bool, opacity: Double, visible: Bool) {
        if node.action(forKey: "anim") == nil && node.action(forKey: "kanim") == nil {
            var p = skPoint(x, y)
            if reflect { p.x += CGFloat(width) }
            node.position = p
            node.xScale = reflect ? -1 : 1
            node.alpha = CGFloat(opacity)
        }
        node.isHidden = !visible
    }

    // MARK: Background

    private func updateBackground(duration: Double) {
        let state = stateProvider().fore.background
        let signature = state.image?.key ?? "color:" + (state.color?.hexString ?? "none")
        guard signature != backgroundSignature else { return }
        backgroundSignature = signature
        let node: SKNode
        if let image = state.image {
            node = makeImageNode(image, width: Double(logical.width), height: Double(logical.height))
            node.position = skPoint(0, 0)
        } else {
            let sprite = SKSpriteNode(color: state.color?.uiColor ?? .black, size: logical)
            sprite.anchorPoint = .zero
            node = sprite
        }
        let old = backgroundSprite
        backgroundSprite = node
        backgroundNode.addChild(node)
        if duration > 0 {
            node.alpha = 0
            node.run(.fadeIn(withDuration: duration))
            old?.run(.sequence([.wait(forDuration: duration), .removeFromParent()]))
        } else {
            old?.removeFromParent()
        }
    }

    // MARK: Foreground layers

    private func layerZ(_ name: String) -> CGFloat {
        if let n = Int(name) { return CGFloat(100 + n) }
        return 100
    }

    private func reconcileLayer(_ name: String, duration: Double) {
        let state = stateProvider()
        if name == "base" {
            updateBackground(duration: duration)
            return
        }
        guard let layer = state.fore.layers.first(where: { $0.name == name }) else { return }
        let container: SKNode
        if let existing = layerContainers[name] {
            container = existing
        } else {
            container = SKNode()
            container.zPosition = layerZ(name)
            world.addChild(container)
            layerContainers[name] = container
        }
        if container.action(forKey: "anim") == nil {
            container.position = CGPoint(x: layer.offsetX, y: -layer.offsetY)
            container.alpha = CGFloat(layer.opacity)
        }
        container.isHidden = !layer.visible

        enum Item {
            case image(LayerImageState)
            case chara(CharaState)
            case ptext(PTextState)
        }
        struct Entry {
            let key: String
            let z: Int
            let order: Int
            let item: Item
        }
        var items: [Entry] = []
        for img in layer.images {
            items.append(Entry(key: "image:" + img.id, z: img.zIndex, order: img.order, item: .image(img)))
        }
        for chara in layer.charas {
            items.append(Entry(key: "chara:" + chara.name, z: chara.zIndex, order: chara.order, item: .chara(chara)))
        }
        for ptext in layer.ptexts {
            items.append(Entry(key: "ptext:" + ptext.id, z: ptext.zIndex, order: ptext.order, item: .ptext(ptext)))
        }
        items.sort { $0.z != $1.z ? $0.z < $1.z : $0.order < $1.order }

        var current = layerItems[name] ?? [:]
        let signatures = items.map { entry -> String in
            switch entry.item {
            case .image(let img):
                return "\(img.image.key)|\(img.width ?? -1)|\(img.height ?? -1)"
            case .chara(let c):
                return "\(c.base.key)|\(c.width)|\(c.height)|" + c.sortedParts.map { "\($0.part):\($0.image?.key ?? "none"):\($0.zIndex)" }.joined(separator: ",")
            case .ptext(let p):
                return ptextSignature(p)
            }
        }
        // Every image this layer needs but has not decoded yet, decoded in one parallel batch.
        var pendingTextures: [String] = []
        for (i, entry) in items.enumerated() where current[entry.key] == nil || itemSignatures[entry.key] != signatures[i] {
            switch entry.item {
            case .image(let img):
                appendTextureKey(img.image, to: &pendingTextures)
            case .chara(let c):
                appendTextureKey(c.base, to: &pendingTextures)
                for part in c.sortedParts {
                    appendTextureKey(part.image, to: &pendingTextures)
                }
            case .ptext:
                break
            }
        }
        textures.prefetch(pendingTextures)
        var keep = Set<String>()
        var ordered: [SKNode] = []
        for (i, entry) in items.enumerated() {
            keep.insert(entry.key)
            let signature = signatures[i]
            var node = current[entry.key]
            if let existing = node, itemSignatures[entry.key] != signature, duration <= 0, case .chara(let c) = entry.item {
                // Instant part changes ([chara_part] without time) update the character in place.
                _ = makeCharaNode(c, reusing: existing)
                itemSignatures[entry.key] = signature
            } else if node == nil || itemSignatures[entry.key] != signature {
                let fresh: SKNode
                switch entry.item {
                case .image(let img): fresh = makeImageNode(img.image, width: img.width, height: img.height)
                case .chara(let c): fresh = makeCharaNode(c)
                case .ptext(let p): fresh = makePTextNode(p)
                }
                fresh.name = entry.key
                if let old = node {
                    fresh.position = old.position
                    fresh.xScale = old.xScale
                    if duration > 0 {
                        old.name = nil
                        old.run(.sequence([.fadeOut(withDuration: duration), .removeFromParent()]))
                    } else {
                        old.removeFromParent()
                    }
                }
                if duration > 0 {
                    fresh.alpha = 0
                }
                node = fresh
                current[entry.key] = fresh
                itemSignatures[entry.key] = signature
                if duration > 0 {
                    let targetAlpha: CGFloat
                    switch entry.item {
                    case .image(let img): targetAlpha = CGFloat(img.opacity)
                    case .chara(let c): targetAlpha = CGFloat(c.opacity)
                    case .ptext(let p): targetAlpha = CGFloat(p.opacity)
                    }
                    fresh.run(.fadeAlpha(to: targetAlpha, duration: duration), withKey: "fade")
                }
            }
            guard let resolved = node else { continue }
            let fading = resolved.action(forKey: "fade") != nil
            switch entry.item {
            case .image(let img):
                place(resolved, x: img.x, y: img.y, width: img.width ?? img.image.naturalWidth ?? 0, reflect: img.reflect,
                      opacity: fading ? Double(resolved.alpha) : img.opacity, visible: img.visible)
            case .chara(let c):
                place(resolved, x: c.x, y: c.y, width: c.width, reflect: c.reflect,
                      opacity: fading ? Double(resolved.alpha) : c.opacity, visible: c.visible)
            case .ptext(let p):
                place(resolved, x: p.x, y: p.y, width: p.width ?? 0, reflect: false,
                      opacity: fading ? Double(resolved.alpha) : p.opacity, visible: p.visible)
            }
            ordered.append(resolved)
        }
        for (key, node) in current where !keep.contains(key) {
            current[key] = nil
            itemSignatures[key] = nil
            if duration > 0 {
                node.run(.sequence([.fadeOut(withDuration: duration), .removeFromParent()]))
            } else {
                node.removeFromParent()
            }
        }
        // Painter's order (SKView.ignoresSiblingOrder == false); an unchanged order is left alone.
        if !container.children.elementsEqual(ordered, by: ===) {
            for node in ordered {
                node.removeFromParent()
                container.addChild(node)
            }
        }
        layerItems[name] = current
    }

    private func stageNode(for id: StageNodeID) -> SKNode? {
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "image", "chara", "ptext":
            for (_, items) in layerItems {
                if let node = items[id] { return node }
            }
            if parts[0] == "ptext" {
                for message in messageNodes.values {
                    if let node = message.ptextRoot.childNode(withName: id) { return node }
                }
                return fixNode.childNode(withName: id)
            }
            if parts[0] == "image" {
                return fixNode.childNode(withName: id)
            }
            return nil
        case "button":
            return buttonNodes[parts[1]]
        case "layer":
            return layerContainers[parts[1]]
        case "message":
            return Int(parts[1]).flatMap { messageNodes[$0] }
        default:
            return nil
        }
    }

    // MARK: Messages

    private func messageNode(_ index: Int) -> MessageLayerNode {
        if let node = messageNodes[index] { return node }
        let node = MessageLayerNode()
        node.zPosition = CGFloat(index)
        messagesRoot.addChild(node)
        messageNodes[index] = node
        return node
    }

    private func updateMessage(_ index: Int) {
        let state = stateProvider()
        guard state.fore.messages.indices.contains(index) else { return }
        let m = state.fore.messages[index]
        let node = messageNode(index)
        node.isHidden = !m.visible
        let signature = "\(m.rect)|\(m.frame?.key ?? "")|\(m.color)|\(m.opacity)"
        if signature != node.backgroundSignature {
            node.backgroundSignature = signature
            node.background.position = skPoint(m.rect.x, m.rect.y)
            node.background.size = CGSize(width: m.rect.width, height: m.rect.height)
            if let frame = m.frame, let texture = textures.texture(for: frame) {
                node.background.texture = texture
                node.background.color = .white
                node.background.colorBlendFactor = 0
                node.background.alpha = 1
            } else {
                node.background.texture = nil
                node.background.color = m.color.uiColor.withAlphaComponent(1)
                node.background.colorBlendFactor = 1
                node.background.alpha = CGFloat(m.opacity)
            }
            node.textSignature = ""
            renderMessageText(index, revealed: m.revealed)
        }
        reconcilePTexts(m.ptexts, in: node.ptextRoot)
        node.alpha = 1
    }

    /// Message-layer `[ptext]`s: a label is rasterised again only when its text or style changes.
    private func reconcilePTexts(_ ptexts: [PTextState], in root: SKNode) {
        var existing: [String: SKNode] = [:]
        for child in root.children {
            if let name = child.name {
                existing[name] = child
            }
        }
        var ordered: [SKNode] = []
        for p in ptexts.sorted(by: { $0.zIndex != $1.zIndex ? $0.zIndex < $1.zIndex : $0.order < $1.order }) {
            let key = "ptext:" + p.id
            let node = cachedNode(existing[key], signature: ptextSignature(p), in: root) {
                makePTextNode(p)
            }
            existing[key] = nil
            node.name = key
            if node.action(forKey: "anim") == nil && node.action(forKey: "kanim") == nil {
                node.position = skPoint(p.x, p.y)
                node.alpha = CGFloat(p.opacity)
            }
            node.isHidden = !p.visible
            ordered.append(node)
        }
        for (_, stale) in existing {
            stale.removeFromParent()
        }
        if !root.children.elementsEqual(ordered, by: ===) {
            for node in ordered {
                node.removeFromParent()
                root.addChild(node)
            }
        }
    }

    private func renderMessageText(_ index: Int, revealed requested: Int) {
        let state = stateProvider()
        guard state.fore.messages.indices.contains(index) else { return }
        let m = state.fore.messages[index]
        let node = messageNode(index)
        let typingState = typing[index]
        // While a segment is being typed the bitmap already holds all of it and the crop mask
        // reveals one character after another (vertical text still redraws per character).
        let drawCount: Int
        if let typingState = typingState {
            drawCount = m.vertical ? typingState.shown : typingState.to
        } else {
            drawCount = requested
        }
        let signature = "\(m.runs.count)|\(m.characterCount)|\(drawCount)|\(m.rect)|\(m.vertical)|"
            + KAGStageScene.linkSignature(state.free.links)
        if signature != node.textSignature {
            node.textSignature = signature
            let size = CGSize(width: max(1, m.rect.width - m.marginLeft - m.marginRight), height: max(1, m.rect.height - m.marginTop - m.marginBottom))
            let linkColors = Dictionary(state.free.links.compactMap { link in link.color.map { (link.id, $0) } }, uniquingKeysWith: { _, last in last })
            let rendered = MessageTextRenderer.render(runs: m.runs, revealed: drawCount, size: size, lineSpacing: CGFloat(m.lineSpacing),
                                                      pitch: CGFloat(m.pitch), vertical: m.vertical, scale: renderScale, linkColors: linkColors)
            if let image = rendered.image {
                node.textSprite.texture = SKTexture(image: image)
                node.textSprite.size = image.size
                node.textSprite.isHidden = false
            } else {
                node.textSprite.texture = nil
                node.textSprite.isHidden = true
            }
            node.textSprite.position = skPoint(m.rect.x + m.marginLeft, m.rect.y + m.marginTop)
            node.reveal = rendered.image == nil ? nil : rendered.reveal
            node.caret = rendered.caret
            node.linkRects = rendered.linkRects
            node.fontSize = CGFloat(m.runs.last?.font.size ?? 27)
            positionGlyph(node, message: m)
            rebuildLinkHitAreas()
        }
        updateReveal(node, shown: typingState?.shown)
    }

    /// Typewriter mask: only the first `shown` characters of the bitmap are visible.
    private func updateReveal(_ node: MessageLayerNode, shown: Int?) {
        if let shown = shown, let reveal = node.reveal, shown < reveal.characterCount {
            node.setReveal(reveal.rects(revealing: shown))
        } else {
            node.setReveal(nil)
        }
    }

    private func positionGlyph(_ node: MessageLayerNode, message: MessageLayerState? = nil) {
        let state = stateProvider()
        guard let m = message ?? state.fore.messages.first(where: { messageNodes[$0.index] === node }) else { return }
        let x = m.rect.x + m.marginLeft + Double(node.caret.x) + 4
        let y = m.rect.y + m.marginTop + Double(node.caret.y) + Double(node.fontSize) * 0.25
        node.glyph.position = skPoint(x, y)
    }

    private func rebuildLinkHitAreas() {
        let state = stateProvider()
        var areas: [(id: String, rect: KAGRect)] = []
        for (index, node) in messageNodes {
            guard state.fore.messages.indices.contains(index) else { continue }
            let m = state.fore.messages[index]
            for (id, rects) in node.linkRects {
                for r in rects {
                    areas.append((id, KAGRect(x: m.rect.x + m.marginLeft + Double(r.minX), y: m.rect.y + m.marginTop + Double(r.minY),
                                              width: Double(r.width), height: Double(r.height))))
                }
            }
        }
        linkHitAreas = areas
    }

    // MARK: Typewriter

    private func startTyping(_ index: Int, from: Int, to: Int, msPerChar: Double, completion: @escaping () -> Void) {
        if let previous = typing[index] {
            typing[index] = nil
            previous.completion()
        }
        typing[index] = TypingState(from: from, to: to, msPerChar: max(1, msPerChar), start: CACurrentMediaTime(), shown: from, completion: completion)
        updateMessage(index)
        renderMessageText(index, revealed: from)
    }

    private func finishTyping(_ index: Int) {
        guard let state = typing[index] else { return }
        typing[index] = nil
        renderMessageText(index, revealed: state.to)
        state.completion()
    }

    func finishAllTyping() {
        for index in Array(typing.keys) {
            finishTyping(index)
        }
    }

    var isTyping: Bool { !typing.isEmpty }

    /// Case name of a stage event for the diagnostics overlay.
    static func eventName(_ event: StageEvent) -> String {
        if let label = Mirror(reflecting: event).children.first?.label {
            return label
        }
        return String(describing: event)
    }

    override func update(_ currentTime: TimeInterval) {
        let now = CACurrentMediaTime()
        PerformanceMonitor.shared.frame(at: now)
        for index in Array(typing.keys) {
            guard var state = typing[index] else { continue }
            let elapsed = (now - state.start) * 1000
            let count = min(state.to, state.from + Int(elapsed / state.msPerChar))
            if count != state.shown {
                state.shown = count
                typing[index] = state
                if let node = messageNodes[index], node.reveal != nil {
                    updateReveal(node, shown: count)
                } else {
                    renderMessageText(index, revealed: count)
                }
            }
            if count >= state.to {
                finishTyping(index)
            }
        }
        let dt = lastUpdate > 0 ? CGFloat(now - lastUpdate) : 0
        lastUpdate = now
        if !blends.isEmpty {
            var changed = false
            for i in blends.indices where blends[i].opacity != blends[i].target {
                changed = true
                let step = blends[i].rate * dt
                if blends[i].opacity < blends[i].target {
                    blends[i].opacity = min(blends[i].target, blends[i].opacity + step)
                } else {
                    blends[i].opacity = max(blends[i].target, blends[i].opacity - step)
                }
            }
            blends.removeAll { $0.target == 0 && $0.opacity <= 0.001 }
            if changed {
                applyBlendFilter()
            }
        }
    }

    // MARK: Blend layers ([layermode])

    /// Canvas-sized blend source: `background-color` under a `background-image` repeated from
    /// the top-left (CSS defaults). `nil` when the layer cannot change any pixel, e.g. the blank
    /// 1x1 `00.png` games pass to switch an effect off, so no Core Image pass runs at all.
    /// Tiling is a lazy Core Image filter: drawing a 1x1 tile 1,440,000 times on the CPU used to
    /// block the main thread for about six seconds per `[layermode]`.
    private func blendImage(for state: LayerModeState) -> CIImage? {
        let canvas = CGRect(origin: .zero, size: logical)
        var result: CIImage?
        if let color = state.color {
            result = CIImage(color: CIColor(color: color.uiColor)).cropped(to: canvas)
        }
        if let ref = state.image, let tile = blendTile(for: ref) {
            result = result.map { tile.composited(over: $0) } ?? tile
        }
        return result?.cropped(to: canvas)
    }

    private func blendTile(for ref: ImageRef) -> CIImage? {
        if let g = ref.geometry, g.isFullyTransparent {
            return nil
        }
        guard let cg = textures.fullCanvasImage(for: ref)?.cgImage, cg.width > 0, cg.height > 0 else { return nil }
        if KAGStageScene.isFullyTransparent(cg) {
            return nil
        }
        let canvas = CGRect(origin: .zero, size: logical)
        // Core Image's origin is bottom-left: anchor the first tile at the canvas' top-left.
        let anchored = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: 0, y: logical.height - CGFloat(cg.height)))
        if CGFloat(cg.width) >= logical.width && CGFloat(cg.height) >= logical.height {
            return anchored.cropped(to: canvas)
        }
        let tiled = anchored.applyingFilter("CIAffineTile", parameters: [kCIInputTransformKey: NSValue(cgAffineTransform: .identity)])
        return tiled.cropped(to: canvas)
    }

    /// `true` for small images whose pixels are all fully transparent (blank placeholders).
    static func isFullyTransparent(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width * height <= 4096 else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        var index = 3
        while index < pixels.count {
            if pixels[index] != 0 {
                return false
            }
            index += 4
        }
        return true
    }

    private func reconcileBlends(duration: Double) {
        let states = stateProvider().layerModes
        let ids = Set(states.map { $0.id })
        for i in blends.indices where !ids.contains(blends[i].state.id) {
            blends[i].target = 0
            blends[i].rate = duration > 0 ? max(0.001, blends[i].opacity) / CGFloat(duration) : 1000
            if duration <= 0 { blends[i].opacity = 0 }
        }
        for state in states where !blends.contains(where: { $0.state.id == state.id }) {
            guard let image = blendImage(for: state) else { continue }
            let target = CGFloat(state.opacity)
            blends.append(BlendRuntime(state: state, image: image, opacity: duration > 0 ? 0 : target, target: target,
                                       rate: duration > 0 ? target / CGFloat(duration) : 1000))
        }
        blends.removeAll { $0.target == 0 && $0.opacity <= 0.001 }
        applyBlendFilter()
    }

    private func applyBlendFilter() {
        blendFilter.layers = blends.map {
            BlendCompositeFilter.Layer(image: $0.image, filterName: BlendCompositeFilter.filterName(forCSSMode: $0.state.mode), opacity: $0.opacity)
        }
        world.shouldEnableEffects = !blends.isEmpty
        world.filter = blendFilter
    }

    // MARK: Fix / free layers & buttons

    private func buttonSignature(_ b: ButtonState) -> String {
        "\(b.graphic?.key ?? "")|\(b.text ?? "")|\(b.width ?? -1)|\(b.height ?? -1)|\(b.enterImage?.key ?? "")|\(b.exEnterImage?.key ?? "")"
    }

    private func makeButtonNode(_ b: ButtonState) -> SKNode {
        let container = SKNode()
        let size = b.size
        let normal: SKNode
        if let text = b.text {
            let shape = SKShapeNode(rect: CGRect(x: 0, y: -size.height, width: size.width, height: size.height), cornerRadius: 8)
            shape.fillColor = (b.backgroundColor ?? KAGColor(rgb: 0x333333)).uiColor.withAlphaComponent(0.9)
            shape.strokeColor = UIColor(white: 1, alpha: 0.6)
            shape.lineWidth = 2
            let holder = SKNode()
            if b.graphic != nil {
                holder.addChild(makeImageNode(b.graphic, width: size.width, height: size.height))
            } else {
                holder.addChild(shape)
            }
            if let font = b.font, let image = MessageTextRenderer.renderLabel(text, style: font, width: CGFloat(size.width), alignment: .center, scale: renderScale) {
                let label = SKSpriteNode(texture: SKTexture(image: image), size: image.size)
                label.anchorPoint = CGPoint(x: 0, y: 1)
                label.position = CGPoint(x: 0, y: -(CGFloat(size.height) - image.size.height) / 2)
                holder.addChild(label)
            }
            normal = holder
        } else {
            normal = makeImageNode(b.graphic, width: b.width, height: b.height)
        }
        normal.name = "normal"
        container.addChild(normal)
        // The enter image is built on the first press (setHighlight): touch screens have no
        // hover, so decoding it for every button up front was wasted work.
        return container
    }

    private func syncButtons(_ buttons: [ButtonState], into parent: SKNode, keep: inout Set<String>) {
        var pendingTextures: [String] = []
        for b in buttons where buttonNodes[b.id] == nil || buttonSignatures[b.id] != buttonSignature(b) {
            appendTextureKey(b.graphic, to: &pendingTextures)
        }
        textures.prefetch(pendingTextures)
        for b in buttons.sorted(by: { $0.order < $1.order }) {
            keep.insert(b.id)
            let signature = buttonSignature(b)
            var node = buttonNodes[b.id]
            if node == nil || buttonSignatures[b.id] != signature {
                node?.removeFromParent()
                let built = makeButtonNode(b)
                built.name = "button:" + b.id
                buttonNodes[b.id] = built
                buttonSignatures[b.id] = signature
                node = built
            }
            guard let resolved = node else { continue }
            if resolved.parent !== parent {
                resolved.removeFromParent()
                parent.addChild(resolved)
            }
            if resolved.action(forKey: "anim") == nil {
                resolved.position = skPoint(b.x, b.y)
            }
            resolved.isHidden = !b.visible
            setHighlight(resolved, button: b, on: highlightedButton == b.id)
        }
    }

    private func removeStaleButtons(keep: Set<String>) {
        for (id, node) in buttonNodes where !keep.contains(id) {
            node.removeFromParent()
            buttonNodes[id] = nil
            buttonSignatures[id] = nil
        }
    }

    private func reconcileFix() {
        let state = stateProvider()
        var keep = Set<String>()
        syncButtons(state.fix.buttons, into: fixNode, keep: &keep)
        var existing: [String: SKNode] = [:]
        for child in fixNode.children {
            if let name = child.name, name.hasPrefix("ptext:") || name.hasPrefix("image:") {
                existing[name] = child
            }
        }
        // Texts above the fix buttons, images above texts, each in declaration order.
        for (i, p) in state.fix.ptexts.enumerated() {
            let key = "ptext:" + p.id
            let node = cachedNode(existing[key], signature: ptextSignature(p), in: fixNode) {
                makePTextNode(p)
            }
            existing[key] = nil
            node.name = key
            node.zPosition = 1 + CGFloat(i) * 0.0001
            if node.action(forKey: "anim") == nil && node.action(forKey: "kanim") == nil {
                node.position = skPoint(p.x, p.y)
                node.alpha = CGFloat(p.opacity)
            }
            node.isHidden = !p.visible
        }
        var pendingTextures: [String] = []
        for img in state.fix.images {
            appendTextureKey(img.image, to: &pendingTextures)
        }
        textures.prefetch(pendingTextures)
        for (i, img) in state.fix.images.enumerated() {
            let key = "image:" + img.id
            let signature = "\(img.image.key)|\(img.width ?? -1)|\(img.height ?? -1)"
            let node = cachedNode(existing[key], signature: signature, in: fixNode) {
                makeImageNode(img.image, width: img.width, height: img.height)
            }
            existing[key] = nil
            node.name = key
            node.zPosition = 2 + CGFloat(i) * 0.0001
            if node.action(forKey: "anim") == nil && node.action(forKey: "kanim") == nil {
                node.position = skPoint(img.x, img.y)
            }
        }
        for (_, stale) in existing {
            stale.removeFromParent()
        }
        let menu = fixNode.childNode(withName: "menu")
        if state.menuButtonVisible {
            if menu == nil {
                let node = makeMenuButton()
                node.zPosition = 3
                fixNode.addChild(node)
            }
        } else {
            menu?.removeFromParent()
        }
        let freeIDs = Set(state.free.buttons.map { $0.id })
        removeStaleButtons(keep: keep.union(freeIDs))
    }

    private func makeMenuButton() -> SKNode {
        let node = SKNode()
        node.name = "menu"
        let frame = menuButtonFrame
        let bg = SKShapeNode(rect: CGRect(x: 0, y: -frame.height, width: frame.width, height: frame.height), cornerRadius: 12)
        bg.fillColor = UIColor(white: 0, alpha: 0.45)
        bg.strokeColor = UIColor(white: 1, alpha: 0.5)
        node.addChild(bg)
        for i in 0..<3 {
            let bar = SKShapeNode(rect: CGRect(x: 14, y: -18 - CGFloat(i) * 12, width: frame.width - 28, height: 4), cornerRadius: 2)
            bar.fillColor = .white
            bar.strokeColor = .clear
            node.addChild(bar)
        }
        node.position = skPoint(frame.x, frame.y)
        return node
    }

    var menuButtonFrame: KAGRect {
        KAGRect(x: Double(logical.width) - 80, y: Double(logical.height) - 80, width: 64, height: 56)
    }

    private func reconcileFree() {
        let state = stateProvider()
        freeNode.isHidden = !state.free.visible
        var keep = Set<String>()
        syncButtons(state.free.buttons, into: freeNode, keep: &keep)
        var existingEdits: [String: SKNode] = [:]
        for child in freeNode.children {
            guard let name = child.name else { continue }
            if name.hasPrefix("clickable:") {
                child.removeFromParent()
            } else if name.hasPrefix("edit:") {
                existingEdits[name] = child
            }
        }
        // Clickables and edit boxes stay above the free buttons (z 1 / 2).
        for c in state.free.clickables {
            let sprite = SKSpriteNode(color: c.color?.uiColor ?? .clear, size: CGSize(width: c.rect.width, height: c.rect.height))
            sprite.anchorPoint = CGPoint(x: 0, y: 1)
            sprite.alpha = c.color == nil ? 0.001 : CGFloat(c.opacity)
            sprite.position = skPoint(c.rect.x, c.rect.y)
            sprite.name = "clickable:" + c.id
            sprite.zPosition = 1
            freeNode.addChild(sprite)
        }
        for e in state.free.edits {
            let key = "edit:" + e.id
            let signature = "\(e.rect)|\(e.value)|\(e.placeholder)|\(e.fontSize)|\(e.color.hexString)|\(e.face)"
            if let cached = existingEdits[key], (cached.userData?["sig"] as? String) == signature {
                existingEdits[key] = nil
                continue
            }
            existingEdits[key]?.removeFromParent()
            existingEdits[key] = nil
            let node = SKNode()
            node.name = key
            node.zPosition = 2
            setSignature(node, signature)
            let box = SKShapeNode(rect: CGRect(x: 0, y: -e.rect.height, width: e.rect.width, height: e.rect.height), cornerRadius: 6)
            box.fillColor = UIColor(white: 1, alpha: 0.95)
            box.strokeColor = UIColor(white: 0.3, alpha: 1)
            box.lineWidth = 2
            node.addChild(box)
            let showsPlaceholder = e.value.isEmpty
            let text = showsPlaceholder ? e.placeholder : e.value
            let style = FontStyle(size: e.fontSize, color: showsPlaceholder ? KAGColor(rgb: 0x888888) : e.color, face: e.face)
            if let image = MessageTextRenderer.renderLabel(text, style: style, width: nil, alignment: .left, scale: renderScale) {
                let label = SKSpriteNode(texture: SKTexture(image: image), size: image.size)
                label.anchorPoint = CGPoint(x: 0, y: 1)
                label.position = CGPoint(x: 10, y: -(CGFloat(e.rect.height) - image.size.height) / 2)
                node.addChild(label)
            }
            node.position = skPoint(e.rect.x, e.rect.y)
            freeNode.addChild(node)
        }
        for (_, stale) in existingEdits {
            stale.removeFromParent()
        }
        let fixIDs = Set(state.fix.buttons.map { $0.id })
        removeStaleButtons(keep: keep.union(fixIDs))
        // Link colours are part of the message bitmap: redraw it only when they change.
        let links = KAGStageScene.linkSignature(state.free.links)
        if links != linkColorSignature {
            linkColorSignature = links
            for (index, _) in messageNodes where state.fore.messages.indices.contains(index) {
                renderMessageText(index, revealed: typing[index]?.shown ?? state.fore.messages[index].revealed)
            }
        }
    }

    private func setHighlight(_ node: SKNode, button: ButtonState?, on: Bool) {
        if on, node.childNode(withName: "hover") == nil, let b = button, let enter = b.exEnterImage ?? b.enterImage {
            let size = b.size
            let hover = makeImageNode(enter, width: size.width, height: size.height)
            hover.name = "hover"
            hover.isHidden = true
            node.addChild(hover)
        }
        if let hover = node.childNode(withName: "hover") {
            hover.isHidden = !on
            node.childNode(withName: "normal")?.isHidden = on
        } else {
            node.alpha = on ? 0.8 : 1
        }
    }

    /// Long-press / touch-down feedback (enter image).
    func setButtonHighlighted(_ id: String?) {
        if let previous = highlightedButton, let node = buttonNodes[previous] {
            setHighlight(node, button: nil, on: false)
        }
        highlightedButton = id
        if let id = id, let node = buttonNodes[id] {
            setHighlight(node, button: stateProvider().button(id: id), on: true)
        }
    }

    func setButtonClickImage(_ id: String) {
        let state = stateProvider()
        guard let button = state.button(id: id), let click = button.exClickImage ?? button.clickImage, let node = buttonNodes[id] else { return }
        let size = button.size
        let image = makeImageNode(click, width: size.width, height: size.height)
        image.name = "hover"
        node.childNode(withName: "hover")?.removeFromParent()
        node.addChild(image)
        setHighlight(node, button: nil, on: true)
    }

    // MARK: Tooltip (button_ex tip)

    private func updateTooltip(_ buttonID: String?) {
        tipNode.removeAllChildren()
        let state = stateProvider()
        guard let id = buttonID, let button = state.button(id: id), let tip = button.tip else { return }
        let tipImage = makeImageNode(tip.image, width: nil, height: nil)
        let tw = (tipImage.userData?["w"] as? Double) ?? tip.image.naturalWidth ?? 0
        let th = (tipImage.userData?["h"] as? Double) ?? tip.image.naturalHeight ?? 0
        let frame = button.frame
        var x = tip.x
        var y = tip.y
        switch tip.position {
        case "top":
            x = frame.x + (frame.width - tw) / 2
            y = frame.y - th - tip.margin
        case "bottom":
            x = frame.x + (frame.width - tw) / 2
            y = frame.maxY + tip.margin
        case "left":
            x = frame.x - tw - tip.margin
            y = frame.y + (frame.height - th) / 2
        case "right":
            x = frame.maxX + tip.margin
            y = frame.y + (frame.height - th) / 2
        default:
            break
        }
        tipImage.position = skPoint(x, y)
        tipNode.addChild(tipImage)
        if tip.fade > 0 {
            tipImage.alpha = 0
            tipImage.run(.fadeIn(withDuration: tip.fade / 1000))
        }
    }

    // MARK: Message visibility (two-finger tap / [hidemessage])

    func setMessagesHidden(_ hidden: Bool) {
        messagesHidden = hidden
        messagesRoot.isHidden = hidden
        fixNode.isHidden = hidden
        tipNode.isHidden = hidden
    }

    // MARK: Transitions and effects

    private func transition(duration: Double) {
        let snapshot = view?.texture(from: content)
        let state = stateProvider()
        backgroundSignature = ""
        updateBackground(duration: 0)
        for layer in state.fore.layers {
            reconcileLayer(layer.name, duration: 0)
        }
        for index in state.fore.messages.indices {
            updateMessage(index)
            renderMessageText(index, revealed: state.fore.messages[index].revealed)
        }
        guard let texture = snapshot, duration > 0 else { return }
        let sprite = SKSpriteNode(texture: texture, size: logical)
        sprite.anchorPoint = .zero
        transitionNode.addChild(sprite)
        sprite.run(.sequence([.fadeOut(withDuration: duration), .removeFromParent()]))
    }

    private static func timingMode(_ easing: String) -> SKActionTimingMode {
        let e = easing.lowercased()
        if e == "linear" { return .linear }
        if e.contains("inout") || e == "swing" || e == "ease" { return .easeInEaseOut }
        if e.contains("out") { return .easeOut }
        if e.contains("in") { return .easeIn }
        return .easeInEaseOut
    }

    private func animate(_ request: AnimationRequest) {
        let duration = request.duration / 1000
        let mode = KAGStageScene.timingMode(request.easing)
        for target in request.targets {
            guard let node = stageNode(for: target.node) else { continue }
            var actions: [SKAction] = []
            let isLayer = target.node.hasPrefix("layer:") || target.node.hasPrefix("message:")
            if target.to.x != nil || target.to.y != nil {
                let destination: CGPoint
                if isLayer {
                    destination = CGPoint(x: CGFloat(target.to.x ?? Double(node.position.x)), y: -CGFloat(target.to.y ?? Double(-node.position.y)))
                } else {
                    let current = kagPoint(fromScene: node.position)
                    let reflectOffset: CGFloat = node.xScale < 0 ? CGFloat((node.userData?["w"] as? Double) ?? 0) : 0
                    var p = skPoint(target.to.x ?? Double(current.x - reflectOffset), target.to.y ?? Double(current.y))
                    p.x += reflectOffset
                    destination = p
                }
                let move = SKAction.move(to: destination, duration: duration)
                move.timingMode = mode
                actions.append(move)
            }
            if target.to.width != nil || target.to.height != nil {
                let baseW = (node.userData?["w"] as? Double) ?? 1
                let baseH = (node.userData?["h"] as? Double) ?? 1
                let sx = CGFloat((target.to.width ?? baseW) / max(1, baseW)) * (node.xScale < 0 ? -1 : 1)
                let sy = CGFloat((target.to.height ?? baseH) / max(1, baseH))
                let scale = SKAction.scaleX(to: sx, y: sy, duration: duration)
                scale.timingMode = mode
                actions.append(scale)
            }
            if let opacity = target.to.opacity {
                let fade = SKAction.fadeAlpha(to: CGFloat(opacity), duration: duration)
                fade.timingMode = mode
                actions.append(fade)
            }
            guard !actions.isEmpty else { continue }
            node.run(.group(actions), withKey: "anim")
        }
    }

    /// Returns the total finite duration in seconds.
    private func keyframe(_ request: KeyframeAnimationRequest) -> Double {
        let duration = request.duration / 1000
        var total = request.delay / 1000
        for id in request.nodes {
            guard let node = stageNode(for: id) else { continue }
            let basePosition = node.position
            let baseAlpha = node.alpha
            let baseXScale = node.xScale
            let baseYScale = node.yScale
            var steps: [SKAction] = []
            var previousPercent = 0.0
            let mode = KAGStageScene.timingMode(request.easing)
            for frame in request.frames {
                let segment = max(0, (frame.percent - previousPercent) * duration)
                previousPercent = frame.percent
                var group: [SKAction] = []
                let p = frame.properties
                func number(_ key: String) -> Double? {
                    guard let raw = p[key] else { return nil }
                    return JSNumber.parseFloat(raw.replacingOccurrences(of: "px", with: "").replacingOccurrences(of: "deg", with: ""))
                }
                if number("x") != nil || number("y") != nil {
                    let dx = CGFloat(number("x") ?? 0)
                    let dy = CGFloat(number("y") ?? 0)
                    let move = SKAction.move(to: CGPoint(x: basePosition.x + dx, y: basePosition.y - dy), duration: segment)
                    move.timingMode = mode
                    group.append(move)
                }
                if let rotation = number("rotate") ?? number("rotateZ") {
                    group.append(.rotate(toAngle: -CGFloat(rotation) * .pi / 180, duration: segment, shortestUnitArc: false))
                }
                if let scale = number("scale") {
                    group.append(.scaleX(to: baseXScale * CGFloat(scale), y: baseYScale * CGFloat(scale), duration: segment))
                } else if number("scaleX") != nil || number("scaleY") != nil {
                    group.append(.scaleX(to: baseXScale * CGFloat(number("scaleX") ?? 1), y: baseYScale * CGFloat(number("scaleY") ?? 1), duration: segment))
                }
                if let opacity = number("opacity") {
                    group.append(.fadeAlpha(to: baseAlpha * CGFloat(opacity), duration: segment))
                }
                steps.append(group.isEmpty ? .wait(forDuration: segment) : .group(group))
            }
            var cycle = SKAction.sequence(steps)
            if request.direction == "alternate" || request.direction == "alternate-reverse" {
                cycle = .sequence([cycle, cycle.reversed()])
            }
            var action: SKAction = request.count == 0 ? .repeatForever(cycle) : .repeat(cycle, count: max(1, request.count))
            if request.delay > 0 {
                action = .sequence([.wait(forDuration: request.delay / 1000), action])
            }
            node.run(action, withKey: "kanim")
            let cycles = (request.direction.hasPrefix("alternate") ? 2.0 : 1.0) * Double(max(1, request.count))
            total = max(total, request.delay / 1000 + duration * cycles)
        }
        return total
    }

    private func stopAnimations(_ ids: [StageNodeID]) {
        for id in ids {
            guard let node = stageNode(for: id) else { continue }
            node.removeAction(forKey: "anim")
            node.removeAction(forKey: "kanim")
            node.zRotation = 0
        }
        let state = stateProvider()
        for layer in state.fore.layers {
            reconcileLayer(layer.name, duration: 0)
        }
    }

    private func quake(duration: Double, hmax: Double, vmax: Double, count: Int) {
        let steps = max(1, count * 2)
        let stepDuration = duration / Double(steps)
        var actions: [SKAction] = []
        for i in 0..<steps {
            let sign: Double = i % 2 == 0 ? 1 : -1
            let dx = CGFloat(sign * Double.random(in: hmax * 0.5...max(hmax * 0.5, hmax)))
            let dy = CGFloat(-sign * Double.random(in: vmax * 0.5...max(vmax * 0.5, vmax)))
            actions.append(.move(to: CGPoint(x: dx, y: dy), duration: stepDuration))
        }
        actions.append(.move(to: .zero, duration: stepDuration))
        content.removeAction(forKey: "quake")
        content.run(.sequence(actions), withKey: "quake")
    }

    private func showMask(color: KAGColor?, image: ImageRef?, duration: Double) {
        maskNode.removeAllChildren()
        maskNode.color = color?.uiColor ?? .black
        if let image = image {
            let node = makeImageNode(image, width: Double(logical.width), height: Double(logical.height))
            node.position = CGPoint(x: 0, y: logical.height)
            maskNode.addChild(node)
        }
        maskNode.isHidden = false
        maskNode.removeAllActions()
        if duration > 0 {
            maskNode.run(.fadeIn(withDuration: duration))
        } else {
            maskNode.alpha = 1
        }
    }

    private func hideMask(duration: Double) {
        maskNode.removeAllActions()
        if duration > 0 {
            maskNode.run(.sequence([.fadeOut(withDuration: duration), .hide()]))
        } else {
            maskNode.alpha = 0
            maskNode.isHidden = true
        }
    }

    private func setBackgroundMovie(key: String?, loop: Bool, volume: Double) {
        videoNode?.removeFromParent()
        videoPlayer?.pause()
        if let observer = videoObserver {
            NotificationCenter.default.removeObserver(observer)
            videoObserver = nil
        }
        videoNode = nil
        videoPlayer = nil
        videoLoader = nil
        guard let key = key, let entry = assets.entry(for: key) else { return }
        let loader = PAKResourceLoader(assets: assets, entry: entry)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: loader.makeAsset()))
        player.volume = Float(volume)
        player.actionAtItemEnd = loop ? .none : .pause
        if loop {
            videoObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak player] _ in
                player?.seek(to: .zero)
                player?.play()
            }
        }
        let node = SKVideoNode(avPlayer: player)
        node.size = logical
        node.position = CGPoint(x: logical.width / 2, y: logical.height / 2)
        node.zPosition = 0.5
        backgroundNode.addChild(node)
        node.play()
        videoNode = node
        videoPlayer = player
        videoLoader = loader
    }

    // MARK: Hit testing

    func hitTarget(atKAG point: CGPoint) -> StageHitTarget? {
        let state = stateProvider()
        let x = Double(point.x)
        let y = Double(point.y)
        if !messagesHidden {
            if state.menuButtonVisible && menuButtonFrame.contains(x: x, y: y) {
                return .menuButton
            }
            for b in state.fix.buttons.sorted(by: { $0.order > $1.order }) where b.visible && b.frame.contains(x: x, y: y) {
                return .button(b.id)
            }
        }
        if state.free.visible {
            for b in state.free.buttons.sorted(by: { $0.order > $1.order }) where b.visible && b.frame.contains(x: x, y: y) {
                return .button(b.id)
            }
            for e in state.free.edits where e.rect.contains(x: x, y: y) {
                return .edit(e.id)
            }
            for c in state.free.clickables.reversed() where c.rect.contains(x: x, y: y) {
                return .clickable(c.id)
            }
            for area in linkHitAreas where area.rect.contains(x: x, y: y) {
                return .link(area.id)
            }
        }
        return nil
    }

    func buttonFrame(_ id: String) -> KAGRect? {
        stateProvider().button(id: id)?.frame
    }

    /// Thumbnail of the current frame for save slots.
    func snapshotPNG(maxWidth: CGFloat = 320) -> Data? {
        guard let view = view, let texture = view.texture(from: content) else { return nil }
        let cg = texture.cgImage()
        let source = UIImage(cgImage: cg)
        let ratio = maxWidth / max(1, source.size.width)
        let size = CGSize(width: maxWidth, height: max(1, source.size.height * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }
        return image.pngData()
    }
}
