#if canImport(JavaScriptCore)
import Foundation
import JavaScriptCore

/// JavaScriptCore bridge reproducing TyranoScript's scripting environment without a DOM.
///
/// * `f` (game variables, stored in `TG.stat.f`), `sf` (system variables, persisted by the
///   host), `tf` (transient) and the lexical macro parameter object `mp` (`TG.stat.mp`).
/// * Scripts run through a sloppy-mode function containing a *direct* `eval`, exactly like
///   `kag.evalScript`: `f`/`sf`/`tf`/`mp` are local bindings and `var`/`let`/`const`
///   declarations do not leak between `[iscript]` blocks.
/// * `TG` / `TYRANO.kag` expose `stat.default_font`, `stat.font`, `variable`, `config`, and a
///   bridged `ftag.startTag` / `ftag.nextOrder`.
/// * `$` / `jQuery` / `document` are inert proxies (any DOM call is a harmless no-op) with
///   working utilities (`$.extend`, `$.trim`, `$.cloneObject`, ...). No `require`, `process`
///   or file system access exists in the context.
public final class JSScriptEngine {
    public let context: JSContext

    public var onLog: ((String) -> Void)?
    public var onAlert: ((String) -> Void)?
    public var onError: ((String) -> Void)?
    /// Called after every `execute` (Tyrano saves `sf` after each `evalScript`).
    public var onSystemVariablesChanged: (() -> Void)?
    /// `TYRANO.kag.ftag.startTag(name, pm)` called from JavaScript.
    public var onStartTag: ((String, KAGParams) -> Void)?
    /// `TYRANO.kag.ftag.nextOrder()` called from JavaScript.
    public var onNextOrder: (() -> Void)?
    /// `TG.pushBackLog(text, type)` called from JavaScript.
    public var onPushBacklog: ((String, String) -> Void)?
    /// Schedules `setTimeout` callbacks (`nil` -> main queue).
    public var timerScheduler: ((Double, @escaping () -> Void) -> Void)?

    public private(set) var lastError: String?
    /// Calls into JavaScript and the time they took (diagnostics overlay).
    public private(set) var scriptCalls = 0
    public private(set) var scriptSeconds = 0.0
    private var pendingException: String?
    private var timers: [Int: JSValue] = [:]
    private var nextTimerID = 1

    public init(config: TJSConfig = TJSConfig()) {
        let ctx: JSContext = JSContext()
        context = ctx
        ctx.name = "KAGNative"
        ctx.exceptionHandler = { [weak self] _, exception in
            let error: JSValue? = exception
            let message: String = error?.toString() ?? "unknown JavaScript error"
            let lineValue: JSValue? = error?.forProperty("line")
            let line: String = lineValue?.toString() ?? ""
            self?.pendingException = line.isEmpty || line == "undefined" ? message : "\(message) (line \(line))"
        }
        installNativeBridges()
        ctx.evaluateScript(JSScriptEngine.prelude)
        if let error = pendingException {
            pendingException = nil
            lastError = error
            onError?("prelude: \(error)")
        }
        setConfig(config)
        resetFonts(config: config)
    }

    // MARK: Evaluation

    public func resetCounters() {
        scriptCalls = 0
        scriptSeconds = 0
    }

    private func noteScript(since start: Double) {
        scriptCalls += 1
        scriptSeconds += PerformanceCounters.now() - start
    }

    private var execFunction: JSValue { context.objectForKeyedSubscript("__kag_exec") }
    private var embFunction: JSValue { context.objectForKeyedSubscript("__kag_emb") }

    /// `kag.evalScript`: runs statements. Errors are reported through `onError`.
    @discardableResult
    public func execute(_ script: String) -> Bool {
        pendingException = nil
        let start = PerformanceCounters.now()
        _ = execFunction.call(withArguments: [script])
        noteScript(since: start)
        let ok = consumeException(context: "script")
        onSystemVariablesChanged?()
        return ok
    }

    /// `kag.embScript`: evaluates an expression; `undefined` on any error.
    public func evaluate(_ expression: String) -> JSValue {
        pendingException = nil
        let start = PerformanceCounters.now()
        let value: JSValue? = embFunction.call(withArguments: [expression])
        noteScript(since: start)
        _ = consumeException(context: "expression")
        return value ?? undefined
    }

    /// Expression result as a string (`nil` for `undefined` / `null`).
    public func evaluateString(_ expression: String) -> String? {
        let value = evaluate(expression)
        if value.isUndefined || value.isNull { return nil }
        return value.toString()
    }

    /// JavaScript truthiness of an expression (`[if exp]`, `[elsif exp]`).
    public func truthy(_ expression: String) -> Bool {
        evaluate(expression).toBool()
    }

    /// `checkCond`: Tyrano tests `embScript(cond) != true`, i.e. loose equality with `true`
    /// (`1`, `"1"` and `true` pass; `2` or `"yes"` do not).
    public func conditionPasses(_ expression: String) -> Bool {
        pendingException = nil
        let start = PerformanceCounters.now()
        let value: JSValue? = context.objectForKeyedSubscript("__kag_cond").call(withArguments: [expression])
        noteScript(since: start)
        _ = consumeException(context: "cond")
        return value?.toBool() ?? false
    }

    /// `embScript(exp, preexp)`: `preexp` is visible as a local variable (button `exp`).
    @discardableResult
    public func evaluate(_ expression: String, preexp: JSValue?) -> JSValue {
        pendingException = nil
        let start = PerformanceCounters.now()
        let value: JSValue? = context.objectForKeyedSubscript("__kag_emb_pre").call(withArguments: [expression, preexp ?? undefined])
        noteScript(since: start)
        _ = consumeException(context: "expression")
        onSystemVariablesChanged?()
        return value ?? undefined
    }

    /// Evaluates raw JavaScript at global scope (plugin files loaded with `[loadjs]`).
    @discardableResult
    public func evaluateGlobal(_ source: String, sourceName: String) -> Bool {
        pendingException = nil
        let start = PerformanceCounters.now()
        context.evaluateScript(source, withSourceURL: URL(string: "kag://\(sourceName)"))
        noteScript(since: start)
        return consumeException(context: sourceName)
    }

    private func consumeException(context label: String) -> Bool {
        guard let error = pendingException else { return true }
        pendingException = nil
        lastError = error
        onError?("\(label): \(error)")
        return false
    }

    // MARK: Values

    public var undefined: JSValue { JSValue(undefinedIn: context) }

    public func string(_ value: JSValue?) -> String? {
        guard let value = value, !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }

    public func makeObject(from params: KAGParams) -> JSValue {
        let object: JSValue = JSValue(newObjectIn: context)
        for (key, value) in params.pairs {
            object.setValue(value, forProperty: key)
        }
        return object
    }

    public func property(_ object: JSValue, _ name: String) -> JSValue {
        let value: JSValue? = object.forProperty(name)
        return value ?? undefined
    }

    public func setProperty(_ object: JSValue, _ name: String, string value: String) {
        object.setValue(value, forProperty: name)
    }

    /// Enumerates an object's own enumerable properties in JavaScript order as strings
    /// (`undefined` values are skipped, like jQuery `$.extend`).
    public func params(from object: JSValue) -> KAGParams {
        var result = KAGParams()
        guard object.isObject else { return result }
        let keys: JSValue? = context.objectForKeyedSubscript("Object").invokeMethod("keys", withArguments: [object])
        let lengthValue: JSValue? = keys?.forProperty("length")
        let count = Int(lengthValue?.toInt32() ?? 0)
        for i in 0..<count {
            let keyValue: JSValue? = keys?.atIndex(i)
            guard let key: String = keyValue?.toString() else { continue }
            let value: JSValue? = object.forProperty(key)
            if let value = value, !value.isUndefined {
                result[key] = value.isNull ? "" : value.toString()
            }
        }
        return result
    }

    public func json(_ value: JSValue?) -> String {
        guard let value = value, !value.isUndefined else { return "{}" }
        let result: JSValue? = context.objectForKeyedSubscript("JSON").invokeMethod("stringify", withArguments: [value])
        return result?.toString() ?? "{}"
    }

    public func parseJSON(_ json: String) -> JSValue {
        pendingException = nil
        let value: JSValue? = context.objectForKeyedSubscript("__kag_parse_json").call(withArguments: [json])
        _ = consumeException(context: "JSON")
        if let value = value {
            return value
        }
        let empty: JSValue = JSValue(newObjectIn: context)
        return empty
    }

    // MARK: Variables

    private var tg: JSValue { context.objectForKeyedSubscript("TG") }
    private var stat: JSValue { tg.forProperty("stat") }
    private var variable: JSValue { tg.forProperty("variable") }

    public var gameVariables: JSValue { stat.forProperty("f") }
    public var systemVariables: JSValue { variable.forProperty("sf") }
    public var tempVariables: JSValue { variable.forProperty("tf") }

    public var macroParams: JSValue { stat.forProperty("mp") }

    public func setMacroParams(_ value: JSValue?) {
        if let value = value, value.isObject {
            stat.setValue(value, forProperty: "mp")
        } else {
            stat.setValue(JSValue(newObjectIn: context), forProperty: "mp")
        }
    }

    public func gameVariablesJSON() -> String { json(gameVariables) }
    public func systemVariablesJSON() -> String { json(systemVariables) }
    public func tempVariablesJSON() -> String { json(tempVariables) }

    public func setGameVariables(json: String) {
        stat.setValue(parseJSON(json), forProperty: "f")
    }

    public func setSystemVariables(json: String) {
        variable.setValue(parseJSON(json), forProperty: "sf")
    }

    /// Replaces `tf`, preserving `tf.system` (backlog etc.) like `loadGameData`.
    public func setTempVariables(json: String?) {
        context.objectForKeyedSubscript("__kag_replace_tf").call(withArguments: [json ?? "{}"])
    }

    /// `[clearvar]` without `exp`: `kag.clearVariable` (f, sf and tf, keeping `tf.system`).
    public func clearAllVariables() {
        stat.setValue(JSValue(newObjectIn: context), forProperty: "f")
        variable.setValue(JSValue(newObjectIn: context), forProperty: "sf")
        clearTempVariables()
        onSystemVariablesChanged?()
    }

    public func clearTempVariables() {
        setTempVariables(json: nil)
    }

    public func clearSystemVariables() {
        variable.setValue(JSValue(newObjectIn: context), forProperty: "sf")
        onSystemVariablesChanged?()
    }

    /// `[commit]` assignment: `name = 'escaped value'`.
    public func assign(_ target: String, string value: String) {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
        execute("\(target) = '\(escaped)'")
    }

    public func setStat(_ key: String, _ value: Any) {
        stat.setValue(value, forProperty: key)
    }

    public func statValue(_ key: String) -> JSValue {
        let value: JSValue? = stat.forProperty(key)
        return value ?? undefined
    }

    public func setConfig(_ config: TJSConfig) {
        let object: JSValue = JSValue(newObjectIn: context)
        for (key, value) in config.values {
            object.setValue(value, forProperty: key)
        }
        tg.setValue(object, forProperty: "config")
    }

    public func configValue(_ key: String) -> String? {
        let configObject: JSValue? = tg.forProperty("config")
        return string(configObject?.forProperty(key))
    }

    public func setConfigValue(_ key: String, _ value: String) {
        let configObject: JSValue? = tg.forProperty("config")
        configObject?.setValue(value, forProperty: key)
    }

    // MARK: Fonts (TG.stat.default_font / TG.stat.font)

    public static let fontKeys = ["color", "bold", "size", "face", "italic", "edge", "shadow", "effect", "effect_speed"]

    public func resetFonts(config: TJSConfig) {
        var defaults: [String: String] = [:]
        defaults["color"] = JSScriptEngine.cssColor(config.defaultChColor)
        defaults["bold"] = config.defaultBold ? "bold" : ""
        defaults["size"] = config.string("defaultFontSize", default: "27")
        defaults["face"] = config.userFace
        defaults["italic"] = ""
        defaults["edge"] = config.defaultEdge ? JSScriptEngine.cssColor(config.defaultEdgeColor) : ""
        defaults["shadow"] = (config.defaultShadow && !config.defaultEdge) ? JSScriptEngine.cssColor(config.defaultShadowColor) : ""
        defaults["effect"] = config.string("defaultChEffect", default: "none")
        defaults["effect_speed"] = config.string("defaultChEffectSpeed", default: "0.2s")
        setFontObject("default_font", defaults)
        var font = defaults
        font["enable"] = "false"
        setFontObject("font", font)
    }

    public func setFontObject(_ name: String, _ values: [String: String]) {
        let object: JSValue = JSValue(newObjectIn: context)
        for key in values.keys.sorted() {
            object.setValue(values[key] ?? "", forProperty: key)
        }
        stat.setValue(object, forProperty: name)
    }

    public func fontObject(_ name: String) -> [String: String] {
        var result: [String: String] = [:]
        let candidate: JSValue? = stat.forProperty(name)
        guard let object = candidate, object.isObject else { return result }
        for (key, value) in params(from: object).pairs {
            result[key] = value
        }
        return result
    }

    public func updateFont(_ name: String, _ values: [String: String]) {
        let candidate: JSValue? = stat.forProperty(name)
        guard let object = candidate, object.isObject else {
            setFontObject(name, values)
            return
        }
        for (key, value) in values {
            object.setValue(value, forProperty: key)
        }
    }

    /// `$.convertColor`: `0xRRGGBB` -> `#RRGGBB` (other values unchanged).
    public static func cssColor(_ raw: String) -> String {
        let trimmed = KAGText.trim(raw)
        if trimmed.lowercased().hasPrefix("0x") {
            return "#" + trimmed.dropFirst(2)
        }
        return trimmed
    }

    // MARK: Backlog mirror (tf.system.backlog)

    public func mirrorBacklog(_ entries: [String]) {
        let array: JSValue = JSValue(newArrayIn: context)
        for (i, text) in entries.enumerated() {
            array.setValue(text, at: i)
        }
        let system: JSValue? = tempVariables.forProperty("system")
        system?.setValue(array, forProperty: "backlog")
    }

    // MARK: Timers

    private func scheduleTimer(_ callback: JSValue, delay: Double, repeats: Bool) -> Int {
        let id = nextTimerID
        nextTimerID += 1
        timers[id] = callback
        let fire: () -> Void = { [weak self] in
            guard let self = self, let fn = self.timers[id] else { return }
            if !repeats { self.timers[id] = nil }
            self.pendingException = nil
            _ = fn.call(withArguments: [])
            _ = self.consumeException(context: "timer")
            if repeats, self.timers[id] != nil {
                _ = self.rescheduleTimer(id: id, delay: delay)
            }
        }
        dispatchTimer(delay: delay, fire)
        return id
    }

    private func rescheduleTimer(id: Int, delay: Double) -> Int {
        dispatchTimer(delay: delay) { [weak self] in
            guard let self = self, let fn = self.timers[id] else { return }
            self.pendingException = nil
            _ = fn.call(withArguments: [])
            _ = self.consumeException(context: "interval")
            if self.timers[id] != nil {
                _ = self.rescheduleTimer(id: id, delay: delay)
            }
        }
        return id
    }

    private func dispatchTimer(delay: Double, _ block: @escaping () -> Void) {
        if let scheduler = timerScheduler {
            scheduler(max(0, delay), block)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay) / 1000, execute: block)
        }
    }

    // MARK: Native bridges

    private func installNativeBridges() {
        let log: @convention(block) (String) -> Void = { [weak self] message in
            self?.onLog?(message)
        }
        context.setObject(log, forKeyedSubscript: "__kag_native_log" as NSString)

        let alert: @convention(block) (String) -> Void = { [weak self] message in
            self?.onAlert?(message)
        }
        context.setObject(alert, forKeyedSubscript: "__kag_native_alert" as NSString)

        let startTag: @convention(block) (String, String) -> Void = { [weak self] name, json in
            guard let self = self else { return }
            let object = self.parseJSON(json)
            self.onStartTag?(name, self.params(from: object))
        }
        context.setObject(startTag, forKeyedSubscript: "__kag_native_start_tag" as NSString)

        let nextOrder: @convention(block) () -> Void = { [weak self] in
            self?.onNextOrder?()
        }
        context.setObject(nextOrder, forKeyedSubscript: "__kag_native_next_order" as NSString)

        let saveSF: @convention(block) () -> Void = { [weak self] in
            self?.onSystemVariablesChanged?()
        }
        context.setObject(saveSF, forKeyedSubscript: "__kag_native_save_sf" as NSString)

        let backlog: @convention(block) (String, String) -> Void = { [weak self] text, type in
            self?.onPushBacklog?(text, type)
        }
        context.setObject(backlog, forKeyedSubscript: "__kag_native_backlog" as NSString)

        let setTimeout: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, delay in
            guard let self = self, fn.isObject else { return 0 }
            return self.scheduleTimer(fn, delay: delay.isNaN ? 0 : delay, repeats: false)
        }
        context.setObject(setTimeout, forKeyedSubscript: "__kag_native_set_timeout" as NSString)

        let setInterval: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, delay in
            guard let self = self, fn.isObject else { return 0 }
            return self.scheduleTimer(fn, delay: max(4, delay.isNaN ? 4 : delay), repeats: true)
        }
        context.setObject(setInterval, forKeyedSubscript: "__kag_native_set_interval" as NSString)

        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers[id] = nil
        }
        context.setObject(clearTimer, forKeyedSubscript: "__kag_native_clear_timer" as NSString)
    }

    // MARK: Prelude

    static let prelude = #"""
    var window = this;
    var self = this;
    var TG = {
      stat: {
        f: {}, mp: {}, default_font: {}, font: {},
        current_scenario: "first.ks", current_layer: "message0", current_page: "fore",
        is_skip: false, is_auto: false, is_strong_stop: false, is_nowait: false,
        stack: { "if": [], "call": [], "macro": [] },
        map_macro: {}, map_label: {}, charas: {}, jcharas: {},
        current_bgm: "", current_save_str: "", current_message_str: "",
        vertical: "false", log_write: true, title: "", locate: { x: 0, y: 0 }
      },
      variable: { sf: {}, tf: { system: { backlog: [] } } },
      config: {},
      tmp: { sleep_game: null },
      define: { TYRANO_ENGINE_VERSION: 520, FLAG_APRI: true },
      ftag: {
        master_tag: {},
        startTag: function (name, pm) { __kag_native_start_tag(String(name), JSON.stringify(pm || {})); },
        nextOrder: function () { __kag_native_next_order(); }
      },
      layer: {}, menu: {}, event: {}, key_mouse: {},
      evalScript: function (s) { __kag_exec(String(s)); },
      embScript: function (s) { return __kag_emb(String(s)); },
      saveSystemVariable: function () { __kag_native_save_sf(); },
      pushBackLog: function (str, type) { __kag_native_backlog(String(str), String(type || "add")); },
      log: function () { __kag_native_log(Array.prototype.map.call(arguments, String).join(" ")); },
      warning: function (s) { __kag_native_log("warning: " + s); },
      error: function (s) { __kag_native_log("error: " + s); }
    };
    TG.kag = TG;
    var TYRANO = { kag: TG };
    var tyrano = { plugin: { kag: { tag: {}, ftag: TG.ftag, menu: {}, layer: {} } } };

    var __kag_exec = function (__kag_src) {
      var TG = TYRANO.kag, f = TG.stat.f, sf = TG.variable.sf, tf = TG.variable.tf, mp = TG.stat.mp;
      eval(__kag_src);
    };
    var __kag_emb = function (__kag_src) {
      try {
        var f = TG.stat.f, sf = TG.variable.sf, tf = TG.variable.tf, mp = TG.stat.mp;
        return eval(__kag_src);
      } catch (__kag_e) {
        return undefined;
      }
    };
    var __kag_emb_pre = function (__kag_src, preexp) {
      try {
        var f = TG.stat.f, sf = TG.variable.sf, tf = TG.variable.tf, mp = TG.stat.mp;
        return eval(__kag_src);
      } catch (__kag_e) {
        return undefined;
      }
    };
    var __kag_cond = function (__kag_src) {
      var v;
      try {
        var f = TG.stat.f, sf = TG.variable.sf, tf = TG.variable.tf, mp = TG.stat.mp;
        v = eval(__kag_src);
      } catch (__kag_e) {
        v = undefined;
      }
      return v == true;
    };
    var __kag_parse_json = function (s) {
      try { var v = JSON.parse(s); return (v && typeof v === "object") ? v : {}; } catch (e) { return {}; }
    };
    var __kag_replace_tf = function (json) {
      var system = TG.variable.tf && TG.variable.tf.system ? TG.variable.tf.system : { backlog: [] };
      var tf = __kag_parse_json(json);
      tf.system = system;
      TG.variable.tf = tf;
    };

    var console = {
      log: function () { __kag_native_log(Array.prototype.map.call(arguments, String).join(" ")); },
      info: function () { __kag_native_log(Array.prototype.map.call(arguments, String).join(" ")); },
      debug: function () { __kag_native_log(Array.prototype.map.call(arguments, String).join(" ")); },
      warn: function () { __kag_native_log("warn: " + Array.prototype.map.call(arguments, String).join(" ")); },
      error: function () { __kag_native_log("error: " + Array.prototype.map.call(arguments, String).join(" ")); },
      trace: function () {}, group: function () {}, groupEnd: function () {}, time: function () {}, timeEnd: function () {}
    };
    var alert = function (s) { __kag_native_alert(String(s)); };
    var confirm = function (s) { __kag_native_alert(String(s)); return true; };
    var prompt = function () { return ""; };
    var setTimeout = function (fn, ms) {
      if (typeof fn === "string") { var src = fn; fn = function () { __kag_exec(src); }; }
      if (typeof fn !== "function") { return 0; }
      var args = Array.prototype.slice.call(arguments, 2);
      return __kag_native_set_timeout(function () { fn.apply(null, args); }, Number(ms) || 0);
    };
    var setInterval = function (fn, ms) {
      if (typeof fn !== "function") { return 0; }
      return __kag_native_set_interval(fn, Number(ms) || 0);
    };
    var clearTimeout = function (id) { __kag_native_clear_timer(Number(id) || 0); };
    var clearInterval = clearTimeout;
    var requestAnimationFrame = function (fn) { return setTimeout(function () { fn(Date.now()); }, 16); };
    var cancelAnimationFrame = clearTimeout;

    var __kag_stub = (function () {
      var target = function () {};
      var stub;
      stub = new Proxy(target, {
        get: function (t, p) {
          if (p === Symbol.toPrimitive) { return function () { return ""; }; }
          if (p === "toString" || p === "valueOf") { return function () { return ""; }; }
          if (p === Symbol.iterator) { return function () { return [][Symbol.iterator](); }; }
          if (p === "length") { return 0; }
          if (p === "then") { return undefined; }
          return stub;
        },
        set: function () { return true; },
        apply: function () { return stub; },
        construct: function () { return stub; },
        has: function () { return true; }
      });
      return stub;
    })();

    (function (global) {
      function isPlainObject(o) { return Object.prototype.toString.call(o) === "[object Object]"; }
      function extend() {
        var args = Array.prototype.slice.call(arguments), deep = false, i = 0;
        if (typeof args[0] === "boolean") { deep = args[0]; i = 1; }
        var target = args[i];
        if (target === null || (typeof target !== "object" && typeof target !== "function")) { target = {}; }
        for (var j = i + 1; j < args.length; j++) {
          var src = args[j];
          if (src === null || src === undefined) { continue; }
          for (var key in src) {
            var copy = src[key];
            if (copy === target) { continue; }
            if (deep && copy && (Array.isArray(copy) || isPlainObject(copy))) {
              var base = target[key];
              var clone = Array.isArray(copy) ? (Array.isArray(base) ? base : []) : (isPlainObject(base) ? base : {});
              target[key] = extend(true, clone, copy);
            } else if (copy !== undefined) {
              target[key] = copy;
            }
          }
        }
        return target;
      }
      function pad2(n) { return ("00" + n).slice(-2); }
      var jq = function () { return __kag_stub; };
      jq.extend = extend;
      jq.trim = function (s) { return s === null || s === undefined ? "" : String(s).replace(/^[\s﻿\xA0]+|[\s﻿\xA0]+$/g, ""); };
      jq.isArray = Array.isArray;
      jq.isFunction = function (f) { return typeof f === "function"; };
      jq.isPlainObject = isPlainObject;
      jq.isNumeric = function (n) { return !isNaN(parseFloat(n)) && isFinite(n); };
      jq.inArray = function (v, arr) { return arr ? Array.prototype.indexOf.call(arr, v) : -1; };
      jq.each = function (obj, fn) {
        if (Array.isArray(obj)) { for (var i = 0; i < obj.length; i++) { if (fn.call(obj[i], i, obj[i]) === false) { break; } } }
        else if (obj) { for (var k in obj) { if (fn.call(obj[k], k, obj[k]) === false) { break; } } }
        return obj;
      };
      jq.map = function (arr, fn) { var r = []; jq.each(arr, function (i, v) { var x = fn(v, i); if (x !== null && x !== undefined) { r.push(x); } }); return r; };
      jq.noop = function () {};
      jq.cloneObject = function (o) { return o === undefined ? undefined : JSON.parse(JSON.stringify(o)); };
      jq.replaceAll = function (text, s, r) { return String(text).split(s).join(r); };
      jq.isNull = function (s) { return (s === null || s === undefined) ? "" : s; };
      jq.isHTTP = function (s) { return /^https?:\/\//.test(String(s)); };
      jq.convertColor = function (c) { c = String(c); return c.indexOf("0x") === 0 ? "#" + c.substring(2) : c; };
      jq.convertOpacity = function (o) { return parseInt(o, 10) / 255; };
      jq.convertBold = function (b) { return b === "true" ? "bold" : ""; };
      jq.convertItalic = function (b) { return b === "true" ? "italic" : ""; };
      jq.getNowDate = function () { var d = new Date(); return d.getFullYear() + "/" + pad2(d.getMonth() + 1) + "/" + pad2(d.getDate()); };
      jq.getNowTime = function () { var d = new Date(); return pad2(d.getHours()) + ":" + pad2(d.getMinutes()) + ":" + pad2(d.getSeconds()); };
      jq.lang = function (k) { return k; };
      jq.isElectron = function () { return false; };
      jq.isNWJS = function () { return false; };
      jq.userenv = function () { return "iphone"; };
      jq.isNeedClickAudio = function () { return false; };
      var memoryStorage = {};
      jq.setStorage = function (key, val) { memoryStorage[key] = JSON.stringify(val); };
      jq.getStorage = function (key) { return memoryStorage.hasOwnProperty(key) ? memoryStorage[key] : null; };
      jq.alert = function (s, cb) { __kag_native_alert(String(s)); if (typeof cb === "function") { cb(); } };
      jq.confirm = function (s, ok) { __kag_native_alert(String(s)); if (typeof ok === "function") { ok(); } };
      jq.error_message = function (s) { __kag_native_log("error: " + s); };
      var proxy = new Proxy(jq, {
        get: function (t, p) { return (p in t) ? t[p] : __kag_stub; },
        set: function (t, p, v) { t[p] = v; return true; }
      });
      global.$ = proxy;
      global.jQuery = proxy;
      global.document = __kag_stub;
      global.navigator = { userAgent: "KAGNativeiOS", language: "es-419", languages: ["es-419", "en-US"], platform: "iPhone" };
      global.location = { href: "kag://game/index.html", pathname: "/index.html", reload: function () {} };
      var store = {};
      global.localStorage = {
        getItem: function (k) { return store.hasOwnProperty(k) ? store[k] : null; },
        setItem: function (k, v) { store[k] = String(v); },
        removeItem: function (k) { delete store[k]; },
        clear: function () { store = {}; }
      };
      global.sessionStorage = global.localStorage;
      global.Howl = function () { return __kag_stub; };
      global.alertify = __kag_stub;
    })(this);
    """#
}
#endif
