#if canImport(JavaScriptCore)
import Foundation
import JavaScriptCore

/// Deterministic TyranoScript v5 / KAG3 interpreter.
///
/// The VM is a faithful port of `kag.tag.js` (`nextOrder`, `convertEntity`, `checkCond`,
/// `nextOrderWithLabel`, `nextOrderWithIndex`, macro/call/if stacks) written as a
/// non-recursive run loop. Rendering, audio and native overlays are delegated through
/// closures; when a driver is `nil` every effect completes immediately, which makes the VM
/// fully testable headless.
///
/// All methods must be called from one thread (the main thread in the app).
public final class KAGRuntimeVM {
    public struct Options {
        public var firstScenario: String
        /// Translation priority used when the TyranoTranslate plugin is loaded.
        public var translationLanguages: [String]
        /// Activate the translation dictionary even if the game never loads the plugin.
        public var forceTranslation: Bool
        /// For renderers that read the latest stage state, refresh each dirty layer only
        /// once per synchronous burst. Other drivers still receive every event by default.
        public var coalesceStageUpdates = false

        public init(firstScenario: String = "first.ks", translationLanguages: [String] = ["es-419", "en-US"], forceTranslation: Bool = false) {
            self.firstScenario = firstScenario
            self.translationLanguages = translationLanguages
            self.forceTranslation = forceTranslation
        }
    }

    struct MacroFrame {
        var index: Int
        var storage: String
        var params: JSValue
    }

    // MARK: Public state

    public let assets: AssetProvider
    public let config: TJSConfig
    public let engine: JSScriptEngine
    public let backlog: Backlog
    public let options: Options
    public internal(set) var stage: StageState

    public internal(set) var currentScenario = ""
    public internal(set) var currentIndex = -1
    public internal(set) var currentLine = 0
    public internal(set) var waitState: WaitState = .none
    public internal(set) var halted = false
    public internal(set) var isSkipping = false
    public internal(set) var isAuto = false
    public internal(set) var title = ""
    public internal(set) var currentMessageStr = ""
    public internal(set) var currentSaveStr = ""
    public internal(set) var dialogStyle = DialogStyle()
    public internal(set) var translator: ScenarioTranslator?
    public private(set) var logMessages: [String] = []

    public var isStrongStop = false {
        didSet {
            if oldValue != isStrongStop {
                engine.setStat("is_strong_stop", isStrongStop)
            }
        }
    }

    /// `true` while waiting for the player (`[l]`, `[p]`, `[s]`, typing).
    public var isWaitingForInput: Bool {
        isStrongStop || waitState == .click || waitState == .text
    }

    // MARK: Drivers

    public var stageDriver: ((StageEvent, @escaping () -> Void) -> Void)?
    public var audioDriver: ((AudioCommand, @escaping () -> Void) -> Void)?
    public var uiDriver: ((UIRequest, @escaping (UIResponse) -> Void) -> Void)?
    /// Schedules a callback after the given milliseconds (`nil` -> runs immediately).
    public var timerDriver: ((Double, @escaping () -> Void) -> Void)?
    public var onLog: ((VMLogLevel, String) -> Void)?
    public var onStateChange: (() -> Void)?
    /// Receives the `sf` JSON whenever system variables may have changed.
    public var onSystemVariablesChanged: ((String) -> Void)?
    /// Called when a `role=save` button or `[autosave]` needs the host to persist data.
    public var onAutoSave: ((GameSnapshot) -> Void)?

    // MARK: Internal state

    var tags: [KAGTag] = []
    var labels: [String: Int] = [:]
    var scenarioCache: [String: KAGScenario] = [:]
    /// `resolveScenarioName` results (storage names repeat on every macro call and `[endmacro]`).
    var resolvedScenarioNames: [String: String] = [:]
    /// `sf` may have changed since `onSystemVariablesChanged` last received it.
    var systemVariablesDirty = false
    var counters = PerformanceCounters()
    let parser = KAGParser()

    var started = false
    var running = false
    var needsRun = false
    var pendingAsync: Int?
    var asyncCounter = 0
    var stepCount = 0

    var callStack: [CallFrame] = []
    var ifStack: [IfFrame] = []
    var macroStack: [MacroFrame] = []
    var macros: [String: MacroDefinition] = [:]
    var checkingMacro = false

    var isScript = false
    var scriptBuffer = ""
    var isHTML = false
    var htmlBuffer = ""
    var ignoreDepth = 0

    var flagRefPage = false
    var logClear = false
    var logJoin = false
    var fCharaPtext = false
    var chSpeed = ""
    var isNowait = false
    var logWrite = true

    var charas: [String: CharaDefinition] = [:]
    var jcharas: [String: String] = [:]
    var charaConfig = CharaConfig()
    var keyframes: [String: [KeyframeFrame]] = [:]
    var currentKeyframe: String?
    var locateX = 0.0
    var locateY = 0.0
    var audio = AudioState()
    var keyConfigEnabled = true
    var activeLink: TextLinkState?
    var saveImageKey: String?

    var sleepSnapshot: GameSnapshot?
    var sleepNext = true
    var sleepTF: String?
    var snapForSave: GameSnapshot?

    var runningAnimations = 0
    var waitingForAnimations = false
    var runningTransitions = 0
    var waitingForTransitions = false
    var runningQuakes = 0
    var waitingForQuake = false
    var autoToken = 0
    var idCounter = 0
    var pendingScriptTags: ArraySlice<(String, KAGParams)> = []
    private var pendingStageUpdates: [StageEvent] = []
    var pendingTranslateResume = false
    var translateResumeOrigin: (String, Int)?
    var waitCancel: (() -> Void)?
    var transitionResume: (() -> Void)?
    var animationResume: (() -> Void)?
    var quakeResume: (() -> Void)?
    var autoClickStopOverride: Bool?

    /// Supplies the `[autoload]` snapshot (the host owns persistence).
    public var autoSaveProvider: (() -> GameSnapshot?)?

    // MARK: Init

    public init(assets: AssetProvider, options: Options = Options()) {
        self.assets = assets
        self.options = options
        let configText = assets.text(for: "system/Config.tjs") ?? ""
        let config = TJSConfig.parse(configText)
        self.config = config
        self.engine = JSScriptEngine(config: config)
        self.backlog = Backlog(capacity: config.maxBackLogNum)
        self.stage = StageState(config: config)
        self.title = config.title
        wireEngine()
    }

    private func wireEngine() {
        engine.onLog = { [weak self] message in self?.log(.info, "[js] " + message) }
        engine.onError = { [weak self] message in self?.log(.error, "[js] " + message) }
        engine.onAlert = { [weak self] message in self?.requestUI(.alert(message)) { _ in } }
        engine.onSystemVariablesChanged = { [weak self] in
            self?.noteSystemVariablesChanged()
        }
        engine.onStartTag = { [weak self] name, pm in
            guard let self = self else { return }
            self.pendingScriptTags.append((name, pm))
            if !self.running {
                self.drainScriptTags()
                self.run()
            }
        }
        engine.onNextOrder = { [weak self] in
            guard let self = self else { return }
            let jsStrong = self.engine.statValue("is_strong_stop").toBool()
            if !jsStrong { self.isStrongStop = false }
            if self.waitState == .plugin { self.waitState = .none }
            self.schedule(0) { [weak self] in self?.run() }
        }
        engine.onPushBacklog = { [weak self] text, type in
            self?.pushBackLog(speaker: nil, text: text, type: type)
        }
        engine.timerScheduler = { [weak self] delay, block in
            self?.schedule(delay, block)
        }
    }

    // MARK: Diagnostics

    /// What the interpreter did since `resetPerformanceCounters()` (tags, scripts, run time).
    public var performance: PerformanceCounters {
        var result = counters
        result.scriptCalls = engine.scriptCalls
        result.scriptSeconds = engine.scriptSeconds
        return result
    }

    public func resetPerformanceCounters() {
        counters = PerformanceCounters()
        engine.resetCounters()
    }

    // MARK: System variables

    /// Every script may touch `sf`, but serialising it after each `[eval]` made menus with
    /// hundreds of scripts stall: the JSON is produced once, when the run loop goes idle.
    func noteSystemVariablesChanged() {
        systemVariablesDirty = true
        if !running {
            flushSystemVariables()
        }
    }

    func flushSystemVariables() {
        guard systemVariablesDirty else { return }
        systemVariablesDirty = false
        guard let handler = onSystemVariablesChanged else { return }
        handler(engine.systemVariablesJSON())
    }

    // MARK: Logging

    func log(_ level: VMLogLevel, _ message: String) {
        let line = "[\(level.rawValue)] \(message)"
        logMessages.append(line)
        if logMessages.count > 500 { logMessages.removeFirst(logMessages.count - 500) }
        onLog?(level, message)
    }

    func location() -> String {
        "\(currentScenario), line \(currentLine + 1)"
    }

    // MARK: Lifecycle

    /// Loads system variables and starts `first.ks`.
    public func start(systemVariablesJSON: String? = nil) {
        if let json = systemVariablesJSON, !json.isEmpty {
            engine.setSystemVariables(json: json)
        }
        if let speed = engine.evaluateString("sf._config_ch_speed"), !speed.isEmpty {
            engine.setConfigValue("chSpeed", speed)
        }
        if options.forceTranslation {
            activateTranslation()
        }
        started = true
        halted = false
        guard loadScenario(options.firstScenario) else {
            halted = true
            return
        }
        currentIndex = -1
        emit(.rebuild)
        run()
    }

    /// Executes tags until the VM has to wait (click, `[s]`, timer, animation...).
    public func run() {
        if running {
            needsRun = true
            return
        }
        running = true
        let runStart = PerformanceCounters.now()
        defer {
            running = false
            flushSystemVariables()
            let elapsed = PerformanceCounters.now() - runStart
            counters.runSeconds += elapsed
            counters.longestRunSeconds = max(counters.longestRunSeconds, elapsed)
            onStateChange?()
        }
        repeat {
            needsRun = false
            while canStep {
                step()
                drainScriptTags()
                stepCount += 1
                if stepCount % 200_000 == 0 && pendingAsync == nil && waitState == .none && !isStrongStop {
                    log(.warning, "\(location()): 200000 consecutive instructions without waiting (possible infinite loop)")
                    if stepCount >= 1_000_000 {
                        halted = true
                        log(.error, "execution halted to prevent an infinite loop")
                    }
                }
            }
            flushStageUpdates()
            stepCount = 0
        } while needsRun && canStep
    }

    var canStep: Bool {
        started && !halted && !isStrongStop && waitState == .none && pendingAsync == nil
    }

    func drainScriptTags() {
        guard !pendingScriptTags.isEmpty else { return }
        // A script can enqueue thousands of tags, including more while this loop runs.
        // Pop a slice in FIFO order without shifting its tail on every iteration.
        while let (name, pm) = pendingScriptTags.popFirst() {
            startTag(name, pm)
        }
        pendingScriptTags = [] // Release the consumed slice's backing storage.
    }

    // MARK: Async helpers

    /// Marks the VM as waiting; the returned closure resumes execution (idempotent).
    func beginAsync(_ state: WaitState) -> () -> Void {
        asyncCounter += 1
        let token = asyncCounter
        pendingAsync = token
        waitState = state
        return { [weak self] in
            guard let self = self, self.pendingAsync == token else { return }
            self.pendingAsync = nil
            if self.waitState == state { self.waitState = .none }
            self.run()
        }
    }

    func schedule(_ milliseconds: Double, _ block: @escaping () -> Void) {
        flushStageUpdates()
        if let timer = timerDriver {
            timer(max(0, milliseconds), block)
        } else {
            block()
        }
    }

    /// Only state refreshes without callbacks may be folded together. Keep first-seen
    /// order, and deliver them before effects, snapshots and the next wait for input.
    func flushStageUpdates() {
        guard !pendingStageUpdates.isEmpty else { return }
        let updates = pendingStageUpdates
        pendingStageUpdates = []
        for event in updates {
            stageDriver?(event, {})
        }
    }

    func emit(_ event: StageEvent, completion: (() -> Void)? = nil) {
        if running, options.coalesceStageUpdates, completion == nil, stageDriver != nil {
            switch event {
            case .freeLayer, .fixLayer, .message, .messageText, .layer(_, 0):
                if pendingStageUpdates.contains(event) {
                    counters.coalescedUpdates += 1
                } else {
                    pendingStageUpdates.append(event)
                }
                return
            default:
                break
            }
        }
        flushStageUpdates()
        if let driver = stageDriver {
            driver(event) { completion?() }
        } else {
            completion?()
        }
    }

    /// Emits a timed effect; waits for it when `wait` is true.
    func emitEffect(_ event: StageEvent, wait: Bool) {
        if wait {
            let done = beginAsync(.effect)
            emit(event, completion: done)
        } else {
            emit(event)
        }
    }

    func playAudio(_ command: AudioCommand, completion: (() -> Void)? = nil) {
        if let driver = audioDriver {
            driver(command) { completion?() }
        } else {
            completion?()
        }
    }

    func requestUI(_ request: UIRequest, completion: @escaping (UIResponse) -> Void) {
        flushStageUpdates()
        if let driver = uiDriver {
            driver(request, completion)
        } else {
            switch request {
            case .dialog:
                completion(.confirmed(true))
            default:
                completion(.done)
            }
        }
    }

    func nextID(_ prefix: String) -> String {
        idCounter += 1
        return "\(prefix)\(idCounter)"
    }

    /// `cutTimeWithSkip`.
    func effectTime(_ raw: String, default defaultValue: Double) -> Double {
        let value = JSNumber.parseFloat(raw) ?? defaultValue
        if isSkipping && config.bool("skipEffectIgnore", default: false) {
            return min(value, 250)
        }
        return value
    }

    // MARK: nextOrder

    func step() {
        counters.tags += 1
        currentIndex += 1
        guard currentIndex < tags.count else {
            endStorage()
            return
        }
        var tag = tags[currentIndex]
        currentLine = tag.line

        if flagRefPage {
            flagRefPage = false
            logClear = true
            hideGlyph()
            clearMessageText(stage.currentMessage, page: "fore")
        }

        if !checkCond(tag) {
            return
        }

        if stage.messagesHidden {
            setMessagesHidden(false)
        }

        if KAGRuntimeVM.builtinTags.contains(tag.name) {
            if !(tag.name == "text" && (isScript || isHTML)) {
                convertEntity(&tag.pm)
            }
            if let error = checkVital(tag) {
                log(.error, "\(location()): \(error)")
                return
            }
            if KAGRuntimeVM.logJoinTags.contains(tag.name) {
                logJoin = true
            } else if tag.name != "text" {
                logJoin = false
            }
            startTag(tag.name, tag.pm)
        } else if let macro = macros[tag.name] {
            convertEntity(&tag.pm)
            let params = engine.makeObject(from: tag.pm)
            macroStack.append(MacroFrame(index: currentIndex, storage: currentScenario, params: params))
            engine.setMacroParams(params)
            jumpToIndex(macro.index, storage: macro.storage)
        } else if isScript && tag.name == "text" {
            scriptBuffer += tag.val + "\n"
        } else {
            log(.warning, "\(location()): tag [\(tag.name)] does not exist")
        }
    }

    /// `ftag.startTag`: runs a built-in tag directly (translation hooks applied).
    func startTag(_ name: String, _ params: KAGParams) {
        var pm = params
        translator?.applyTagHooks(name: name, pm: &pm)
        // Only these handlers expose or enumerate arbitrary attributes. Adding
        // _tag to every instruction would copy each cached parameter dictionary.
        if name == "plugin" || name == "chara_part" { pm["_tag"] = name }
        execute(name, pm)
    }

    /// `checkCond`: `cond` is evaluated before any entity conversion.
    func checkCond(_ tag: KAGTag) -> Bool {
        guard let cond = tag.pm["cond"], !cond.isEmpty else { return true }
        return engine.conditionPasses(cond)
    }

    /// `convertEntity`: `*` inheritance, `&expr` evaluation and `%param|default` expansion.
    func convertEntity(_ pm: inout KAGParams) {
        if pm["*"] == "" {
            // $.extend(true, this.kag.stat.mp, $.cloneObject(pm)) mutates the current mp.
            let mp = engine.macroParams
            for (key, value) in pm.pairs {
                engine.setProperty(mp, key, string: value)
            }
            pm = engine.params(from: mp)
        }
        guard pm.containsEntity else { return }
        for (key, value) in pm.pairs {
            guard let first = value.first else { continue }
            if first == "&" {
                let result = engine.evaluate(String(value.dropFirst()))
                pm[key] = engine.string(result)
            } else if first == "%" {
                let frame = macroStack.last
                if let frame = frame {
                    pm[key] = engine.string(engine.property(frame.params, String(value.dropFirst())))
                }
                let pieces = value.components(separatedBy: "|")
                if pieces.count == 2 {
                    let name = String(KAGText.trim(pieces[0]).dropFirst())
                    if let frame = frame {
                        let v = engine.property(frame.params, name)
                        pm[key] = v.toBool() ? (engine.string(v) ?? "") : KAGText.trim(pieces[1])
                    } else {
                        pm[key] = KAGText.trim(pieces[1])
                    }
                }
            }
        }
    }

    func checkVital(_ tag: KAGTag) -> String? {
        guard let vital = KAGRuntimeVM.vitalParams[tag.name] else { return nil }
        for name in vital {
            guard let value = tag.pm[name] else {
                return "The [\(tag.name)] tag is missing the required '\(name)' parameter."
            }
            if KAGText.trim(value).isEmpty {
                return "The [\(tag.name)] tag's required parameter '\(name)' is empty."
            }
        }
        return nil
    }

    // MARK: Scenario loading

    func resolveScenarioName(_ raw: String) -> String {
        if let cached = resolvedScenarioNames[raw] {
            return cached
        }
        let resolved = computeScenarioName(raw)
        resolvedScenarioNames[raw] = resolved
        return resolved
    }

    private func computeScenarioName(_ raw: String) -> String {
        var name = KAGText.trim(raw)
        while name.hasPrefix("./") { name.removeFirst(2) }
        let lower = name.lowercased()
        if lower.hasPrefix("data/scenario/") { name = String(name.dropFirst("data/scenario/".count)) }
        if assets.entry(for: "scenario/" + name) != nil && AssetPath.pathExtension(name) == "ks" {
            return name
        }
        if !lower.hasSuffix(".ks"), assets.rawEntry(forKey: AssetPath.normalize("scenario/" + name + ".ks")) != nil {
            return name + ".ks"
        }
        return name
    }

    /// `kag.loadScenario` (parsed scenarios are cached; translation hooks apply at parse time).
    @discardableResult
    func loadScenario(_ rawName: String) -> Bool {
        let name = resolveScenarioName(rawName)
        if let cached = scenarioCache[name] {
            apply(cached)
            return true
        }
        let loadStart = PerformanceCounters.now()
        defer {
            counters.scenarioLoads += 1
            counters.scenarioSeconds += PerformanceCounters.now() - loadStart
        }
        guard let text = assets.text(for: "scenario/" + name) else {
            log(.error, "scenario file '\(name)' not found")
            isStrongStop = true
            return false
        }
        var scenario = parser.parse(text, name: name)
        for warning in scenario.warnings {
            log(.warning, warning)
        }
        if let translator = translator {
            scenario = translator.translate(scenario)
        }
        scenarioCache[name] = scenario
        apply(scenario)
        return true
    }

    private func apply(_ scenario: KAGScenario) {
        tags = scenario.tags
        labels = scenario.labels
        currentScenario = scenario.name
        engine.setStat("current_scenario", scenario.name)
    }

    /// Parsed instructions of the current scenario (read-only, for tests and tooling).
    public var currentTags: [KAGTag] { tags }

    // MARK: Jumps (nextOrderWithLabel / nextOrderWithIndex)

    func jumpToLabel(_ rawLabel: String?, storage: String?) {
        isStrongStop = false
        var label = rawLabel ?? ""
        if label.hasPrefix("*") {
            label.removeFirst()
        }
        if !label.isEmpty {
            recordLabel(label)
        }
        if let star = label.firstIndex(of: "*") {
            label.remove(at: star)
        }
        if let storage = storage, !KAGText.trim(storage).isEmpty, resolveScenarioName(storage) != currentScenario {
            guard loadScenario(storage) else { return }
        }
        if label.isEmpty {
            currentIndex = -1
        } else if let index = labels[label] {
            currentIndex = index
        } else {
            log(.error, "\(location()): label '\(label)' does not exist")
        }
    }

    func jumpToIndex(_ index: Int, storage: String?, reload: Bool = false, autoNext: String = "yes") {
        isStrongStop = false
        let target = (storage.map { KAGText.trim($0) }).flatMap { $0.isEmpty ? nil : $0 } ?? currentScenario
        if resolveScenarioName(target) != currentScenario || reload {
            guard loadScenario(target) else { return }
        }
        currentIndex = index
        switch autoNext {
        case "yes":
            break
        case "stop":
            startTag("s", KAGParams())
        default:
            waitState = .click
        }
    }

    /// End of file: return to the caller or stop like Tyrano's `endStorage`.
    func endStorage() {
        if let frame = callStack.popLast() {
            jumpToIndex(frame.index, storage: frame.storage, autoNext: "yes")
        } else {
            currentIndex = tags.count
            isStrongStop = true
            log(.info, "reached the end of \(currentScenario)")
        }
    }

    /// `[label]` start: `autoRecordLabel` read tracking in `sf.record`.
    func recordLabel(_ label: String) {
        guard config.autoRecordLabel else { return }
        let prefix = "trail_" + currentScenario.replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: ":", with: "").replacingOccurrences(of: ".ks", with: "")
            .replacingOccurrences(of: ".", with: "")
        let key = prefix + "_" + label
        let buffered = engine.string(engine.statValue("buff_label_name")) ?? ""
        if !buffered.isEmpty {
            engine.execute("if(!sf.record){sf.record={};} sf.record.\(buffered) = (sf.record.\(buffered) || 0) + 1;")
        }
        engine.setStat("already_read", engine.truthy("sf.record && sf.record.\(key)"))
        engine.setStat("buff_label_name", key)
    }

    // MARK: Player input

    /// Single tap on the canvas: completes typing or advances `[l]` / `[p]`.
    public func tap() {
        guard started, !halted else { return }
        if isAuto && (autoClickStopOverride ?? config.autoClickStop) {
            stopAuto()
        }
        if isSkipping {
            isSkipping = false
            engine.setStat("is_skip", false)
        }
        switch waitState {
        case .text:
            emit(.completeTyping)
        case .click:
            waitState = .none
            hideGlyph()
            run()
        default:
            break
        }
        onStateChange?()
    }

    /// Glyph shown at the end of the current message.
    func showGlyph() {
        let index = stage.currentMessage
        guard stage.fore.messages.indices.contains(index) else { return }
        stage.fore.messages[index].showGlyph = true
        emit(.glyph(index: index, visible: true))
    }

    func hideGlyph() {
        for i in stage.fore.messages.indices where stage.fore.messages[i].showGlyph {
            stage.fore.messages[i].showGlyph = false
            emit(.glyph(index: i, visible: false))
        }
    }

    // MARK: Skip / auto

    public func startSkip() {
        isSkipping = true
        engine.setStat("is_skip", true)
        if waitState == .click {
            waitState = .none
            hideGlyph()
            run()
        } else if waitState == .text {
            emit(.completeTyping)
        }
        onStateChange?()
    }

    public func stopSkip() {
        isSkipping = false
        engine.setStat("is_skip", false)
        onStateChange?()
    }

    public func startAuto() {
        isAuto = true
        engine.setStat("is_auto", true)
        if waitState == .click {
            scheduleAutoAdvance()
        }
        onStateChange?()
    }

    public func stopAuto() {
        isAuto = false
        autoToken += 1
        engine.setStat("is_auto", false)
        onStateChange?()
    }

    func scheduleAutoAdvance() {
        autoToken += 1
        let token = autoToken
        var delay = Double(config.autoSpeed)
        let perChar = config.autoSpeedWithText
        if perChar != 0 {
            delay += Double(perChar * currentMessageStr.count)
        }
        if let speed = engine.evaluateString("sf._config_auto_speed"), let value = Double(speed) {
            delay = value + Double(perChar * currentMessageStr.count)
        }
        schedule(delay) { [weak self] in
            guard let self = self, self.autoToken == token, self.isAuto, self.waitState == .click else { return }
            self.waitState = .none
            self.hideGlyph()
            self.run()
        }
    }

    // MARK: Snapshots

    func makeRuntimeState(resumeMode: String) -> RuntimeState {
        RuntimeState(
            scenario: currentScenario,
            index: min(currentIndex, tags.count),
            resumeMode: resumeMode,
            callStack: callStack,
            ifStack: ifStack,
            macroStack: macroStack.map { MacroFrameSnapshot(index: $0.index, storage: $0.storage, paramsJSON: engine.json($0.params)) },
            macros: macros,
            fJSON: engine.gameVariablesJSON(),
            mpJSON: engine.json(engine.macroParams),
            fontJSON: KAGRuntimeVM.encodeJSON(engine.fontObject("font")),
            defaultFontJSON: KAGRuntimeVM.encodeJSON(engine.fontObject("default_font")),
            charas: charas,
            jcharas: jcharas,
            charaConfig: charaConfig,
            keyframes: keyframes,
            chSpeed: chSpeed,
            isNowait: isNowait,
            logWrite: logWrite,
            title: title,
            currentSaveStr: currentSaveStr,
            currentMessageStr: currentMessageStr,
            audio: audio,
            dialogStyle: dialogStyle,
            locateX: locateX,
            locateY: locateY,
            keyConfigEnabled: keyConfigEnabled,
            translationActive: translator != nil,
            stage: stage,
            flagRefPage: flagRefPage)
    }

    /// Snapshot of the current position (used for save slots, `sleepgame` and autosave).
    public func makeSnapshot(title overrideTitle: String? = nil) -> GameSnapshot {
        let mode: String
        if isStrongStop {
            mode = "stop"
        } else if waitState == .click || waitState == .text {
            mode = "no"
        } else {
            mode = "yes"
        }
        var runtime = makeRuntimeState(resumeMode: mode)
        if waitState == .text || waitState == .click {
            // Restore with the full message visible.
            for i in runtime.stage.fore.messages.indices {
                runtime.stage.fore.messages[i].revealed = runtime.stage.fore.messages[i].characterCount
            }
        }
        let saveTitle = overrideTitle ?? (currentSaveStr.isEmpty ? title : currentSaveStr)
        return GameSnapshot(title: saveTitle, runtime: runtime)
    }

    /// `loadGameData`: restores a snapshot and resumes (through `make.ks` when present).
    public func restore(_ snapshot: GameSnapshot, resumeMode overrideMode: String? = nil, keepGameVariables: Bool = false,
                        tempVariablesJSON: String? = nil, runMakeScenario: Bool = true, keepBGM: Bool = false) {
        let rt = snapshot.runtime
        pendingAsync = nil
        waitState = .none
        isScript = false
        scriptBuffer = ""
        isHTML = false
        checkingMacro = false
        pendingScriptTags.removeAll()
        runningAnimations = 0
        runningTransitions = 0
        runningQuakes = 0

        callStack = rt.callStack
        ifStack = rt.ifStack
        flagRefPage = rt.flagRefPage
        macros = rt.macros
        if !keepGameVariables {
            engine.setGameVariables(json: rt.fJSON)
        }
        macroStack = rt.macroStack.map { MacroFrame(index: $0.index, storage: $0.storage, params: engine.parseJSON($0.paramsJSON)) }
        if let top = macroStack.last {
            engine.setMacroParams(top.params)
        } else {
            engine.setMacroParams(engine.parseJSON(rt.mpJSON))
        }
        engine.setFontObject("font", KAGRuntimeVM.decodeJSON(rt.fontJSON))
        engine.setFontObject("default_font", KAGRuntimeVM.decodeJSON(rt.defaultFontJSON))
        engine.setTempVariables(json: tempVariablesJSON)
        charas = rt.charas
        jcharas = rt.jcharas
        charaConfig = rt.charaConfig
        keyframes = rt.keyframes
        chSpeed = rt.chSpeed
        isNowait = rt.isNowait
        logWrite = rt.logWrite
        title = rt.title
        currentSaveStr = rt.currentSaveStr
        currentMessageStr = rt.currentMessageStr
        dialogStyle = rt.dialogStyle
        locateX = rt.locateX
        locateY = rt.locateY
        keyConfigEnabled = rt.keyConfigEnabled
        if rt.translationActive && translator == nil {
            // The snapshot's indices already refer to translated scenarios: drop the cache first
            // so activation has nothing to re-translate (and nothing to re-index).
            scenarioCache.removeAll()
            activateTranslation()
        }
        pendingStageUpdates.removeAll() // The full rebuild supersedes the previous scene.
        stage = rt.stage
        emit(.rebuild)
        uiDriver?(.titleChanged(title), { _ in })

        let previousAudio = audio
        audio = rt.audio
        if !keepBGM {
            playAudio(.stopSE(buffer: nil, fadeOut: 0))
            if !rt.audio.currentBGM.isEmpty {
                if previousAudio.currentBGM != rt.audio.currentBGM {
                    startTag("playbgm", KAGParams([("storage", rt.audio.currentBGM), ("volume", rt.audio.currentBGMVolume),
                                                   ("loop", rt.audio.currentBGMLoop ? "true" : "false")]))
                }
            } else {
                playAudio(.stopBGM(fadeOut: 0))
            }
        }

        started = true
        halted = false
        guard loadScenario(rt.scenario) else { return }
        let mode = overrideMode ?? rt.resumeMode
        let resume = rt.resumeMode == "stop" ? "stop" : mode
        let makeExists = assets.rawEntry(forKey: AssetPath.normalize("scenario/make.ks")) != nil
        if runMakeScenario && makeExists {
            callStack.append(CallFrame(index: rt.index, storage: rt.scenario, autoNext: resume))
            jumpToIndex(-1, storage: "make.ks")
        } else {
            jumpToIndex(rt.index, storage: rt.scenario, autoNext: resume)
        }
        run()
    }

    static func encodeJSON(_ dict: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func decodeJSON(_ json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in object {
            result[key] = "\(value)"
        }
        return result
    }

    // MARK: Translation plugin

    /// Loads `others/translate/assets/config.json` and enables the parse-time hook.
    @discardableResult
    public func activateTranslation() -> Bool {
        guard translator == nil else { return true }
        guard let loaded = ScenarioTranslator.load(from: assets, preferredLanguages: options.translationLanguages) else {
            log(.warning, "TyranoTranslate assets not found (others/translate/assets/config.json)")
            return false
        }
        translator = loaded
        retranslateCachedScenarios(with: loaded)
        log(.info, "TyranoTranslate enabled, priority: \(loaded.memory.priority.joined(separator: ", "))")
        return true
    }

    /// Scenarios parsed before the dictionary was activated (`first.ks`, the file that loads the
    /// plugin, macro files called first...) are translated now, so none stays cached in the
    /// source language. Positions that point into them (the current tag, call and macro stacks,
    /// macro definitions) move with the translated tags.
    func retranslateCachedScenarios(with translator: ScenarioTranslator) {
        guard !scenarioCache.isEmpty else { return }
        var moved: [String: [ScenarioTranslator.Replacement]] = [:]
        for (name, scenario) in Array(scenarioCache) {
            let result = translator.translateWithReplacements(scenario)
            scenarioCache[name] = result.scenario
            if !result.replacements.isEmpty {
                moved[name] = result.replacements
            }
        }
        if let current = scenarioCache[currentScenario] {
            tags = current.tags
            labels = current.labels
        }
        guard !moved.isEmpty else { return }
        func remap(_ index: Int, in storage: String) -> Int {
            guard let replacements = moved[resolveScenarioName(storage)] else { return index }
            return ScenarioTranslator.translatedIndex(index, through: replacements)
        }
        currentIndex = remap(currentIndex, in: currentScenario)
        for i in callStack.indices {
            callStack[i].index = remap(callStack[i].index, in: callStack[i].storage)
        }
        for i in macroStack.indices {
            macroStack[i].index = remap(macroStack[i].index, in: macroStack[i].storage)
        }
        for (name, definition) in macros {
            macros[name]?.index = remap(definition.index, in: definition.storage)
        }
    }
}
#endif
