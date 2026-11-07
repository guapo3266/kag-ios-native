#if canImport(JavaScriptCore)
import Foundation
import JavaScriptCore

extension KAGRuntimeVM {
    /// Tags whose backlog text joins the previous entry (`log_join: "true"`).
    static let logJoinTags: Set<String> = [
        "emb", "if", "elsif", "else", "endif", "macro", "endmacro", "r", "font", "delay", "resetdelay",
        "resetfont", "ruby", "graph", "nowait", "endnowait", "deffont",
    ]

    /// Required parameters (`vital`) checked before a tag starts.
    static let vitalParams: [String: [String]] = [
        "eval": ["exp"], "emb": ["exp"], "if": ["exp"], "elsif": ["exp"], "macro": ["name"],
        "erasemacro": ["name"], "title": ["name"], "edit": ["name"], "preload": ["storage"],
        "chara_new": ["name", "storage"], "chara_show": ["name"], "chara_hide": ["name"], "chara_mod": ["name"],
        "chara_move": ["name"], "chara_delete": ["name"], "chara_face": ["name", "face", "storage"],
        "chara_layer": ["name", "part", "id", "storage"], "chara_layer_mod": ["name", "part"],
        "chara_part": ["name"], "chara_part_reset": ["name"], "button_ex": ["name"], "loadjs": ["storage"],
        "plugin": ["name"], "playbgm": ["storage"], "fadeinbgm": ["storage"], "xchgbgm": ["storage"],
        "playse": ["storage"], "fadeinse": ["storage"], "movie": ["storage"], "pushlog": ["text"],
        "keyframe": ["name"], "kanim": ["keyframe"], "layermode_movie": ["video"], "bgmovie": ["storage"],
    ]

    /// Desktop-only or DOM-only tags accepted as safe no-ops.
    static let noOpTags: Set<String> = [
        "loadcss", "apply_local_patch", "check_web_patch", "screen_full", "cursor", "sysview", "config_record_label",
        "key_event", "clear_key_event", "glyph", "style", "ruby", "graph", "camera", "reset_camera", "wait_camera",
        "filter", "free_filter", "fuki_start", "fuki_stop", "fuki_chara", "voconfig", "vostart", "vostop", "speak_on",
        "speak_off", "wb", "wait_bgmovie", "layermode_movie", "vchat_in", "vchat_config", "vchat_chara", "bgcamera",
        "stop_bgcamera", "qr_config", "qr_define", "_s", "3d_init", "3d_model_new", "obj_model_new", "3d_sphere_new",
        "3d_sprite_new", "3d_box_new", "3d_image_new", "3d_event", "3d_event_delete", "3d_event_start",
        "3d_event_stop", "3d_show", "3d_hide", "3d_hide_all", "3d_delete", "3d_delete_all", "3d_canvas_show",
        "3d_canvas_hide", "3d_close", "3d_camera", "3d_motion", "3d_anim", "3d_anim_stop", "3d_scene", "3d_debug",
        "3d_debug_camera", "3d_gyro", "3d_gyro_stop",
    ]

    static let handledTags: Set<String> = [
        "text", "label", "chara_ptext", "s", "l", "p", "r", "er", "cm", "ct", "jump", "call", "return",
        "if", "elsif", "else", "endif", "eval", "iscript", "endscript", "emb", "macro", "endmacro", "erasemacro",
        "clearvar", "clearsysvar", "clearstack", "wait", "wait_cancel", "wt", "wa", "wq", "wbgm", "wse",
        "trace", "title", "close", "plugin", "loadjs", "html", "endhtml", "ignore", "endignore", "preload",
        "nolog", "endnolog", "pushlog", "start_keyconfig", "stop_keyconfig", "sleepgame", "awakegame",
        "breakgame", "savesnap", "autosave", "autoload", "save_img", "showsave", "showload", "showlog",
        "showmenu", "showmenubutton", "hidemenubutton", "skipstart", "skipstop", "cancelskip", "autostart",
        "autostop", "autoconfig", "web", "dialog", "dialog_opt", "hidemessage", "locate",
        "font", "resetfont", "deffont", "delay", "resetdelay", "configdelay", "nowait", "endnowait",
        "current", "position", "layopt", "image", "freeimage", "free", "bg", "backlay", "trans", "ptext", "mtext",
        "layermode", "free_layermode", "quake", "mask", "mask_off", "bgmovie", "stop_bgmovie",
        "chara_config", "chara_new", "chara_show", "chara_hide", "chara_hide_all", "chara_delete", "chara_mod",
        "chara_move", "chara_face", "chara_layer", "chara_layer_mod", "chara_part", "chara_part_reset",
        "button", "glink", "clickable", "link", "endlink", "edit", "commit", "clearfix", "button_ex",
        "button_ex_restore", "anim", "stopanim", "keyframe", "frame", "endkeyframe", "kanim", "stop_kanim",
        "playbgm", "stopbgm", "fadeinbgm", "fadeoutbgm", "xchgbgm", "playse", "stopse",
        "fadeinse", "fadeoutse", "bgmopt", "seopt", "movie", "bg2", "freelayer",
    ]

    static let builtinTags: Set<String> = handledTags.union(noOpTags)

    // MARK: Dispatch

    func execute(_ name: String, _ pm: KAGParams) {
        switch name {
        // Flow & stack
        case "text": tagText(pm)
        case "label": recordLabel(pm.string("label_name"))
        case "chara_ptext": tagCharaPtext(pm)
        case "s": tagS()
        case "l": tagL()
        case "p": tagP()
        case "r": tagR()
        case "er": tagER()
        case "cm": tagCM()
        case "ct": tagCT()
        case "jump": jumpFromTag(target: pm.nonEmpty("target"), storage: pm.nonEmpty("storage"))
        case "call": tagCall(pm)
        case "return": tagReturn()
        case "if": tagIf(pm)
        case "elsif": tagElsif(pm)
        case "else": tagElse(pm)
        case "endif": if !ifStack.isEmpty { ifStack.removeLast() }
        case "eval": engine.execute(pm.string("exp"))
        case "iscript":
            isScript = true
            scriptBuffer = ""
        case "endscript": tagEndscript(pm)
        case "emb": tagEmb(pm)
        case "macro": tagMacro(pm)
        case "endmacro": tagEndmacro()
        case "erasemacro": macros[pm.string("name")] = nil
        case "clearvar": tagClearvar(pm)
        case "clearsysvar": engine.clearSystemVariables()
        case "clearstack": tagClearstack(pm)
        case "wait": tagWait(pm)
        case "wait_cancel": waitCancel?()
        case "wt": tagWT()
        case "wa": tagWA()
        case "wq": tagWQ()
        case "wbgm": tagWaitAudio(.waitBGM, active: !audio.currentBGM.isEmpty && !audio.currentBGMLoop)
        case "wse": tagWaitAudio(.waitSE(buffer: pm.string("buf", default: "0")), active: true)
        case "trace": log(.info, "trace: " + (engine.string(engine.evaluate(pm.string("exp"))) ?? "undefined"))
        case "title": tagTitle(pm)
        case "close": tagClose(pm)
        case "plugin": tagPlugin(pm)
        case "loadjs": tagLoadJS(pm)
        case "html":
            isHTML = true
            htmlBuffer = ""
        case "endhtml":
            isHTML = false
            if !htmlBuffer.isEmpty {
                log(.warning, "\(location()): [html] content is not supported natively and was skipped")
            }
            htmlBuffer = ""
        case "ignore": tagIgnore(pm)
        case "endignore": break
        case "preload": tagPreload(pm)
        case "nolog": logWrite = false
        case "endnolog": logWrite = true
        case "pushlog": pushBackLog(speaker: nil, text: pm.string("text"), type: pm.string("join", default: "false") == "true" ? "join" : "add")
        case "start_keyconfig": keyConfigEnabled = true
        case "stop_keyconfig": keyConfigEnabled = false
        case "sleepgame": tagSleepgame(pm)
        case "awakegame": tagAwakegame(pm)
        case "breakgame": sleepSnapshot = nil
        case "savesnap": snapForSave = makeSnapshot(title: pm.nonEmpty("title"))
        case "autosave": onAutoSave?(makeSnapshot(title: pm.nonEmpty("title")))
        case "autoload": tagAutoload()
        case "save_img": saveImageKey = pm.nonEmpty("storage").flatMap { resolveImage($0, folder: "image")?.key }
        case "showsave": requestUI(.showSave) { _ in }
        case "showload": requestUI(.showLoad) { _ in }
        case "showlog": requestUI(.showBacklog) { _ in }
        case "showmenu": requestUI(.showMenu) { _ in }
        case "showmenubutton":
            stage.menuButtonVisible = true
            emit(.fixLayer)
        case "hidemenubutton":
            stage.menuButtonVisible = false
            emit(.fixLayer)
        case "skipstart": startSkip()
        case "skipstop", "cancelskip": stopSkip()
        case "autostart": startAuto()
        case "autostop": stopAuto()
        case "autoconfig": tagAutoconfig(pm)
        case "web": requestUI(.openURL(pm.string("url"))) { _ in }
        case "dialog": tagDialog(pm)
        case "dialog_opt": tagDialogOpt(pm)
        case "hidemessage":
            setMessagesHidden(true)
            waitState = .click
        case "locate":
            if let x = pm.nonEmpty("x").flatMap(JSNumber.parseFloat) { locateX = x }
            if let y = pm.nonEmpty("y").flatMap(JSNumber.parseFloat) { locateY = y }
        // Message typography
        case "font": tagFont(pm)
        case "resetfont": resetFont()
        case "deffont": tagDeffont(pm)
        case "delay": chSpeed = pm.string("speed")
        case "resetdelay": chSpeed = ""
        case "configdelay": tagConfigdelay(pm)
        case "nowait":
            isNowait = true
            engine.setStat("is_nowait", true)
        case "endnowait":
            isNowait = false
            engine.setStat("is_nowait", false)
        case "current": tagCurrent(pm)
        case "position": tagPosition(pm)
        default:
            executeStageTag(name, pm)
        }
    }

    // MARK: Text

    func tagText(_ pm: KAGParams) {
        let value = pm.string("val")
        if isScript {
            scriptBuffer += value + "\n"
            return
        }
        if isHTML {
            htmlBuffer += value
            return
        }
        showMessage(value, backlog: pm.string("backlog", default: "add"))
    }

    func currentFont() -> FontStyle {
        let font = engine.fontObject("font")
        let defaults = engine.fontObject("default_font")
        func value(_ key: String) -> String {
            if let v = font[key], !v.isEmpty { return v }
            return defaults[key] ?? ""
        }
        let size = JSNumber.parseFloat(value("size")) ?? Double(config.defaultFontSize)
        let color = KAGColor.parse(value("color")) ?? KAGColor.parse(config.defaultChColor) ?? .white
        let boldRaw = value("bold")
        let italicRaw = value("italic")
        let shadowRaw = value("shadow")
        let edgeRaw = value("edge")
        return FontStyle(size: size, color: color, bold: boldRaw == "bold" || boldRaw == "true",
                         italic: italicRaw == "italic" || italicRaw == "true", face: value("face"),
                         shadow: shadowRaw.isEmpty ? nil : KAGColor.parse(shadowRaw),
                         edge: edgeRaw.isEmpty ? nil : KAGColor.parse(edgeRaw))
    }

    func messageSpeed() -> Double {
        if !chSpeed.isEmpty, let v = JSNumber.parseFloat(chSpeed) { return v }
        if let configured = engine.configValue("chSpeed"), let v = JSNumber.parseFloat(configured) { return v }
        return Double(config.chSpeed)
    }

    func showMessage(_ text: String, backlog requested: String) {
        currentMessageStr = text
        engine.setStat("current_message_str", text)
        var type = requested
        if logJoin {
            type = "join"
        }
        let speaker = currentSpeakerName()
        if !speaker.isEmpty && (type != "join" || fCharaPtext) {
            pushBackLog(speaker: speaker, text: text, type: "add")
            if fCharaPtext {
                fCharaPtext = false
                logJoin = true
            }
        } else {
            pushBackLog(speaker: speaker.isEmpty ? nil : speaker, text: text, type: type)
        }

        let page = stage.currentPage
        let index = stage.currentMessage
        let font = currentFont()
        var from = 0
        var to = 0
        let overflow = stage.page(page).messages.indices.contains(index) && messageOverflows(stage.page(page).messages[index])
        stage.withPage(page) { p in
            guard p.messages.indices.contains(index) else { return }
            if overflow && config.bool("defaultAutoReturn", default: true) {
                p.messages[index].runs.removeAll()
                p.messages[index].revealed = 0
            }
            from = p.messages[index].characterCount
            appendRun(&p.messages[index], text: text, font: font)
            to = p.messages[index].characterCount
        }
        if page != "fore" {
            return
        }
        let speed = messageSpeed()
        if isNowait || isSkipping || speed < 3 || to <= from {
            stage.fore.messages[index].revealed = to
            emit(.messageText(index: index))
            return
        }
        let done = beginAsync(.text)
        emit(.typeText(index: index, from: from, to: to, msPerChar: speed)) { [weak self] in
            guard let self = self else { return }
            if self.stage.fore.messages.indices.contains(index) {
                self.stage.fore.messages[index].revealed = self.stage.fore.messages[index].characterCount
            }
            done()
        }
    }

    func appendRun(_ message: inout MessageLayerState, text: String, font: FontStyle) {
        let link = activeLink?.id
        if var last = message.runs.last, last.font == font, last.linkID == link, !last.isLineBreak, text != "\n" {
            last.text += text
            message.runs[message.runs.count - 1] = last
        } else {
            message.runs.append(TextRun(text: text, font: font, linkID: link))
        }
    }

    /// Approximation of Tyrano's auto page clear (`inner height > 80% of the window`).
    func messageOverflows(_ message: MessageLayerState) -> Bool {
        guard !message.runs.isEmpty else { return false }
        let width = max(1, message.rect.width - message.marginLeft - message.marginRight)
        var lines = 1
        var x = 0.0
        var maxSize = Double(config.defaultFontSize)
        for run in message.runs {
            maxSize = max(maxSize, run.font.size)
            for ch in run.text {
                if ch == "\n" {
                    lines += 1
                    x = 0
                    continue
                }
                let w = (ch.isASCII ? run.font.size * 0.55 : run.font.size) + message.pitch
                if x + w > width {
                    lines += 1
                    x = w
                } else {
                    x += w
                }
            }
        }
        let lineHeight = maxSize + message.lineSpacing
        return Double(lines) * lineHeight > message.rect.height * 0.8
    }

    func pushBackLog(speaker: String?, text: String, type: String) {
        guard logWrite, config.maxBackLogNum >= 1 else { return }
        var kind = type
        if logClear {
            kind = "add"
            logClear = false
        }
        if kind == "join" {
            backlog.join(text)
        } else {
            backlog.append(speaker: speaker, text: text)
        }
        if let last = backlog.last {
            currentSaveStr = (last.speaker.map { $0 + "：" } ?? "") + last.text
            engine.setStat("current_save_str", currentSaveStr)
        }
        engine.mirrorBacklog(backlog.entries.map { ($0.speaker.map { $0 + "：" } ?? "") + $0.text })
    }

    func currentSpeakerName() -> String {
        let target = charaConfig.ptext
        guard !target.isEmpty else { return "" }
        return findPtexts(named: target).first?.text ?? ""
    }

    func findPtexts(named name: String) -> [PTextState] {
        var result: [PTextState] = []
        for layer in stage.fore.layers { result += layer.ptexts.filter { $0.names.contains(name) } }
        for message in stage.fore.messages { result += message.ptexts.filter { $0.names.contains(name) } }
        result += stage.fix.ptexts.filter { $0.names.contains(name) }
        return result
    }

    func setNamePtext(_ text: String, color: String) {
        let target = charaConfig.ptext
        guard !target.isEmpty else { return }
        let colorValue = KAGColor.parse(color)
        var touched = Set<String>()
        func update(_ list: inout [PTextState]) {
            for i in list.indices where list[i].names.contains(target) {
                list[i].text = text
                if let c = colorValue { list[i].font.color = c }
                touched.insert(list[i].layer)
            }
        }
        for i in stage.fore.layers.indices { update(&stage.fore.layers[i].ptexts) }
        for i in stage.fore.messages.indices { update(&stage.fore.messages[i].ptexts) }
        update(&stage.fix.ptexts)
        for layer in touched {
            if layer == "fix" {
                emit(.fixLayer)
            } else if let idx = messageIndex(layer) {
                emit(.message(index: idx))
            } else {
                emit(.layer(name: layer, duration: 0))
            }
        }
    }

    func tagCharaPtext(_ pm: KAGParams) {
        var name = pm.string("name")
        let face = pm.string("face")
        if name.isEmpty {
            setNamePtext("", color: "")
        } else {
            if let mapped = jcharas[name] { name = mapped }
            if let def = charas[name] {
                setNamePtext(def.jname.isEmpty ? def.name : def.jname, color: def.color)
                if !face.isEmpty, charaConfig.talkAnim != "none", isCharaOnStage(name) {
                    startTag("chara_mod", KAGParams([("name", name), ("face", face), ("time", "0")]))
                }
            } else {
                setNamePtext(name, color: "")
            }
        }
        fCharaPtext = true
    }

    func tagS() {
        isStrongStop = true
        if pendingTranslateResume, let origin = translateResumeOrigin, origin.0 == currentScenario, currentIndex - origin.1 <= 4 {
            // TyranoTranslate's main.js releases the [s] that follows [loadjs] once its
            // dictionary is loaded (`is_strong_stop = false; nextOrder()`).
            pendingTranslateResume = false
            translateResumeOrigin = nil
            isStrongStop = false
        }
    }

    func tagL() {
        showGlyph()
        if isSkipping { return }
        waitState = .click
        if isAuto { scheduleAutoAdvance() }
    }

    func tagP() {
        flagRefPage = true
        tagL()
    }

    func tagR() {
        let page = stage.currentPage
        let index = stage.currentMessage
        let font = currentFont()
        stage.withPage(page) { p in
            guard p.messages.indices.contains(index) else { return }
            appendRun(&p.messages[index], text: "\n", font: font)
            p.messages[index].revealed = p.messages[index].characterCount
        }
        if page == "fore" { emit(.messageText(index: index)) }
    }

    func clearMessageText(_ index: Int, page: String) {
        stage.withPage(page) { p in
            guard p.messages.indices.contains(index) else { return }
            p.messages[index].runs.removeAll()
            p.messages[index].revealed = 0
            p.messages[index].showGlyph = false
        }
        if page == "fore" { emit(.messageText(index: index)) }
    }

    func clearFreeLayer() {
        stage.free = FreeLayerState()
        activeLink = nil
        emit(.freeLayer)
    }

    func tagER() {
        hideGlyph()
        clearMessageText(stage.currentMessage, page: stage.currentPage)
        resetFont()
    }

    func tagCM() {
        hideGlyph()
        for i in stage.fore.messages.indices { clearMessageText(i, page: "fore") }
        logClear = true
        clearFreeLayer()
        resetFont()
    }

    func tagCT() {
        hideGlyph()
        for i in stage.fore.messages.indices { clearMessageText(i, page: "fore") }
        clearFreeLayer()
        stage.currentMessage = 0
        stage.currentPage = "fore"
        engine.setStat("current_layer", "message0")
        resetFont()
    }

    func tagEmb(_ pm: KAGParams) {
        let value = engine.evaluate(pm.string("exp"))
        let text = value.isNull ? "null" : (engine.string(value) ?? "undefined")
        startTag("text", KAGParams([("val", text), ("backlog", "join")]))
    }

    // MARK: Flow

    /// Jumps from tags / buttons also release a pending click wait (Tyrano calls nextOrder).
    func jumpFromTag(target: String?, storage: String?) {
        if waitState == .click || waitState == .plugin { waitState = .none }
        jumpToLabel(target, storage: storage)
    }

    func tagCall(_ pm: KAGParams) {
        let target = pm.nonEmpty("target")
        let storage = pm.nonEmpty("storage")
        callStack.append(CallFrame(index: currentIndex, storage: currentScenario, autoNext: pm.string("auto_next", default: "yes")))
        if waitState == .click || waitState == .plugin { waitState = .none }
        if target == nil, let storage = storage {
            jumpToIndex(-1, storage: storage)
        } else {
            jumpToLabel(target, storage: storage)
        }
    }

    func tagReturn() {
        guard let frame = callStack.popLast() else {
            log(.error, "\(location()): [return] without a matching [call]")
            return
        }
        jumpToIndex(frame.index, storage: frame.storage, autoNext: frame.autoNext)
    }

    func tagIf(_ pm: KAGParams) {
        let deep = Int(pm.string("deep_if")) ?? 0
        if engine.truthy(pm.string("exp")) {
            ifStack.append(IfFrame(bool: true, deep: deep))
        } else {
            ifStack.append(IfFrame(bool: false, deep: deep))
            skipToBranch(["else", "elsif", "endif"])
        }
    }

    func tagElsif(_ pm: KAGParams) {
        let deep = Int(pm.string("deep_if")) ?? 0
        if let root = ifStack.last, !root.bool, engine.truthy(pm.string("exp")) {
            ifStack[ifStack.count - 1] = IfFrame(bool: true, deep: deep)
        } else {
            skipToBranch(["else", "elsif", "endif"])
        }
    }

    func tagElse(_ pm: KAGParams) {
        let deep = Int(pm.string("deep_if")) ?? 0
        if let root = ifStack.last, !root.bool {
            ifStack[ifStack.count - 1] = IfFrame(bool: true, deep: deep)
        } else {
            skipToBranch(["endif"])
        }
    }

    /// `nextOrderWithTag`: skips instructions until one of `targets` at the same `[if]` depth.
    func skipToBranch(_ targets: Set<String>) {
        while true {
            currentIndex += 1
            guard currentIndex < tags.count else {
                log(.error, "\(location()): missing \(targets.sorted().joined(separator: "/")) (reached end of file)")
                currentIndex = tags.count - 1
                return
            }
            let tag = tags[currentIndex]
            guard targets.contains(tag.name) else { continue }
            if tag.name == "elsif" || tag.name == "else" || tag.name == "endif" {
                guard let root = ifStack.last, (Int(tag.pm.string("deep_if")) ?? -1) == root.deep else { continue }
            }
            var pm = tag.pm
            convertEntity(&pm)
            currentLine = tag.line
            startTag(tag.name, pm)
            return
        }
    }

    func tagEndscript(_ pm: KAGParams) {
        isScript = false
        let script = scriptBuffer
        scriptBuffer = ""
        engine.execute(script)
        if pm.string("stop", default: "false") != "false" {
            waitState = .plugin
        }
    }

    func tagMacro(_ pm: KAGParams) {
        macros[pm.string("name")] = MacroDefinition(storage: currentScenario, index: currentIndex)
        checkingMacro = true
        skipToBranch(["endmacro"])
    }

    func tagEndmacro() {
        if checkingMacro {
            checkingMacro = false
            return
        }
        guard let frame = macroStack.popLast() else {
            log(.warning, "\(location()): [endmacro] reached outside of a macro call")
            return
        }
        engine.setMacroParams(macroStack.last?.params)
        jumpToIndex(frame.index, storage: frame.storage, reload: true)
    }

    func tagClearvar(_ pm: KAGParams) {
        let exp = pm.string("exp")
        if exp.isEmpty {
            engine.clearAllVariables()
        } else {
            engine.execute("delete " + exp)
        }
    }

    func tagClearstack(_ pm: KAGParams) {
        switch pm.string("stack") {
        case "if": ifStack.removeAll()
        case "call": callStack.removeAll()
        case "macro": macroStack.removeAll()
        default:
            ifStack.removeAll()
            callStack.removeAll()
            macroStack.removeAll()
        }
    }

    func tagIgnore(_ pm: KAGParams) {
        guard engine.truthy(pm.string("exp")) else { return }
        while currentIndex + 1 < tags.count {
            currentIndex += 1
            if tags[currentIndex].name == "endignore" { return }
        }
    }

    // MARK: Waits

    func tagWait(_ pm: KAGParams) {
        let time = JSNumber.parseFloat(pm.string("time")) ?? 0
        if isSkipping || time <= 0 { return }
        let done = beginAsync(.timer)
        waitCancel = { [weak self] in
            self?.waitCancel = nil
            done()
        }
        schedule(time) { [weak self] in
            self?.waitCancel = nil
            done()
        }
    }

    func tagWT() {
        guard runningTransitions > 0 else { return }
        waitingForTransitions = true
        transitionResume = beginAsync(.transition)
    }

    func tagWA() {
        guard runningAnimations > 0 else { return }
        waitingForAnimations = true
        animationResume = beginAsync(.animation)
    }

    func tagWQ() {
        guard runningQuakes > 0 else { return }
        waitingForQuake = true
        quakeResume = beginAsync(.effect)
    }

    func tagWaitAudio(_ command: AudioCommand, active: Bool) {
        guard active, audioDriver != nil else { return }
        let done = beginAsync(.audio)
        playAudio(command, completion: done)
    }

    // MARK: System

    func tagTitle(_ pm: KAGParams) {
        let name = pm.string("name")
        guard !name.isEmpty else { return }
        title = name
        engine.setStat("title", name)
        requestUI(.titleChanged(name)) { _ in }
    }

    func tagClose(_ pm: KAGParams) {
        let ask = pm.string("ask", default: "true") == "true"
        let done = beginAsync(.dialog)
        requestUI(.close(ask: ask)) { [weak self] response in
            if case .confirmed(false) = response {
                done()
            } else {
                self?.halted = true
                done()
            }
        }
    }

    func tagPlugin(_ pm: KAGParams) {
        let name = pm.string("name")
        let storage = "../others/plugin/" + name + "/" + pm.string("storage", default: "init.ks")
        var callPM = pm
        callPM["storage"] = storage
        callPM["target"] = nil
        engine.setMacroParams(engine.makeObject(from: callPM))
        let normalized = AssetPath.normalize("scenario/" + storage)
        guard assets.rawEntry(forKey: normalized) != nil else {
            log(.warning, "plugin '\(name)' has no \(storage); continuing with the native implementation")
            return
        }
        startTag("call", callPM)
    }

    /// Plugin JavaScript implemented natively (never executed in JavaScriptCore).
    static let nativePluginScripts: [String] = [
        "translate/main.js", "plugin/button_ex/main.js", "plugin/saveload_ex/main.js", "plugin/backlog/backlog.js",
        "plugin/key_event/init.min.js", "plugin/key_event/function.js", "plugin/chat_story/chat_story.js",
        "plugin/message_edge/edge.js",
    ]

    func tagLoadJS(_ pm: KAGParams) {
        let storage = pm.string("storage")
        let key = AssetPath.normalize(storage)
        if key.hasSuffix("translate/main.js") {
            if activateTranslation() {
                pendingTranslateResume = true
                translateResumeOrigin = (currentScenario, currentIndex)
            }
            return
        }
        if KAGRuntimeVM.nativePluginScripts.contains(where: { key.hasSuffix($0) }) {
            log(.debug, "[loadjs] \(storage) is implemented natively")
            return
        }
        guard let source = assets.text(for: "others/" + storage) else {
            log(.warning, "[loadjs] \(storage) not found")
            return
        }
        engine.evaluateGlobal(source, sourceName: storage)
    }

    func tagPreload(_ pm: KAGParams) {
        let raw = pm.string("storage")
        let keys = raw.components(separatedBy: ",").compactMap { item -> String? in
            let trimmed = KAGText.trim(item)
            return trimmed.isEmpty ? nil : assets.entry(for: trimmed)?.key
        }
        if !keys.isEmpty { emit(.preload(keys: keys)) }
    }

    func tagSleepgame(_ pm: KAGParams) {
        sleepSnapshot = makeSnapshot()
        sleepNext = pm.string("next", default: "true") != "false"
        sleepTF = engine.tempVariablesJSON()
        jumpFromTag(target: pm.nonEmpty("target"), storage: pm.nonEmpty("storage"))
    }

    func tagAwakegame(_ pm: KAGParams) {
        guard let snapshot = sleepSnapshot else { return }
        sleepSnapshot = nil
        let snapMode = snapshot.runtime.resumeMode
        let mode = snapMode == "stop" ? "stop" : (sleepNext ? "yes" : "no")
        let keepVariables = pm.string("variable_over", default: "true") == "true"
        restore(snapshot, resumeMode: mode, keepGameVariables: keepVariables, tempVariablesJSON: sleepTF,
                runMakeScenario: pm.string("do_not_run_make_ks", default: "false") != "true",
                keepBGM: pm.string("bgm_over", default: "true") == "true")
        sleepTF = nil
    }

    func tagAutoload() {
        guard let snapshot = autoSaveProvider?() else {
            log(.warning, "[autoload] no auto-save data")
            return
        }
        restore(snapshot)
    }

    func tagAutoconfig(_ pm: KAGParams) {
        if let speed = pm.nonEmpty("speed") {
            engine.execute("sf._config_auto_speed = \(JSNumber.parseFloat(speed) ?? Double(config.autoSpeed))")
        }
        if let clickstop = pm.nonEmpty("clickstop") {
            autoClickStopOverride = clickstop == "true"
        }
    }

    func tagDialog(_ pm: KAGParams) {
        let type = pm.string("type", default: "alert")
        let request = DialogRequest(type: type, title: pm.string("title"), text: pm.string("text"),
                                    okLabel: pm.string("label_ok", default: "OK"),
                                    cancelLabel: pm.string("label_cancel", default: "Cancel"), style: dialogStyle)
        let done = beginAsync(.dialog)
        requestUI(.dialog(request)) { [weak self] response in
            guard let self = self else { return }
            var storage = pm.nonEmpty("storage")
            var target = pm.nonEmpty("target")
            switch response {
            case .confirmed(false):
                storage = pm.nonEmpty("storage_cancel")
                target = pm.nonEmpty("target_cancel")
            case .text(let text):
                self.engine.assign(pm.string("name", default: "tf.dialog_value"), string: text)
            default:
                break
            }
            if storage != nil || target != nil {
                self.jumpToLabel(target, storage: storage)
            }
            done()
        }
    }

    func tagDialogOpt(_ pm: KAGParams) {
        if let v = pm.nonEmpty("graphic") { dialogStyle.graphic = resolveImage(v, folder: "image")?.key ?? "" }
        if let v = pm.nonEmpty("okimg") { dialogStyle.okImage = resolveImage(v, folder: "image")?.key ?? "" }
        if let v = pm.nonEmpty("cancelimg") { dialogStyle.cancelImage = resolveImage(v, folder: "image")?.key ?? "" }
        if let v = pm.nonEmpty("title_color") { dialogStyle.titleColor = v }
        if let v = pm.nonEmpty("text_color") { dialogStyle.textColor = v }
        if let v = pm.nonEmpty("button_color") { dialogStyle.buttonColor = v }
        if let v = pm.nonEmpty("title_shadow") { dialogStyle.titleShadow = v }
        if let v = pm.nonEmpty("button_shadow") { dialogStyle.buttonShadow = v }
    }

    // MARK: Fonts

    func tagFont(_ pm: KAGParams) {
        var values: [String: String] = ["enable": "true"]
        if let v = pm.nonEmpty("size") { values["size"] = v }
        if let v = pm.nonEmpty("color") { values["color"] = JSScriptEngine.cssColor(v) }
        if let v = pm.nonEmpty("bold") { values["bold"] = v == "true" ? "bold" : "" }
        if let v = pm.nonEmpty("italic") { values["italic"] = v == "true" ? "italic" : "" }
        if let v = pm.nonEmpty("face") { values["face"] = v }
        if let v = pm.nonEmpty("edge") { values["edge"] = v == "none" ? "" : JSScriptEngine.cssColor(v) }
        if let v = pm.nonEmpty("shadow") { values["shadow"] = v == "none" ? "" : JSScriptEngine.cssColor(v) }
        if let v = pm.nonEmpty("effect") { values["effect"] = v }
        if let v = pm.nonEmpty("effect_speed") { values["effect_speed"] = v }
        engine.updateFont("font", values)
    }

    func resetFont() {
        var font = engine.fontObject("default_font")
        font["enable"] = "false"
        engine.setFontObject("font", font)
    }

    func tagDeffont(_ pm: KAGParams) {
        var values: [String: String] = [:]
        if let v = pm.nonEmpty("size") { values["size"] = v }
        if let v = pm.nonEmpty("color") { values["color"] = JSScriptEngine.cssColor(v) }
        if let v = pm.nonEmpty("bold") { values["bold"] = v == "true" ? "bold" : "" }
        if let v = pm.nonEmpty("italic") { values["italic"] = v == "true" ? "italic" : "" }
        if let v = pm.nonEmpty("face") { values["face"] = v }
        if let v = pm.nonEmpty("edge") { values["edge"] = v == "none" ? "" : JSScriptEngine.cssColor(v) }
        if let v = pm.nonEmpty("shadow") { values["shadow"] = v == "none" ? "" : JSScriptEngine.cssColor(v) }
        engine.updateFont("default_font", values)
    }

    func tagConfigdelay(_ pm: KAGParams) {
        guard let speed = pm.nonEmpty("speed") else { return }
        chSpeed = ""
        engine.setConfigValue("chSpeed", speed)
        engine.execute("sf._config_ch_speed = \(JSNumber.parseFloat(speed) ?? Double(config.chSpeed))")
    }

    // MARK: Message layers

    func messageIndex(_ layer: String) -> Int? {
        guard layer.hasPrefix("message") else { return nil }
        let rest = layer.dropFirst("message".count)
        if rest.isEmpty { return stage.currentMessage }
        return Int(rest)
    }

    func tagCurrent(_ pm: KAGParams) {
        if let layer = pm.nonEmpty("layer"), let index = messageIndex(layer), stage.fore.messages.indices.contains(index) {
            stage.currentMessage = index
            engine.setStat("current_layer", "message\(index)")
        }
        if let page = pm.nonEmpty("page") {
            stage.currentPage = page == "back" ? "back" : "fore"
            engine.setStat("current_page", stage.currentPage)
        }
    }

    func tagPosition(_ pm: KAGParams) {
        let index = pm.nonEmpty("layer").flatMap { messageIndex($0) } ?? stage.currentMessage
        let page = pm.string("page", default: "fore")
        var frameRef: ImageRef?? = nil
        if let frame = pm.nonEmpty("frame") {
            frameRef = .some(frame == "none" ? nil : resolveImage(frame, folder: "image"))
        }
        stage.withPage(page) { p in
            guard p.messages.indices.contains(index) else { return }
            var m = p.messages[index]
            if let v = pm.nonEmpty("left").flatMap(JSNumber.parseFloat) { m.rect.x = v }
            if let v = pm.nonEmpty("top").flatMap(JSNumber.parseFloat) { m.rect.y = v }
            if let v = pm.nonEmpty("width").flatMap(JSNumber.parseFloat) { m.rect.width = v }
            if let v = pm.nonEmpty("height").flatMap(JSNumber.parseFloat) { m.rect.height = v }
            if let v = pm.nonEmpty("marginl").flatMap(JSNumber.parseFloat) { m.marginLeft = v }
            if let v = pm.nonEmpty("margint").flatMap(JSNumber.parseFloat) { m.marginTop = v }
            if let v = pm.nonEmpty("marginr").flatMap(JSNumber.parseFloat) { m.marginRight = v }
            if let v = pm.nonEmpty("marginb").flatMap(JSNumber.parseFloat) { m.marginBottom = v }
            if let v = pm.nonEmpty("color"), let c = KAGColor.parse(v) { m.color = c }
            if let v = pm.nonEmpty("opacity") { m.opacity = KAGColor.opacity(fromKAG: v, default: m.opacity) }
            if let v = pm.nonEmpty("vertical") { m.vertical = v == "true" }
            if let v = pm.nonEmpty("visible") { m.visible = v == "true" }
            if let f = frameRef { m.frame = f }
            p.messages[index] = m
        }
        if page == "fore" { emit(.message(index: index)) }
    }

    func setMessagesHidden(_ hidden: Bool) {
        guard stage.messagesHidden != hidden else { return }
        stage.messagesHidden = hidden
        emit(.messagesHidden(hidden))
    }

    // MARK: Player API (message window, buttons, inputs)

    /// Two-finger tap: hides message layers and fix buttons without advancing.
    public func setMessageWindowHiddenByUser(_ hidden: Bool) {
        setMessagesHidden(hidden)
        onStateChange?()
    }
}
#endif
