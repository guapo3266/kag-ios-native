#if canImport(JavaScriptCore)
import Foundation
import JavaScriptCore

extension KAGRuntimeVM {
    func executeStageTag(_ name: String, _ pm: KAGParams) {
        // These tags replace the foreground or write animation endpoints into the
        // model *before* emitting their events. Render the previous state first.
        switch name {
        case "trans", "anim", "chara_move", "chara_show", "chara_hide", "mtext":
            flushStageUpdates()
        default:
            break
        }
        switch name {
        // Layers & images
        case "layopt": tagLayopt(pm)
        case "image": tagImage(pm)
        case "freeimage", "freelayer": tagFreeimage(pm)
        case "free": tagFree(pm)
        case "bg", "bg2": tagBG(pm)
        case "backlay": tagBacklay(pm)
        case "trans": tagTrans(pm)
        case "ptext": tagPtext(pm)
        case "mtext": tagMtext(pm)
        case "layermode": tagLayermode(pm)
        case "free_layermode": tagFreeLayermode(pm)
        case "quake": tagQuake(pm)
        case "mask": tagMask(pm)
        case "mask_off":
            emitEffect(.unmask(duration: effectTime(pm.string("time"), default: 1000)), wait: pm.string("wait", default: "true") == "true")
        case "bgmovie": tagBGMovie(pm)
        case "stop_bgmovie": emit(.backgroundMovie(key: nil, loop: false, volume: 0))
        // Characters
        case "chara_config": tagCharaConfig(pm)
        case "chara_new": tagCharaNew(pm)
        case "chara_show": tagCharaShow(pm)
        case "chara_hide": tagCharaHide(pm)
        case "chara_hide_all": tagCharaHideAll(pm)
        case "chara_delete":
            charas[pm.string("name")] = nil
        case "chara_mod": tagCharaMod(pm)
        case "chara_move": tagCharaMove(pm)
        case "chara_face":
            if var def = charas[pm.string("name")] {
                def.faces[pm.string("face")] = pm.string("storage")
                charas[def.name] = def
            }
        case "chara_layer": tagCharaLayer(pm)
        case "chara_layer_mod":
            if var def = charas[pm.string("name")], var layer = def.layers[pm.string("part")] {
                layer.zIndex = pm.string("zindex")
                def.layers[pm.string("part")] = layer
                charas[def.name] = def
            }
        case "chara_part": tagCharaPart(pm)
        case "chara_part_reset": tagCharaPartReset(pm)
        // Interactive UI
        case "button": tagButton(pm)
        case "glink": tagGlink(pm)
        case "clickable": tagClickable(pm)
        case "link": tagLink(pm)
        case "endlink": tagEndlink()
        case "edit": tagEdit(pm)
        case "commit": tagCommit()
        case "clearfix": tagClearfix(pm)
        case "button_ex": tagButtonEx(pm)
        case "button_ex_restore":
            stage.activeTipButton = nil
            engine.execute("tf._button_ex_tip = false")
            emit(.tooltip(buttonID: nil))
        // Animation
        case "anim": tagAnim(pm)
        case "stopanim": emit(.stopAnimations(nodes: animationNodes(pm)))
        case "keyframe":
            currentKeyframe = pm.string("name")
            keyframes[pm.string("name")] = []
        case "frame": tagFrame(pm)
        case "endkeyframe": currentKeyframe = nil
        case "kanim": tagKanim(pm)
        case "stop_kanim": emit(.stopAnimations(nodes: animationNodes(pm)))
        // Audio & video
        case "playbgm": tagPlayBGM(pm, fadeIn: pm.string("fadein", default: "false") == "true" ? effectTime(pm.string("time"), default: 2000) : 0)
        case "fadeinbgm": tagPlayBGM(pm, fadeIn: effectTime(pm.string("time"), default: 2000))
        case "xchgbgm": tagPlayBGM(pm, fadeIn: 0, crossfade: effectTime(pm.string("time"), default: 2000))
        case "stopbgm":
            audio.currentBGM = ""
            engine.setStat("current_bgm", "")
            playAudio(.stopBGM(fadeOut: 0))
        case "fadeoutbgm":
            audio.currentBGM = ""
            engine.setStat("current_bgm", "")
            playAudio(.stopBGM(fadeOut: effectTime(pm.string("time"), default: 2000)))
        case "playse": tagPlaySE(pm, fadeIn: 0)
        case "fadeinse": tagPlaySE(pm, fadeIn: effectTime(pm.string("time"), default: 2000))
        case "stopse":
            let buffer = pm.nonEmpty("buf")
            if let buffer = buffer { audio.loopingSE[buffer] = nil } else { audio.loopingSE.removeAll() }
            playAudio(.stopSE(buffer: buffer, fadeOut: 0))
        case "fadeoutse":
            let buffer = pm.nonEmpty("buf")
            if let buffer = buffer { audio.loopingSE[buffer] = nil }
            playAudio(.stopSE(buffer: buffer, fadeOut: effectTime(pm.string("time"), default: 2000)))
        case "bgmopt": tagBGMOpt(pm)
        case "seopt": tagSEOpt(pm)
        case "movie": tagMovie(pm)
        default:
            if !KAGRuntimeVM.noOpTags.contains(name) {
                log(.debug, "\(location()): [\(name)] has no native implementation")
            }
        }
    }

    // MARK: Helpers

    func resolveImage(_ storage: String, folder: String) -> ImageRef? {
        let trimmed = KAGText.trim(storage)
        if trimmed.isEmpty || trimmed == "none" { return nil }
        guard let entry = assets.resolve(storage: trimmed, folder: folder, fallbackFolders: ["fgimage", "image", "bgimage"]) else {
            log(.warning, "\(location()): image '\(storage)' not found in \(folder)/")
            return nil
        }
        return ImageRef(key: entry.key, geometry: entry.geometry)
    }

    static func splitNames(_ raw: String?) -> [String] {
        guard let raw = raw else { return [] }
        return raw.components(separatedBy: ",").map { KAGText.trim($0) }.filter { !$0.isEmpty }
    }

    func number(_ pm: KAGParams, _ keys: [String]) -> Double? {
        for key in keys {
            if let raw = pm.nonEmpty(key), let value = JSNumber.parseFloat(raw) {
                return value
            }
        }
        return nil
    }

    func ensureLayer(_ page: inout LayerPage, _ name: String) -> Int {
        if let index = page.layerIndex(name) { return index }
        page.layers.append(ForegroundLayerState(name: name, visible: false))
        return page.layers.count - 1
    }

    func isCharaOnStage(_ name: String) -> Bool {
        stage.fore.layers.contains { layer in layer.charas.contains { $0.name == name && $0.visible } }
    }

    func emitLayer(_ name: String, page: String, duration: Double, wait: Bool) {
        guard page == "fore" else { return }
        if name == "base" {
            emitEffect(.background(duration: duration, method: "crossfade"), wait: wait && duration > 0)
        } else if let index = messageIndex(name) {
            emit(.message(index: index))
        } else if name == "fix" {
            emit(.fixLayer)
        } else {
            emitEffect(.layer(name: name, duration: duration), wait: wait && duration > 0)
        }
    }

    // MARK: Layers

    /// A fade needs both the old sprites and the new ones, even with wait=false.
    private func layerChangeTime(_ pm: KAGParams, default defaultValue: Double = 0) -> Double {
        let time = effectTime(pm.string("time"), default: defaultValue)
        if time > 0 { flushStageUpdates() }
        return time
    }

    func tagLayopt(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "0")
        let page = pm.string("page", default: "fore")
        if let index = messageIndex(layer) {
            stage.withPage(page) { p in
                guard p.messages.indices.contains(index) else { return }
                if let v = pm.nonEmpty("visible") { p.messages[index].visible = v == "true" }
                if let v = pm.nonEmpty("left").flatMap(JSNumber.parseFloat) { p.messages[index].rect.x = v }
                if let v = pm.nonEmpty("top").flatMap(JSNumber.parseFloat) { p.messages[index].rect.y = v }
                if let v = pm.nonEmpty("opacity") { p.messages[index].opacity = KAGColor.opacity(fromKAG: v) }
            }
            if page == "fore" { emit(.message(index: index)) }
            return
        }
        if layer == "fix" {
            return
        }
        stage.withPage(page) { p in
            let idx = ensureLayer(&p, layer)
            if let v = pm.nonEmpty("visible") { p.layers[idx].visible = v == "true" }
            if let v = pm.nonEmpty("left").flatMap(JSNumber.parseFloat) { p.layers[idx].offsetX = v }
            if let v = pm.nonEmpty("top").flatMap(JSNumber.parseFloat) { p.layers[idx].offsetY = v }
            if let v = pm.nonEmpty("opacity") { p.layers[idx].opacity = KAGColor.opacity(fromKAG: v) }
        }
        emitLayer(layer, page: page, duration: 0, wait: false)
    }

    func tagImage(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "base")
        let page = pm.string("page", default: "fore")
        let time = layerChangeTime(pm)
        let wait = pm.string("wait", default: "true") == "true"
        if layer == "base" {
            guard let image = resolveImage(pm.string("storage"), folder: pm.nonEmpty("folder") ?? "bgimage") else { return }
            stage.withPage(page) { $0.background = BackgroundState(image: image, color: nil) }
            emitLayer("base", page: page, duration: time, wait: wait)
            return
        }
        guard let image = resolveImage(pm.string("storage"), folder: pm.nonEmpty("folder") ?? "fgimage") else { return }
        var x = number(pm, ["left", "x"]) ?? 0
        if let pos = pm.nonEmpty("pos") {
            let map = ["left": "left", "l": "left", "left_center": "left_center", "lc": "left_center", "center": "center",
                       "c": "center", "right_center": "right_center", "rc": "right_center", "right": "right", "r": "right"]
            if let key = map[pos], let v = config["scPositionX." + key].flatMap(JSNumber.parseFloat) {
                x = v
            }
        }
        let y = number(pm, ["top", "y"]) ?? 0
        let item = LayerImageState(
            id: nextID("img"), names: KAGRuntimeVM.splitNames(pm["name"]), image: image, x: x, y: y,
            width: number(pm, ["width"]), height: number(pm, ["height"]), zIndex: pm.int("zindex", default: 1),
            order: stage.nextOrder(), opacity: 1, visible: true, reflect: pm.string("reflect") == "true")
        let back = pm.string("depth", default: "front") == "back"
        stage.withPage(page) { p in
            let idx = ensureLayer(&p, layer)
            if back {
                var copy = item
                copy.order = (p.layers[idx].images.map { $0.order }.min() ?? 0) - 1
                p.layers[idx].images.insert(copy, at: 0)
            } else {
                p.layers[idx].images.append(item)
            }
            if pm.string("visible") == "true" && page == "fore" {
                p.layers[idx].visible = true
            }
        }
        emitLayer(layer, page: page, duration: time, wait: wait)
    }

    func tagFreeimage(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "base")
        let page = pm.string("page", default: "fore")
        let time = layerChangeTime(pm)
        let wait = pm.string("wait", default: "true") == "true"
        stage.withPage(page) { p in
            if layer == "base" {
                p.background = BackgroundState(image: nil, color: .black)
            } else if let idx = p.layerIndex(layer) {
                p.layers[idx].images.removeAll()
                p.layers[idx].charas.removeAll()
                p.layers[idx].ptexts.removeAll()
            }
        }
        emitLayer(layer, page: page, duration: time, wait: wait)
    }

    func tagFree(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "0")
        let page = pm.string("page", default: "fore")
        let name = pm.string("name")
        let time = layerChangeTime(pm)
        let wait = pm.string("wait", default: "true") == "true"
        guard !name.isEmpty else { return }
        if layer == "fix" {
            stage.fix.buttons.removeAll { $0.names.contains(name) }
            stage.fix.ptexts.removeAll { $0.names.contains(name) }
            stage.fix.images.removeAll { $0.names.contains(name) }
            emit(.fixLayer)
            return
        }
        if let index = messageIndex(layer) {
            stage.withPage(page) { p in
                if p.messages.indices.contains(index) { p.messages[index].ptexts.removeAll { $0.names.contains(name) } }
            }
            if page == "fore" { emit(.message(index: index)) }
            return
        }
        stage.withPage(page) { p in
            guard let idx = p.layerIndex(layer) else { return }
            p.layers[idx].images.removeAll { $0.names.contains(name) }
            p.layers[idx].ptexts.removeAll { $0.names.contains(name) }
            p.layers[idx].charas.removeAll { $0.name == name }
        }
        emitLayer(layer, page: page, duration: time, wait: wait)
    }

    func tagBG(_ pm: KAGParams) {
        let page = pm.string("page", default: "fore")
        guard let image = resolveImage(pm.string("storage"), folder: pm.nonEmpty("folder") ?? "bgimage") else { return }
        let time = effectTime(pm.string("time"), default: 3000)
        let method = pm.string("method", default: "crossfade")
        stage.withPage(page) { $0.background = BackgroundState(image: image, color: nil) }
        if page == "fore" {
            emitEffect(.background(duration: time, method: method), wait: pm.string("wait", default: "true") == "true" && time > 0)
        }
    }

    func tagBacklay(_ pm: KAGParams) {
        let layer = pm.string("layer")
        if layer.isEmpty {
            stage.back = stage.fore
            return
        }
        if layer == "base" {
            stage.back.background = stage.fore.background
        } else if let index = messageIndex(layer) {
            if stage.fore.messages.indices.contains(index), stage.back.messages.indices.contains(index) {
                stage.back.messages[index] = stage.fore.messages[index]
            }
        } else if let fi = stage.fore.layerIndex(layer) {
            var back = stage.back
            let bi = ensureLayer(&back, layer)
            back.layers[bi] = stage.fore.layers[fi]
            stage.back = back
        }
    }

    func tagTrans(_ pm: KAGParams) {
        let layer = pm.string("layer")
        let time = effectTime(pm.string("time"), default: 1000)
        let method = pm.string("method", default: "crossfade")
        if layer.isEmpty || layer == "all" {
            stage.fore = stage.back
        } else if layer == "base" {
            stage.fore.background = stage.back.background
        } else if let index = messageIndex(layer) {
            if stage.fore.messages.indices.contains(index), stage.back.messages.indices.contains(index) {
                stage.fore.messages[index] = stage.back.messages[index]
            }
        } else if let bi = stage.back.layerIndex(layer) {
            var fore = stage.fore
            let fi = ensureLayer(&fore, layer)
            fore.layers[fi] = stage.back.layers[bi]
            stage.fore = fore
        }
        runningTransitions += 1
        emit(.transition(duration: time, method: method)) { [weak self] in
            guard let self = self else { return }
            self.runningTransitions = max(0, self.runningTransitions - 1)
            if self.runningTransitions == 0 && self.waitingForTransitions {
                self.waitingForTransitions = false
                let resume = self.transitionResume
                self.transitionResume = nil
                resume?()
            }
        }
    }

    func fontStyle(from pm: KAGParams, defaultSize: Double? = nil) -> FontStyle {
        let defaults = currentDefaultFont()
        let size = number(pm, ["size"]) ?? defaultSize ?? defaults.size
        let color = pm.nonEmpty("color").flatMap { KAGColor.parse($0) } ?? defaults.color
        let bold = pm.nonEmpty("bold").map { $0 == "true" || $0 == "bold" } ?? defaults.bold
        let italic = pm.nonEmpty("italic").map { $0 == "true" } ?? false
        let face = pm.nonEmpty("face") ?? defaults.face
        let shadow = pm.nonEmpty("shadow").flatMap { KAGColor.parse($0) }
        let edge = pm.nonEmpty("edge").flatMap { $0 == "none" ? nil : KAGColor.parse($0.components(separatedBy: " ").first ?? $0) }
        return FontStyle(size: size, color: color, bold: bold, italic: italic, face: face, shadow: shadow, edge: edge)
    }

    func currentDefaultFont() -> FontStyle {
        let defaults = engine.fontObject("default_font")
        let size = defaults["size"].flatMap(JSNumber.parseFloat) ?? Double(config.defaultFontSize)
        let color = defaults["color"].flatMap { KAGColor.parse($0) } ?? .white
        return FontStyle(size: size, color: color, bold: defaults["bold"] == "bold", italic: false, face: defaults["face"] ?? "")
    }

    func tagPtext(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "0")
        let page = pm.string("page", default: "fore")
        let text = pm.string("text")
        let names = KAGRuntimeVM.splitNames(pm["name"])
        let font = fontStyle(from: pm)
        if pm.string("overwrite") == "true", let first = names.first {
            var found = false
            func overwrite(_ list: inout [PTextState]) {
                for i in list.indices where list[i].names.contains(first) {
                    list[i].text = text
                    found = true
                }
            }
            stage.withPage(page) { p in
                for i in p.layers.indices { overwrite(&p.layers[i].ptexts) }
                for i in p.messages.indices { overwrite(&p.messages[i].ptexts) }
            }
            overwrite(&stage.fix.ptexts)
            if found {
                emitLayer(layer, page: page, duration: 0, wait: false)
                return
            }
        }
        let item = PTextState(
            id: nextID("ptext"), names: names, layer: layer, x: number(pm, ["x", "left"]) ?? 0, y: number(pm, ["y", "top"]) ?? 0,
            width: number(pm, ["width"]), text: text, font: font, align: pm.string("align", default: "left"),
            zIndex: pm.int("zindex", default: 1), order: stage.nextOrder(), opacity: 1, visible: true)
        let time = layerChangeTime(pm)
        if layer == "fix" {
            stage.fix.ptexts.append(item)
            emit(.fixLayer)
            return
        }
        if let index = messageIndex(layer) {
            stage.withPage(page) { p in
                if p.messages.indices.contains(index) { p.messages[index].ptexts.append(item) }
            }
            if page == "fore" { emit(.message(index: index)) }
            return
        }
        stage.withPage(page) { p in
            let idx = ensureLayer(&p, layer)
            p.layers[idx].ptexts.append(item)
        }
        emitLayer(layer, page: page, duration: time, wait: pm.string("wait", default: "true") == "true")
    }

    func tagMtext(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "0")
        let id = nextID("mtext")
        let item = PTextState(
            id: id, names: KAGRuntimeVM.splitNames(pm["name"]), layer: layer, x: number(pm, ["x"]) ?? 0, y: number(pm, ["y"]) ?? 0,
            width: number(pm, ["width"]), text: pm.string("text"), font: fontStyle(from: pm), align: pm.string("align", default: "left"),
            zIndex: pm.int("zindex", default: 1), order: stage.nextOrder(), opacity: 1, visible: true)
        stage.withPage("fore") { p in
            let idx = ensureLayer(&p, layer)
            p.layers[idx].ptexts.append(item)
            p.layers[idx].visible = true
        }
        let time = effectTime(pm.string("time"), default: 2000)
        let fadeIn = effectTime(pm.string("in_delay"), default: 500)
        let fadeOut = effectTime(pm.string("out_delay"), default: 500)
        let fadeOutEnabled = pm.string("fadeout", default: "true") == "true"
        let wait = pm.string("wait", default: "true") == "true"
        let done: (() -> Void)? = wait ? beginAsync(.effect) : nil
        emit(.layer(name: layer, duration: fadeIn))
        schedule(fadeIn + time) { [weak self] in
            guard let self = self else { return }
            if fadeOutEnabled {
                self.stage.withPage("fore") { p in
                    if let idx = p.layerIndex(layer) { p.layers[idx].ptexts.removeAll { $0.id == id } }
                }
                self.emit(.layer(name: layer, duration: fadeOut)) {
                    done?()
                }
            } else {
                done?()
            }
        }
    }

    func tagLayermode(_ pm: KAGParams) {
        let folder = pm.nonEmpty("folder") ?? "image"
        let image = pm.nonEmpty("graphic").flatMap { resolveImage($0, folder: folder) }
        let mode = LayerModeState(
            id: nextID("blend"), name: pm.string("name"), image: image,
            color: pm.nonEmpty("color").flatMap { KAGColor.parse($0) }, mode: pm.string("mode", default: "multiply"),
            opacity: pm.nonEmpty("opacity").map { KAGColor.opacity(fromKAG: $0) } ?? 1)
        stage.layerModes.append(mode)
        let time = effectTime(pm.string("time"), default: 500)
        emitEffect(.layerModes(duration: time), wait: pm.string("wait", default: "true") == "true" && time > 0)
    }

    func tagFreeLayermode(_ pm: KAGParams) {
        let name = pm.string("name")
        let before = stage.layerModes.count
        if name.isEmpty {
            stage.layerModes.removeAll()
        } else {
            stage.layerModes.removeAll { $0.name == name }
        }
        guard before != stage.layerModes.count else { return }
        let time = effectTime(pm.string("time"), default: 500)
        emitEffect(.layerModes(duration: time), wait: pm.string("wait", default: "true") == "true" && time > 0)
    }

    func tagQuake(_ pm: KAGParams) {
        let time = effectTime(pm.string("time"), default: 300)
        let count = pm.int("count", default: 5)
        let hmax = number(pm, ["hmax"]) ?? 10
        let vmax = number(pm, ["vmax"]) ?? 10
        if pm.string("wait", default: "true") == "true" {
            emitEffect(.quake(duration: time, hmax: hmax, vmax: vmax, count: count), wait: true)
            return
        }
        runningQuakes += 1
        emit(.quake(duration: time, hmax: hmax, vmax: vmax, count: count)) { [weak self] in
            guard let self = self else { return }
            self.runningQuakes = max(0, self.runningQuakes - 1)
            if self.runningQuakes == 0 && self.waitingForQuake {
                self.waitingForQuake = false
                let resume = self.quakeResume
                self.quakeResume = nil
                resume?()
            }
        }
    }

    func tagMask(_ pm: KAGParams) {
        let color = pm.nonEmpty("color").flatMap { KAGColor.parse($0) } ?? .black
        let image = pm.nonEmpty("graphic").flatMap { resolveImage($0, folder: pm.nonEmpty("folder") ?? "image") }
        emitEffect(.mask(color: color, image: image, duration: effectTime(pm.string("time"), default: 1000)),
                   wait: pm.string("wait", default: "true") == "true")
    }

    func tagBGMovie(_ pm: KAGParams) {
        guard let entry = assets.resolve(storage: pm.string("storage"), folder: "video") else {
            log(.warning, "\(location()): movie '\(pm.string("storage"))' not found")
            return
        }
        emit(.backgroundMovie(key: entry.key, loop: pm.string("loop", default: "true") == "true",
                              volume: (number(pm, ["volume"]) ?? 0) / 100))
    }

    // MARK: Characters

    func tagCharaConfig(_ pm: KAGParams) {
        if let v = pm.nonEmpty("pos_mode") { charaConfig.posMode = v == "true" }
        if let v = pm.nonEmpty("effect") { charaConfig.effect = v }
        if let v = pm.nonEmpty("ptext") { charaConfig.ptext = v }
        if let v = pm.nonEmpty("time").flatMap(JSNumber.parseFloat) { charaConfig.time = v }
        if let v = pm.nonEmpty("memory") { charaConfig.memory = v == "true" }
        if let v = pm.nonEmpty("anim") { charaConfig.anim = v == "true" }
        if let v = pm.nonEmpty("pos_change_time").flatMap(JSNumber.parseFloat) { charaConfig.posChangeTime = v }
        if let v = pm.nonEmpty("talk_focus") { charaConfig.talkFocus = v }
        if let v = pm.nonEmpty("talk_anim") { charaConfig.talkAnim = v }
    }

    func tagCharaNew(_ pm: KAGParams) {
        let name = pm.string("name")
        let def = CharaDefinition(
            name: name, storage: pm.string("storage"), width: pm.string("width"), height: pm.string("height"),
            jname: pm.string("jname"), color: pm.string("color"), reflect: pm.string("reflect") == "true",
            faces: ["default": pm.string("storage")], layers: [:], layerOrder: [], isShown: false)
        charas[name] = def
        if !def.jname.isEmpty {
            jcharas[def.jname] = name
        }
    }

    func tagCharaLayer(_ pm: KAGParams) {
        let name = pm.string("name")
        guard var def = charas[name] else {
            log(.error, "\(location()): character '\(name)' is not defined. Please define it with [chara_new]")
            return
        }
        let part = pm.string("part")
        let id = pm.string("id")
        var initPart = false
        if def.layers[part] == nil {
            initPart = true
            def.layers[part] = CharaLayerDefinition(defaultPartID: id, currentPartID: id, zIndex: pm.string("zindex"), allowStorage: nil, parts: [:])
            def.layerOrder.append(part)
        }
        guard var layer = def.layers[part] else { return }
        let visible = layer.parts[id]?.visible ?? initPart
        layer.parts[id] = CharaPartDefinition(storage: pm.string("storage"), zIndex: pm.string("zindex"), visible: visible)
        def.layers[part] = layer
        charas[name] = def
    }

    func makeParts(for def: CharaDefinition) -> [CharaPartState] {
        def.layerOrder.compactMap { key -> CharaPartState? in
            guard let layer = def.layers[key] else { return nil }
            var storage = layer.parts[layer.currentPartID]?.storage ?? ""
            if layer.currentPartID == "allow_storage" {
                storage = layer.allowStorage ?? ""
            }
            let image = storage == "none" ? nil : resolveImage(storage, folder: "fgimage")
            return CharaPartState(part: key, image: image, zIndex: Int(layer.zIndex) ?? 0)
        }
    }

    func charaDisplaySize(_ def: CharaDefinition, base: ImageRef) -> (Double, Double) {
        let naturalW = base.naturalWidth ?? 0
        let naturalH = base.naturalHeight ?? 0
        let explicitW = JSNumber.parseFloat(def.width)
        let explicitH = JSNumber.parseFloat(def.height)
        let w = explicitW ?? naturalW
        var h = explicitH ?? naturalH
        if explicitH == nil, let ew = explicitW, naturalW > 0 {
            h = naturalH * ew / naturalW
        }
        return (w, h)
    }

    func tagCharaShow(_ pm: KAGParams) {
        let name = pm.string("name")
        guard var def = charas[name] else {
            log(.error, "\(location()): character '\(name)' is not defined. Please define it with [chara_new]")
            return
        }
        if isCharaOnStage(name) { return }
        var storage = def.storage
        let face = pm.string("face")
        if !face.isEmpty {
            guard let faceStorage = def.faces[face] else {
                log(.error, "\(location()): face '\(face)' of character '\(name)' is not defined")
                return
            }
            storage = faceStorage
        } else if let override = pm.nonEmpty("storage") {
            storage = override
            def.storage = override
        }
        if let w = pm.nonEmpty("width") { def.width = w }
        if let h = pm.nonEmpty("height") { def.height = h }
        if let reflect = pm.nonEmpty("reflect") { def.reflect = reflect == "true" }
        guard let base = resolveImage(storage, folder: "fgimage") else { return }
        let (width, height) = charaDisplaySize(def, base: base)
        let layerName = pm.string("layer", default: "0")
        let page = pm.string("page", default: "fore")
        let time = effectTime(pm.string("time"), default: 1000)
        let left = pm.string("left", default: "0")
        let top = pm.string("top", default: "0")

        var chara = CharaState(
            name: name, layer: layerName, base: base, x: JSNumber.parseFloat(left) ?? 0, y: JSNumber.parseFloat(top) ?? 0,
            width: width, height: height, zIndex: pm.int("zindex", default: 1), order: stage.nextOrder(),
            reflect: def.reflect, opacity: 1, visible: true, parts: makeParts(for: def))
        var reposition: [AnimationTarget] = []
        let screenWidth = stage.width
        let screenHeight = stage.height
        let autoPosition = charaConfig.posMode && left == "0"
        let depthBack = pm.string("depth", default: "front") == "back"
        stage.withPage(page) { p in
            let idx = ensureLayer(&p, layerName)
            if autoPosition {
                chara.y = top != "0" ? (JSNumber.parseFloat(top) ?? 0) : screenHeight - height
                let existing = p.layers[idx].charas
                let base = floor(screenWidth / Double(existing.count + 2))
                chara.x = base - floor(width / 2)
                var tmpBase = base
                for i in existing.indices.reversed() {
                    tmpBase += base
                    let newLeft = tmpBase - floor(p.layers[idx].charas[i].width / 2)
                    p.layers[idx].charas[i].x = newLeft
                    reposition.append(AnimationTarget(node: "chara:" + p.layers[idx].charas[i].name, to: AnimationFrame(x: newLeft)))
                }
            }
            if depthBack {
                chara.order = (p.layers[idx].charas.map { $0.order }.min() ?? 0) - 1
                p.layers[idx].charas.insert(chara, at: 0)
            } else {
                p.layers[idx].charas.append(chara)
            }
            p.layers[idx].visible = true
        }
        def.isShown = true
        charas[name] = def
        guard page == "fore" else { return }
        let wait = pm.string("wait", default: "true") == "true"
        let done: (() -> Void)? = wait ? beginAsync(.effect) : nil
        var pending = 1 + (reposition.isEmpty ? 0 : 1)
        let finish: () -> Void = {
            pending -= 1
            if pending == 0 { done?() }
        }
        if !reposition.isEmpty {
            let request = AnimationRequest(id: idCounter + 1, targets: reposition, duration: effectTime(String(charaConfig.posChangeTime), default: 600), easing: charaConfig.effect)
            idCounter += 1
            emit(.animate(request), completion: finish)
        }
        emit(.layer(name: layerName, duration: time), completion: finish)
    }

    func tagCharaHide(_ pm: KAGParams) {
        let name = pm.string("name")
        let page = pm.string("page", default: "fore")
        let time = effectTime(pm.string("time"), default: 1000)
        let wait = pm.string("wait", default: "true") == "true"
        var touchedLayers: [String] = []
        var reposition: [AnimationTarget] = []
        let usePos = charaConfig.posMode && pm.string("pos_mode", default: "true") != "false"
        let screenWidth = stage.width
        stage.withPage(page) { p in
            for idx in p.layers.indices where p.layers[idx].charas.contains(where: { $0.name == name }) {
                p.layers[idx].charas.removeAll { $0.name == name }
                touchedLayers.append(p.layers[idx].name)
                if usePos && !p.layers[idx].charas.isEmpty {
                    let base = floor(screenWidth / Double(p.layers[idx].charas.count + 1))
                    var tmpBase = 0.0
                    for i in p.layers[idx].charas.indices.reversed() {
                        tmpBase += base
                        let newLeft = tmpBase - floor(p.layers[idx].charas[i].width / 2)
                        p.layers[idx].charas[i].x = newLeft
                        reposition.append(AnimationTarget(node: "chara:" + p.layers[idx].charas[i].name, to: AnimationFrame(x: newLeft)))
                    }
                }
            }
        }
        if var def = charas[name] {
            def.isShown = false
            charas[name] = def
        }
        guard page == "fore", !touchedLayers.isEmpty else { return }
        let done: (() -> Void)? = wait ? beginAsync(.effect) : nil
        var pending = touchedLayers.count + (reposition.isEmpty ? 0 : 1)
        let finish: () -> Void = {
            pending -= 1
            if pending == 0 { done?() }
        }
        for layer in touchedLayers {
            emit(.layer(name: layer, duration: time), completion: finish)
        }
        if !reposition.isEmpty {
            idCounter += 1
            emit(.animate(AnimationRequest(id: idCounter, targets: reposition, duration: effectTime(String(charaConfig.posChangeTime), default: 600), easing: charaConfig.effect)), completion: finish)
        }
    }

    func tagCharaHideAll(_ pm: KAGParams) {
        let layer = pm.string("layer", default: "0")
        let page = pm.string("page", default: "fore")
        let time = layerChangeTime(pm, default: 1000)
        var names: [String] = []
        stage.withPage(page) { p in
            if let idx = p.layerIndex(layer) {
                names = p.layers[idx].charas.map { $0.name }
                p.layers[idx].charas.removeAll()
            }
        }
        for name in names {
            if var def = charas[name] {
                def.isShown = false
                charas[name] = def
            }
        }
        emitLayer(layer, page: page, duration: time, wait: pm.string("wait", default: "true") == "true")
    }

    func updateCharaOnStage(_ name: String, page: String = "fore", _ body: (inout CharaState) -> Void) -> String? {
        var layerName: String?
        stage.withPage(page) { p in
            for idx in p.layers.indices {
                for c in p.layers[idx].charas.indices where p.layers[idx].charas[c].name == name {
                    body(&p.layers[idx].charas[c])
                    layerName = p.layers[idx].name
                }
            }
        }
        return layerName
    }

    func tagCharaMod(_ pm: KAGParams) {
        let name = pm.string("name")
        guard var def = charas[name] else {
            log(.error, "\(location()): character '\(name)' is not defined")
            return
        }
        var storage = def.storage
        if let face = pm.nonEmpty("face") {
            guard let faceStorage = def.faces[face] else {
                log(.error, "\(location()): face '\(face)' of character '\(name)' is not defined")
                return
            }
            storage = faceStorage
        } else if let override = pm.nonEmpty("storage") {
            storage = override
        }
        def.storage = storage
        if let reflect = pm.nonEmpty("reflect") { def.reflect = reflect == "true" }
        charas[name] = def
        guard let base = resolveImage(storage, folder: "fgimage") else { return }
        let (width, height) = charaDisplaySize(def, base: base)
        let reflect = def.reflect
        let time = layerChangeTime(pm, default: 600)
        let layer = updateCharaOnStage(name) { chara in
            chara.base = base
            chara.width = width
            chara.height = height
            chara.reflect = reflect
        }
        if let layer = layer {
            emitLayer(layer, page: "fore", duration: time, wait: pm.string("wait", default: "true") == "true")
        }
    }

    static func animatedValue(_ raw: String?, current: Double) -> Double? {
        guard let raw = raw.map({ KAGText.trim($0) }), !raw.isEmpty else { return nil }
        if raw.hasPrefix("+=") { return current + (JSNumber.parseFloat(String(raw.dropFirst(2))) ?? 0) }
        if raw.hasPrefix("-=") { return current - (JSNumber.parseFloat(String(raw.dropFirst(2))) ?? 0) }
        if raw.hasPrefix("*=") { return current * (JSNumber.parseFloat(String(raw.dropFirst(2))) ?? 1) }
        return JSNumber.parseFloat(raw)
    }

    func tagCharaMove(_ pm: KAGParams) {
        let name = pm.string("name")
        var frame = AnimationFrame()
        let layer = updateCharaOnStage(name) { chara in
            if let v = KAGRuntimeVM.animatedValue(pm["left"], current: chara.x) { chara.x = v; frame.x = v }
            if let v = KAGRuntimeVM.animatedValue(pm["top"], current: chara.y) { chara.y = v; frame.y = v }
            if let v = KAGRuntimeVM.animatedValue(pm["width"], current: chara.width) { chara.width = v; frame.width = v }
            if let v = KAGRuntimeVM.animatedValue(pm["height"], current: chara.height) { chara.height = v; frame.height = v }
        }
        guard layer != nil else { return }
        let time = effectTime(pm.string("time"), default: 600)
        idCounter += 1
        let request = AnimationRequest(id: idCounter, targets: [AnimationTarget(node: "chara:" + name, to: frame)], duration: time,
                                       easing: pm.string("effect", default: "swing"))
        emitEffect(.animate(request), wait: pm.string("wait", default: "true") == "true")
    }

    func tagCharaPart(_ pm: KAGParams) {
        let name = pm.string("name")
        guard var def = charas[name] else {
            log(.error, "\(location()): character '\(name)' is not defined")
            return
        }
        guard !def.layers.isEmpty else {
            log(.error, "\(location()): character '\(name)' doesn't have any layers. Please define them with [chara_layer]")
            return
        }
        let allowStorage = pm.string("allow_storage", default: "false") == "true"
        var changes: [String: (storage: String, zIndex: Int)] = [:]
        for (key, value) in pm.pairs {
            guard var layer = def.layers[key] else { continue }
            let zOverride = pm.nonEmpty(key + "_zindex").flatMap { Int($0) }
            if let part = layer.parts[value] {
                layer.currentPartID = value
                changes[key] = (part.storage, zOverride ?? Int(layer.zIndex) ?? 0)
            } else if allowStorage {
                layer.currentPartID = "allow_storage"
                layer.allowStorage = value
                changes[key] = (value, zOverride ?? Int(layer.zIndex) ?? 0)
            } else {
                continue
            }
            def.layers[key] = layer
        }
        charas[name] = def
        guard !changes.isEmpty else { return }
        var resolved: [String: (ImageRef?, Int)] = [:]
        for (key, change) in changes {
            resolved[key] = (change.storage == "none" ? nil : resolveImage(change.storage, folder: "fgimage"), change.zIndex)
        }
        let time = layerChangeTime(pm)
        let layer = updateCharaOnStage(name) { chara in
            for i in chara.parts.indices {
                if let change = resolved[chara.parts[i].part] {
                    chara.parts[i].image = change.0
                    chara.parts[i].zIndex = change.1
                }
            }
        }
        if let layer = layer {
            emitLayer(layer, page: "fore", duration: time, wait: pm.string("wait", default: "true") == "true")
        }
    }

    func tagCharaPartReset(_ pm: KAGParams) {
        let name = pm.string("name")
        guard let def = charas[name] else {
            log(.error, "\(location()): character '\(name)' is not defined")
            return
        }
        var newPM = KAGParams([("name", name)])
        let parts = pm.nonEmpty("part").map { $0.components(separatedBy: ",").map { KAGText.trim($0) } } ?? def.layerOrder
        for key in parts {
            if let layer = def.layers[key] {
                newPM[key] = layer.defaultPartID
            }
        }
        startTag("chara_part", newPM)
    }

    // MARK: Buttons

    func preexpJSON(_ expression: String) -> String {
        guard !expression.isEmpty else { return "" }
        return engine.evaluateString("JSON.stringify([" + expression + "])") ?? ""
    }

    func tagButton(_ pm: KAGParams) {
        let role = pm.string("role")
        let fix = !role.isEmpty || pm.string("fix", default: "false") != "false"
        let folder = pm.string("folder", default: "image")
        let graphic = pm.nonEmpty("graphic").flatMap { resolveImage($0, folder: folder) }
        let button = ButtonState(
            id: nextID("button"), names: KAGRuntimeVM.splitNames(pm["name"]), graphic: graphic,
            enterImage: pm.nonEmpty("enterimg").flatMap { resolveImage($0, folder: folder) },
            clickImage: pm.nonEmpty("clickimg").flatMap { resolveImage($0, folder: folder) },
            x: number(pm, ["x"]) ?? locateX, y: number(pm, ["y"]) ?? locateY,
            width: number(pm, ["width"]), height: number(pm, ["height"]), fix: fix, role: role,
            storage: pm.nonEmpty("storage"), target: pm.nonEmpty("target"), exp: pm.string("exp"),
            preexpValue: preexpJSON(pm.string("preexp")), hint: pm.string("hint"), clickse: pm.string("clickse"),
            enterse: pm.string("enterse"), leavese: pm.string("leavese"), autoNext: pm.string("auto_next", default: "yes"),
            savesnap: pm.string("savesnap") == "true", visible: pm.string("visible", default: "true") == "true",
            clicked: false, zIndex: 99_999_999, order: stage.nextOrder(), text: nil, font: nil, backgroundColor: nil,
            clearMessages: false, tip: nil, exEnterImage: nil, exClickImage: nil, disableExp: "")
        if fix {
            stage.fix.buttons.append(button)
            emit(.fixLayer)
        } else {
            stage.free.buttons.append(button)
            stage.free.visible = true
            emit(.freeLayer)
        }
    }

    func tagGlink(_ pm: KAGParams) {
        let size = number(pm, ["size"]) ?? 30
        let text = pm.string("text")
        let width = number(pm, ["width"]) ?? max(200, Double(text.count) * size + 40)
        let height = number(pm, ["height"]) ?? size + 30
        let folder = "image"
        var font = fontStyle(from: KAGParams([("size", String(size))]))
        font.color = pm.nonEmpty("font_color").flatMap { KAGColor.parse($0) } ?? .white
        if let face = pm.nonEmpty("face") { font.face = face }
        let button = ButtonState(
            id: nextID("glink"), names: KAGRuntimeVM.splitNames(pm["name"]),
            graphic: pm.nonEmpty("graphic").flatMap { resolveImage($0, folder: folder) },
            enterImage: pm.nonEmpty("enterimg").flatMap { resolveImage($0, folder: folder) }, clickImage: nil,
            x: number(pm, ["x"]) ?? (pm.nonEmpty("x") == nil ? (stage.width - width) / 2 : locateX),
            y: number(pm, ["y"]) ?? locateY, width: width, height: height, fix: false, role: "",
            storage: pm.nonEmpty("storage"), target: pm.nonEmpty("target"), exp: pm.string("exp"),
            preexpValue: preexpJSON(pm.string("preexp")), hint: "", clickse: pm.string("clickse"),
            enterse: pm.string("enterse"), leavese: pm.string("leavese"), autoNext: "yes", savesnap: false, visible: true,
            clicked: false, zIndex: 99_999_999, order: stage.nextOrder(), text: text, font: font,
            backgroundColor: KAGColor.parse(glinkColor(pm.string("color", default: "black"))),
            clearMessages: pm.string("cm", default: "true") == "true", tip: nil, exEnterImage: nil, exClickImage: nil,
            disableExp: "")
        stage.free.buttons.append(button)
        stage.free.visible = true
        emit(.freeLayer)
    }

    func glinkColor(_ name: String) -> String {
        let palette = ["black": "0x333333", "gray": "0x777777", "white": "0xf5f5f5", "orange": "0xf08c2b", "red": "0xd9534f",
                       "blue": "0x337ab7", "rosy": "0xd4808f", "green": "0x5cb85c", "pink": "0xff7eb3"]
        return palette[name] ?? name
    }

    func tagClickable(_ pm: KAGParams) {
        let clickable = ClickableState(
            id: nextID("clickable"),
            rect: KAGRect(x: number(pm, ["x"]) ?? 0, y: number(pm, ["y"]) ?? 0, width: number(pm, ["width"]) ?? 0, height: number(pm, ["height"]) ?? 0),
            color: pm.nonEmpty("color").flatMap { KAGColor.parse($0) },
            opacity: pm.nonEmpty("opacity").map { KAGColor.opacity(fromKAG: $0) } ?? 0.55,
            mouseOpacity: pm.nonEmpty("mouseopacity").map { KAGColor.opacity(fromKAG: $0) } ?? 0.75,
            storage: pm.nonEmpty("storage"), target: pm.nonEmpty("target"), exp: pm.string("exp"), clickse: pm.string("clickse"))
        stage.free.clickables.append(clickable)
        stage.free.visible = true
        emit(.freeLayer)
    }

    func tagLink(_ pm: KAGParams) {
        activeLink = TextLinkState(id: nextID("link"), messageIndex: stage.currentMessage, storage: pm.nonEmpty("storage"),
                                   target: pm.nonEmpty("target"), exp: pm.string("exp"), clickse: pm.string("clickse"),
                                   color: pm.nonEmpty("color").flatMap { KAGColor.parse($0) })
    }

    func tagEndlink() {
        guard let link = activeLink else { return }
        stage.free.links.append(link)
        stage.free.visible = true
        activeLink = nil
        emit(.messageText(index: link.messageIndex))
        emit(.freeLayer)
    }

    func tagEdit(_ pm: KAGParams) {
        let edit = EditState(
            id: nextID("edit"), name: pm.string("name"),
            rect: KAGRect(x: number(pm, ["left"]) ?? 0, y: number(pm, ["top"]) ?? 0, width: number(pm, ["width"]) ?? 200, height: number(pm, ["height"]) ?? 40),
            value: pm.string("initial"), placeholder: pm.string("placeholder"), maxChars: pm.int("maxchars", default: 1000),
            fontSize: number(pm, ["size"]) ?? 20, color: pm.nonEmpty("color").flatMap { KAGColor.parse($0) } ?? .black,
            face: pm.string("face"))
        stage.free.edits.append(edit)
        stage.free.visible = true
        emit(.freeLayer)
    }

    func tagCommit() {
        for edit in stage.free.edits where !edit.name.isEmpty {
            engine.assign(edit.name, string: edit.value)
        }
    }

    func tagClearfix(_ pm: KAGParams) {
        if let name = pm.nonEmpty("name") {
            stage.fix.buttons.removeAll { $0.names.contains(name) }
            stage.fix.ptexts.removeAll { $0.names.contains(name) }
            stage.fix.images.removeAll { $0.names.contains(name) }
        } else {
            stage.fix = FixLayerState()
        }
        emit(.fixLayer)
    }

    func tagButtonEx(_ pm: KAGParams) {
        let name = pm.string("name")
        let tip = pm.nonEmpty("tip").flatMap { resolveImage($0, folder: "image") }.map {
            ButtonTipState(image: $0, position: pm.string("tip_pos"), x: number(pm, ["tip_x"]) ?? 0, y: number(pm, ["tip_y"]) ?? 0,
                           margin: number(pm, ["tip_margin"]) ?? 0, fade: number(pm, ["tip_fade"]) ?? 0)
        }
        let enter = pm.nonEmpty("enter").flatMap { resolveImage($0, folder: "image") }
        let click = pm.nonEmpty("click").flatMap { resolveImage($0, folder: "image") }
        let disable = pm.string("disable")
        var found = false
        func apply(_ list: inout [ButtonState]) {
            for i in list.indices where list[i].names.contains(name) {
                found = true
                if let tip = tip { list[i].tip = tip }
                if let enter = enter { list[i].exEnterImage = enter }
                if let click = click { list[i].exClickImage = click }
                if !disable.isEmpty { list[i].disableExp = disable }
            }
        }
        apply(&stage.free.buttons)
        apply(&stage.fix.buttons)
        if !found {
            log(.warning, "\(location()): [button_ex] parent button '\(name)' not found")
            return
        }
        emit(.freeLayer)
        emit(.fixLayer)
    }

    // MARK: Animation

    func animationNodes(_ pm: KAGParams) -> [StageNodeID] {
        if let name = pm.nonEmpty("name") {
            return nodes(named: name)
        }
        if let layer = pm.nonEmpty("layer") {
            if let index = messageIndex(layer) { return ["message:\(index)"] }
            return ["layer:" + layer]
        }
        return []
    }

    func nodes(named name: String) -> [StageNodeID] {
        var ids: [StageNodeID] = []
        for layer in stage.fore.layers {
            ids += layer.images.filter { $0.names.contains(name) }.map { "image:" + $0.id }
            ids += layer.charas.filter { $0.name == name }.map { "chara:" + $0.name }
            ids += layer.ptexts.filter { $0.names.contains(name) }.map { "ptext:" + $0.id }
        }
        for message in stage.fore.messages {
            ids += message.ptexts.filter { $0.names.contains(name) }.map { "ptext:" + $0.id }
        }
        ids += stage.fix.ptexts.filter { $0.names.contains(name) }.map { "ptext:" + $0.id }
        ids += stage.fix.images.filter { $0.names.contains(name) }.map { "image:" + $0.id }
        ids += (stage.free.buttons + stage.fix.buttons).filter { $0.names.contains(name) }.map { "button:" + $0.id }
        return ids
    }

    /// Applies `[anim]` end values to the model and returns the animation frame.
    func applyAnimation(_ node: StageNodeID, _ pm: KAGParams) -> AnimationFrame {
        var frame = AnimationFrame()
        let parts = node.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return frame }
        let kind = parts[0]
        let id = parts[1]
        let opacity = pm.nonEmpty("opacity").map { KAGColor.opacity(fromKAG: $0) }
        func setXY(_ x: inout Double, _ y: inout Double) {
            if let v = KAGRuntimeVM.animatedValue(pm["left"], current: x) { x = v; frame.x = v }
            if let v = KAGRuntimeVM.animatedValue(pm["top"], current: y) { y = v; frame.y = v }
        }
        switch kind {
        case "image":
            for l in stage.fore.layers.indices {
                for i in stage.fore.layers[l].images.indices where stage.fore.layers[l].images[i].id == id {
                    var item = stage.fore.layers[l].images[i]
                    setXY(&item.x, &item.y)
                    let w = item.width ?? item.image.naturalWidth ?? 0
                    let h = item.height ?? item.image.naturalHeight ?? 0
                    if let v = KAGRuntimeVM.animatedValue(pm["width"], current: w) { item.width = v; frame.width = v }
                    if let v = KAGRuntimeVM.animatedValue(pm["height"], current: h) { item.height = v; frame.height = v }
                    if let o = opacity { item.opacity = o; frame.opacity = o }
                    stage.fore.layers[l].images[i] = item
                }
            }
        case "chara":
            _ = updateCharaOnStage(id) { chara in
                setXY(&chara.x, &chara.y)
                if let v = KAGRuntimeVM.animatedValue(pm["width"], current: chara.width) { chara.width = v; frame.width = v }
                if let v = KAGRuntimeVM.animatedValue(pm["height"], current: chara.height) { chara.height = v; frame.height = v }
                if let o = opacity { chara.opacity = o; frame.opacity = o }
            }
        case "ptext":
            func update(_ list: inout [PTextState]) {
                for i in list.indices where list[i].id == id {
                    var item = list[i]
                    setXY(&item.x, &item.y)
                    if let o = opacity { item.opacity = o; frame.opacity = o }
                    list[i] = item
                }
            }
            for l in stage.fore.layers.indices { update(&stage.fore.layers[l].ptexts) }
            for m in stage.fore.messages.indices { update(&stage.fore.messages[m].ptexts) }
            update(&stage.fix.ptexts)
        case "button":
            func update(_ list: inout [ButtonState]) {
                for i in list.indices where list[i].id == id {
                    var item = list[i]
                    setXY(&item.x, &item.y)
                    let s = item.size
                    if let v = KAGRuntimeVM.animatedValue(pm["width"], current: s.width) { item.width = v; frame.width = v }
                    if let v = KAGRuntimeVM.animatedValue(pm["height"], current: s.height) { item.height = v; frame.height = v }
                    list[i] = item
                }
            }
            update(&stage.free.buttons)
            update(&stage.fix.buttons)
            if let o = opacity { frame.opacity = o }
        case "layer":
            if let l = stage.fore.layerIndex(id) {
                var layer = stage.fore.layers[l]
                setXY(&layer.offsetX, &layer.offsetY)
                if let o = opacity { layer.opacity = o; frame.opacity = o }
                stage.fore.layers[l] = layer
            }
        case "message":
            if let m = Int(id), stage.fore.messages.indices.contains(m) {
                var rect = stage.fore.messages[m].rect
                setXY(&rect.x, &rect.y)
                stage.fore.messages[m].rect = rect
                if let o = opacity { frame.opacity = o }
            }
        default:
            break
        }
        return frame
    }

    func tagAnim(_ pm: KAGParams) {
        let nodes = animationNodes(pm)
        guard !nodes.isEmpty else { return }
        let targets = nodes.map { AnimationTarget(node: $0, to: applyAnimation($0, pm)) }
        idCounter += 1
        let request = AnimationRequest(id: idCounter, targets: targets, duration: effectTime(pm.string("time"), default: 2000),
                                       easing: pm.string("effect", default: "swing"))
        runningAnimations += 1
        emit(.animate(request)) { [weak self] in
            self?.animationFinished()
        }
    }

    func animationFinished() {
        runningAnimations = max(0, runningAnimations - 1)
        if runningAnimations == 0 && waitingForAnimations {
            waitingForAnimations = false
            let resume = animationResume
            animationResume = nil
            resume?()
        }
    }

    func tagFrame(_ pm: KAGParams) {
        guard let name = currentKeyframe else {
            log(.warning, "\(location()): [frame] outside of [keyframe]")
            return
        }
        let percentRaw = pm.string("p", default: "0%").replacingOccurrences(of: "%", with: "")
        var properties = pm.dictionary
        properties["p"] = nil
        properties["_tag"] = nil
        keyframes[name, default: []].append(KeyframeFrame(percent: (JSNumber.parseFloat(percentRaw) ?? 0) / 100, properties: properties))
    }

    func tagKanim(_ pm: KAGParams) {
        let nodes = animationNodes(pm)
        let keyframe = pm.string("keyframe")
        guard !nodes.isEmpty, let frames = keyframes[keyframe] else {
            log(.warning, "\(location()): [kanim] keyframe '\(keyframe)' or target not found")
            return
        }
        let countRaw = pm.string("count", default: "1")
        let count = countRaw == "infinite" ? 0 : (Int(countRaw) ?? 1)
        idCounter += 1
        let request = KeyframeAnimationRequest(
            id: idCounter, nodes: nodes, frames: frames.sorted { $0.percent < $1.percent },
            duration: effectTime(pm.string("time"), default: 1000), count: count,
            delay: number(pm, ["delay"]) ?? 0, direction: pm.string("direction", default: "normal"),
            easing: pm.string("easing", default: "linear"))
        if count == 0 {
            emit(.keyframe(request))
        } else {
            runningAnimations += 1
            emit(.keyframe(request)) { [weak self] in
                self?.animationFinished()
            }
        }
    }

    // MARK: Audio

    func volume(_ raw: String, master: Double, configured: Int) -> Double {
        let tagVolume = JSNumber.parseFloat(raw) ?? 100
        return max(0, min(1, tagVolume / 100 * master / 100 * Double(configured) / 100))
    }

    func tagPlayBGM(_ pm: KAGParams, fadeIn: Double, crossfade: Double? = nil) {
        let storage = pm.string("storage")
        guard let entry = assets.resolve(storage: storage, folder: "bgm") else {
            log(.warning, "\(location()): BGM '\(storage)' not found")
            return
        }
        let loop = pm.string("loop", default: "true") == "true"
        audio.currentBGM = storage
        audio.currentBGMVolume = pm.string("volume")
        audio.currentBGMLoop = loop
        engine.setStat("current_bgm", storage)
        guard audio.playBGM else { return }
        let request = AudioRequest(key: entry.key, storage: storage, loop: loop,
                                   volume: volume(pm.string("volume"), master: audio.bgmVolume, configured: config.defaultBgmVolume),
                                   fadeIn: fadeIn, buffer: "0")
        if let duration = crossfade {
            playAudio(.crossfadeBGM(request, duration: duration))
        } else {
            playAudio(.playBGM(request))
        }
    }

    func tagPlaySE(_ pm: KAGParams, fadeIn: Double) {
        let loop = pm.string("loop", default: "false") == "true"
        if isSkipping && !loop { return }
        let storage = pm.string("storage")
        guard let entry = assets.resolve(storage: storage, folder: "sound") else {
            log(.warning, "\(location()): sound '\(storage)' not found")
            return
        }
        let buffer = pm.string("buf", default: "0")
        if loop { audio.loopingSE[buffer] = storage }
        guard audio.playSE else { return }
        if pm.string("clear", default: "false") == "true" {
            playAudio(.stopSE(buffer: nil, fadeOut: 0))
        }
        playAudio(.playSE(AudioRequest(key: entry.key, storage: storage, loop: loop,
                                       volume: volume(pm.string("volume"), master: audio.seVolume, configured: config.defaultSeVolume),
                                       fadeIn: fadeIn, buffer: buffer)))
    }

    func tagBGMOpt(_ pm: KAGParams) {
        if let v = pm.nonEmpty("volume").flatMap(JSNumber.parseFloat) {
            audio.bgmVolume = v
            engine.execute("sf._system_config_bgm_volume = \(v)")
            let current = volume(audio.currentBGMVolume, master: v, configured: config.defaultBgmVolume)
            playAudio(.setBGMVolume(current, duration: effectTime(pm.string("time"), default: 0)))
        }
        if let v = pm.nonEmpty("effect") { audio.playBGM = v != "false" }
    }

    func tagSEOpt(_ pm: KAGParams) {
        if let v = pm.nonEmpty("volume").flatMap(JSNumber.parseFloat) {
            audio.seVolume = v
            engine.execute("sf._system_config_se_volume = \(v)")
            playAudio(.setSEVolume(volume("100", master: v, configured: config.defaultSeVolume), buffer: pm.nonEmpty("buf"), duration: 0))
        }
        if let v = pm.nonEmpty("effect") { audio.playSE = v != "false" }
    }

    func tagMovie(_ pm: KAGParams) {
        let storage = pm.string("storage")
        guard let entry = assets.resolve(storage: storage, folder: "video") else {
            log(.warning, "\(location()): movie '\(storage)' not found")
            return
        }
        let request = MovieRequest(key: entry.key, storage: storage, skippable: pm.string("skip", default: "false") == "true",
                                   volume: (JSNumber.parseFloat(pm.string("volume", default: "100")) ?? 100) / 100 * Double(config.defaultMovieVolume) / 100,
                                   muted: pm.string("mute", default: "false") == "true")
        let done = beginAsync(.movie)
        requestUI(.movie(request)) { _ in done() }
    }

    // MARK: Player API

    /// `true` when `button_ex disable` evaluates truthy.
    public func isButtonDisabled(id: String) -> Bool {
        guard let button = stage.button(id: id), !button.disableExp.isEmpty else { return false }
        return engine.truthy(button.disableExp)
    }

    /// Long-press / hover state of a button: shows the `button_ex` tip and enter image.
    public func setButtonHighlighted(id: String?, highlighted: Bool) {
        if highlighted, let id = id, let button = stage.button(id: id) {
            engine.execute("tf._button_ex_tip = true")
            if !button.enterse.isEmpty {
                startTag("playse", KAGParams([("storage", button.enterse), ("stop", "true")]))
            }
            if button.tip != nil, !isButtonDisabled(id: id) {
                stage.activeTipButton = id
                emit(.tooltip(buttonID: id))
            }
        } else {
            engine.execute("tf._button_ex_tip = false")
            if let id = id, let button = stage.button(id: id), !button.leavese.isEmpty {
                startTag("playse", KAGParams([("storage", button.leavese), ("stop", "true")]))
            }
            if stage.activeTipButton != nil {
                stage.activeTipButton = nil
                emit(.tooltip(buttonID: nil))
            }
        }
    }

    /// Port of the `[button]` / `[glink]` click handler.
    public func clickButton(id: String) {
        guard let button = stage.button(id: id) else { return }
        if isButtonDisabled(id: id) { return }
        if stage.activeTipButton != nil {
            stage.activeTipButton = nil
            emit(.tooltip(buttonID: nil))
        }
        if button.clicked && !button.fix { return }
        if !isStrongStop && !button.fix { return }
        if button.fix && !isStrongStop && !(waitState == .click || waitState == .text || waitState == .none) { return }
        if !button.fix, let index = stage.free.buttons.firstIndex(where: { $0.id == id }) {
            stage.free.buttons[index].clicked = true
        }
        if !button.exp.isEmpty {
            let preexp: JSValue? = button.preexpValue.isEmpty ? nil : engine.parseJSON(button.preexpValue).atIndex(0)
            engine.evaluate(button.exp, preexp: preexp)
        }
        if button.savesnap {
            snapForSave = makeSnapshot()
        }
        if !button.role.isEmpty {
            isSkipping = false
            if button.role != "auto" { stopAuto() }
            if ["save", "menu", "quicksave", "sleepgame"].contains(button.role) && (waitState == .text || waitState == .timer) {
                return
            }
            switch button.role {
            case "save": requestUI(.showSave) { _ in }
            case "load": requestUI(.showLoad) { _ in }
            case "window": setMessageWindowHiddenByUser(true)
            case "title": requestUI(.backToTitle) { _ in }
            case "menu": requestUI(.showMenu) { _ in }
            case "skip": startSkip()
            case "backlog": requestUI(.showBacklog) { _ in }
            case "quicksave":
                onAutoSave?(makeSnapshot())
                requestUI(.quickSaveDone) { _ in }
            case "quickload": tagAutoload()
            case "auto":
                if isAuto { stopAuto() } else { startAuto() }
            case "sleepgame":
                guard sleepSnapshot == nil else { return }
                var pm = KAGParams([("next", "false")])
                if let storage = button.storage { pm["storage"] = storage }
                if let target = button.target { pm["target"] = target }
                tagSleepgame(pm)
                run()
            default:
                break
            }
            if !button.clickse.isEmpty {
                startTag("playse", KAGParams([("storage", button.clickse), ("stop", "true")]))
            }
            onStateChange?()
            return
        }
        if !button.clickse.isEmpty {
            startTag("playse", KAGParams([("storage", button.clickse), ("stop", "true")]))
        }
        if button.clearMessages {
            tagCM()
        }
        if button.fix {
            if callStack.isEmpty {
                let autoNext = isStrongStop ? "stop" : button.autoNext
                var pm = KAGParams([("auto_next", autoNext)])
                if let storage = button.storage { pm["storage"] = storage }
                if let target = button.target { pm["target"] = target }
                if waitState == .click { waitState = .none }
                startTag("call", pm)
            } else {
                log(.info, "the 'fix' button does not respond while a call stack is pending")
                return
            }
        } else {
            jumpFromTag(target: button.target, storage: button.storage)
        }
        run()
    }

    public func clickClickable(id: String) {
        guard isStrongStop, let clickable = stage.free.clickables.first(where: { $0.id == id }) else { return }
        if !clickable.exp.isEmpty { engine.execute(clickable.exp) }
        if !clickable.clickse.isEmpty {
            startTag("playse", KAGParams([("storage", clickable.clickse), ("stop", "true")]))
        }
        jumpFromTag(target: clickable.target, storage: clickable.storage)
        run()
    }

    public func clickLink(id: String) {
        guard isStrongStop, let link = stage.free.links.first(where: { $0.id == id }) else { return }
        if !link.exp.isEmpty { engine.execute(link.exp) }
        if !link.clickse.isEmpty {
            startTag("playse", KAGParams([("storage", link.clickse), ("stop", "true")]))
        }
        jumpFromTag(target: link.target, storage: link.storage)
        run()
    }

    /// Value typed in the native input bar for an `[edit]` box (applied on `[commit]`).
    public func updateEdit(id: String, text: String) {
        guard let index = stage.free.edits.firstIndex(where: { $0.id == id }) else { return }
        let limit = stage.free.edits[index].maxChars
        stage.free.edits[index].value = limit > 0 ? String(text.prefix(limit)) : text
        emit(.freeLayer)
    }

    /// Asks the host to present the native input bar for an `[edit]` box.
    public func beginEditing(id: String) {
        guard let edit = stage.free.edits.first(where: { $0.id == id }) else { return }
        requestUI(.edit(edit)) { [weak self] response in
            if case .text(let text) = response {
                self?.updateEdit(id: id, text: text)
            }
        }
    }

    /// The renderer reports typing completion, movie end, etc. through the driver
    /// completions; this resets audio state when the host stops playback externally.
    public func notifyBGMStopped() {
        audio.currentBGM = ""
        engine.setStat("current_bgm", "")
    }

    /// Image used for save thumbnails when `[save_img]` set one.
    public var saveImageOverrideKey: String? { saveImageKey }

    /// Snapshot captured by `[savesnap]` / `savesnap=true` buttons, if any.
    public var pendingSaveSnapshot: GameSnapshot? { snapForSave }
}
#endif
